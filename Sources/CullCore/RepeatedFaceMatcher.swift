import Accelerate
import Foundation

/// A second, shoot-wide pass. Already accepted appearances can corroborate a seed
/// from two different photographs. The remaining recurring faces are suggestions
/// for the photographer to review together. Suggestions never authorize an export.
enum RepeatedFaceMatcher {
    struct Result {
        var matches = [Int: Int]()
        var groups = [[Int]]()
    }

    private struct Observation {
        let row: Int
        let photo: String
        let reviewOnly: Bool
        let vector: [Float]
    }

    private static func unit(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty else { return nil }
        let length = sqrt(vDSP.dot(vector, vector))
        guard length.isFinite && length > 0 else { return nil }
        return vDSP.divide(vector, length)
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Float {
        a.count == b.count ? vDSP.dot(a, b) : -1
    }

    // Keep a small set of varied, directly matched examples. A corroborated
    // assignment is never admitted to this gallery, even after reopening.
    private struct References {
        var vectors = [[Float]]()
        mutating func add(_ v: [Float]) {
            if vectors.count < 8 { vectors.append(v); return }
            let incoming = vectors.map { dot(v, $0) }.max() ?? 1
            guard incoming < 0.98 else { return }
            var best = incoming + 0.015
            var replace: Int?
            for i in 1..<vectors.count {
                for j in 0..<i {
                    let redundancy = dot(vectors[i], vectors[j])
                    if redundancy > best { best = redundancy; replace = i }
                }
            }
            if let replace { vectors[replace] = v }
        }

        func bestTwo(_ vector: [Float]) -> (Float, Float) {
            var first: Float = -1, second: Float = -1
            for ref in vectors {
                let score = dot(vector, ref)
                if score > first { second = first; first = score }
                else if score > second { second = score }
            }
            return (first, second)
        }
    }

    private struct Group {
        var members: [Observation]
        var photos: Set<String>
        var sum: [Float]
        var center: [Float]
        var witnesses: [[Float]]

        init(_ observation: Observation) {
            members = [observation]
            photos = [observation.photo]
            sum = observation.vector
            center = observation.vector
            witnesses = [observation.vector]
        }

        var reviewOnly: Bool { members[0].reviewOnly }

        func score(_ member: Observation) -> Float? {
            guard reviewOnly == member.reviewOnly, !photos.contains(member.photo) else { return nil }
            let central = dot(center, member.vector)
            guard central >= (reviewOnly ? 0.75 : 0.54),
                  dot(witnesses[0], member.vector) >= (reviewOnly ? 0.65 : 0.34) else { return nil }
            let similarities = witnesses.map { dot($0, member.vector) }
            guard let nearest = similarities.max(), nearest >= (reviewOnly ? 0.80 : 0.62),
                  similarities.allSatisfy({ $0 >= (reviewOnly ? 0.60 : 0.30) }) else { return nil }
            return 0.65 * central + 0.35 * nearest
        }

        mutating func append(_ member: Observation) {
            members.append(member)
            photos.insert(member.photo)
            sum = vDSP.add(sum, member.vector)
            center = unit(sum) ?? center
            if witnesses.count < 4 && witnesses.allSatisfy({ dot($0, member.vector) < 0.90 }) {
                witnesses.append(member.vector)
            }
        }

        /// Join two pose groups only if every member remains close to the combined
        /// center. A single bridge between two unrelated faces is insufficient.
        mutating func merge(_ other: Group, isCancelled: () -> Bool) -> Bool {
            guard reviewOnly == other.reviewOnly, dot(center, other.center) >= (reviewOnly ? 0.83 : 0.68), photos.isDisjoint(with: other.photos) else { return false }
            let combined = vDSP.add(sum, other.sum)
            guard let normalized = unit(combined) else { return false }
            for group in [members, other.members] {
                for (i, member) in group.enumerated() {
                    if i.isMultiple(of: 128) && isCancelled() { return false }
                    if dot(member.vector, normalized) < (reviewOnly ? 0.75 : 0.60) { return false }
                }
            }
            members.append(contentsOf: other.members)
            photos.formUnion(other.photos)
            sum = combined
            center = normalized
            return true
        }
    }

    static func resolve(_ faces: [ShootPersonFace], descriptors: [String: [Int: [Float]]],
                        reviewOnly: [String: Set<Int>], primary: [Int: [[Float]]],
                        protected: Set<String>, isCancelled: () -> Bool) -> Result {
        var result = Result()
        guard faces.contains(where: { $0.personID == nil && !$0.isIgnored && $0.faceIndex >= 0 }) else { return result }
        let anchors = primary.mapValues { $0.compactMap(unit) }
        var references = [Int: References]()
        var unresolved = [Observation]()
        var occupied = [String: Set<Int>]()
        for (i, face) in faces.enumerated() {
            if i.isMultiple(of: 128) && isCancelled() { return Result() }
            if let person = face.personID { occupied[face.photoID, default: []].insert(person) }
            guard !face.isIgnored, face.faceIndex >= 0,
                  let raw = descriptors[face.photoID]?[face.faceIndex], let vector = unit(raw) else { continue }
            if let person = face.personID {
                guard face.identitySource != .corroborated,
                      reviewOnly[face.photoID]?.contains(face.faceIndex) != true else { continue }
                // A barely accepted match can keep its own folder. Enrolling it
                // as evidence for other photos requires additional similarity
                // to a seed or manually confirmed face.
                if face.identitySource == .matched {
                    let floor = ShootFaceMatcher.autoThreshold + 0.04
                    guard anchors[person]?.contains(where: { dot(vector, $0) >= floor }) == true else { continue }
                }
                references[person, default: References()].add(vector)
            } else {
                unresolved.append(Observation(row: i, photo: face.photoID,
                                              reviewOnly: reviewOnly[face.photoID]?.contains(face.faceIndex) == true,
                                              vector: vector))
            }
        }
        let everyPersonRepresented = references.count == Set(faces.compactMap(\.personID)).count
        var proposals = [Int: Int]()
        var claims = [String: [Int: Int]]()
        for observation in unresolved where everyPersonRepresented {
            var winner: Int?, best: Float = -1, support: Float = -1, rival: Float = -1
            for (position, entry) in references.enumerated() {
                if position.isMultiple(of: 128) && isCancelled() { return Result() }
                let (first, second) = entry.value.bestTwo(observation.vector)
                if first > best { rival = best; best = first; support = second; winner = entry.key }
                else { rival = max(rival, first) }
            }
            // These stricter thresholds apply to secondary references. Two
            // different photos must agree and beat the strongest rival identity.
            if let winner, best >= 0.78, support >= 0.66, best - rival >= 0.14,
               occupied[observation.photo]?.contains(winner) != true {
                proposals[observation.row] = winner
                claims[observation.photo, default: [:]][winner, default: 0] += 1
            }
        }

        var clusters = [Group]()
        for observation in unresolved {
            if isCancelled() { return Result() }
            if let person = proposals[observation.row], claims[observation.photo]?[person] == 1,
               !protected.contains(faces[observation.row].id) {
                result.matches[observation.row] = person
                continue
            }
            var best: Float = -1, second: Float = -1, choice: Int?
            for i in clusters.indices {
                if i.isMultiple(of: 128) && isCancelled() { return Result() }
                guard let score = clusters[i].score(observation) else { continue }
                if score > best { second = best; best = score; choice = i }
                else { second = max(second, score) }
            }
            if let choice, best - second >= 0.07 { clusters[choice].append(observation) }
            else { clusters.append(Group(observation)) }
        }
        clusters.removeAll { $0.members.count < 2 }
        clusters.sort { $0.members.count != $1.members.count ? $0.members.count > $1.members.count : $0.members[0].row < $1.members[0].row }
        var merged = Set<Int>()
        for i in clusters.indices where !merged.contains(i) {
            var current = clusters[i]
            for j in (i + 1)..<clusters.count where !merged.contains(j) {
                if j.isMultiple(of: 128) && isCancelled() { return Result() }
                if current.merge(clusters[j], isCancelled: isCancelled) { merged.insert(j) }
            }
            result.groups.append(current.members.map(\.row).sorted())
        }
        return result
    }
}
