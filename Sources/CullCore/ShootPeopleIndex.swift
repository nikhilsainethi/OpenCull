import CryptoKit
import Foundation

public enum PersonBucket: String, Codable, CaseIterable, Sendable {
    case good, bad, review
    public var title: String {
        switch self { case .good: "Good"; case .bad: "Bad"; case .review: "Needs review" }
    }
}

public enum ShootIdentitySource: String, Codable, Sendable {
    case pending, seed, matched, corroborated, manual
}

/// One person's appearance in one original. Two faces in a photo can have independent decisions.
public struct ShootPersonFace: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let photoID: String
    public fileprivate(set) var faceIndex: Int
    public fileprivate(set) var boundingBox: CGRect?
    public fileprivate(set) var personID: Int?
    public fileprivate(set) var identitySource: ShootIdentitySource = .pending
    public fileprivate(set) var candidatePersonIDs: [Int] = []
    public fileprivate(set) var automaticBucket: PersonBucket
    public fileprivate(set) var manualBucket: PersonBucket?
    public fileprivate(set) var reason: String
    public fileprivate(set) var isIgnored = false
    fileprivate var requiresIdentityConfirmation = false
    public var bucket: PersonBucket { manualBucket ?? automaticBucket }
}

public struct ShootPeopleIndex: Codable, Equatable, Sendable {
    private struct Photo: Codable, Equatable, Sendable {
        var fingerprint: String
        var rows: [ShootPersonFace]
    }
    private var photos: [String: Photo] = [:]
    private var nextPersonID = 1
    public private(set) var faces: [ShootPersonFace] = []
    /// Face IDs in each unconfirmed recurring group, rebuilt from the active shoot.
    public private(set) var repeatedMatches: [[String]] = []
    public init() {}
    private enum CodingKeys: String, CodingKey { case photos, nextPersonID }
    public var personIDs: [Int] { Array(Set(faces.compactMap(\.personID))).sorted() }
    public var pending: [ShootPersonFace] { faces.filter { $0.personID == nil && !$0.isIgnored } }
    public var ignored: [ShootPersonFace] { faces.filter(\.isIgnored) }
    public func entries(for personID: Int, bucket: PersonBucket? = nil) -> [ShootPersonFace] {
        faces.filter { $0.personID == personID && (bucket == nil || $0.bucket == bucket) }
    }
    public var goodPhotoIDsByPerson: [Int: [String]] {
        var result = [Int: [String]]()
        for row in faces where row.bucket == .good {
            if let person = row.personID { result[person, default: []].append(row.photoID) }
        }
        return result
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        photos = try values.decode([String: Photo].self, forKey: .photos)
        nextPersonID = try values.decode(Int.self, forKey: .nextPersonID)
        var ids = Set<String>()
        guard nextPersonID > 0, nextPersonID < Int.max, photos.allSatisfy({ path, photo in
            var assigned = Set<Int>()
            return !photo.fingerprint.isEmpty && photo.rows.allSatisfy { row in
                guard row.photoID == path, ids.insert(row.id).inserted, row.faceIndex > Int.min,
                      (row.faceIndex < 0) == (row.boundingBox == nil),
                      (row.personID == nil) == (row.identitySource == .pending) else { return false }
                guard let personID = row.personID else { return row.manualBucket == nil }
                return !row.isIgnored && personID > 0 && personID < nextPersonID && assigned.insert(personID).inserted
            }
        }) else {
            throw DecodingError.dataCorruptedError(forKey: .photos, in: values, debugDescription: "Invalid per-shoot people assignments.")
        }
    }

    /// Only currently analyzed, fingerprint-verified sources are exposed or exported.
    /// Omitted subfolders and temporarily unreadable files keep their decisions on disk.
    /// Supply empty evidence for a source to let the photographer assign its unmatched faces.
    public mutating func reconcile(items: [PhotoItem], fingerprints: [String: String],
                                   descriptors: [String: [Int: [Float]]], reviewOnly: [String: Set<Int>] = [:],
                                   options: ScoringOptions = .init(),
                                   isCancelled: () -> Bool = { Task.isCancelled }) {
        var updated = self
        if updated.rebuild(items: items, fingerprints: fingerprints, descriptors: descriptors, reviewOnly: reviewOnly, options: options, isCancelled: isCancelled) {
            self = updated
        }
    }

    private mutating func rebuild(items: [PhotoItem], fingerprints: [String: String],
                                  descriptors: [String: [Int: [Float]]], reviewOnly: [String: Set<Int>],
                                  options: ScoringOptions, isCancelled: () -> Bool) -> Bool {
        var active = [String]()
        var seen = Set<String>()
        var gallery = Gallery()
        var previouslyQueued = Set<String>()
        var previouslyUnassigned = Set<String>()
        for item in items.sorted(by: { $0.id < $1.id }) where seen.insert(item.id).inserted {
            if isCancelled() { return false }
            guard let fingerprint = fingerprints[item.id], !fingerprint.isEmpty else { continue }
            if let previous = photos[item.id], previous.fingerprint != fingerprint { photos.removeValue(forKey: item.id) }
            guard let a = item.analysis, item.analysisError == nil, a.pixelWidth > 0, a.pixelHeight > 0,
                  !a.analysisWarnings.contains(where: { $0.hasPrefix(PhotoAnalyzer.faceDetectionFailurePrefix) })
            else { continue }
            let prior = photos[item.id]?.rows ?? []
            if nextPersonID > 1 {
                // The shoot has established people, including any outside the
                // current selection. A new analysis of an old unresolved face
                // can justify a match, but a low score alone cannot seed a
                // duplicate folder on refresh.
                for row in prior where row.personID == nil && !row.isIgnored && row.faceIndex >= 0 {
                    previouslyUnassigned.insert(row.id)
                }
            }
            var rows = Self.rows(item: item, analysis: a, previous: prior, fingerprint: fingerprint,
                                 options: options, isCancelled: isCancelled)
            let supplemental = reviewOnly[item.id] ?? []
            for i in rows.indices where rows[i].personID == nil && supplemental.contains(rows[i].faceIndex) {
                rows[i].requiresIdentityConfirmation = true
            }
            for row in rows {
                if row.requiresIdentityConfirmation { previouslyQueued.insert(row.id) }
                guard let person = row.personID else { continue }
                gallery.knownPeople.insert(person)
                if row.identitySource == .manual || row.identitySource == .seed,
                   !supplemental.contains(row.faceIndex), let vector = descriptors[item.id]?[row.faceIndex] {
                    gallery.add(vector, person: person, manual: row.identitySource == .manual)
                }
            }
            photos[item.id] = Photo(fingerprint: fingerprint, rows: rows)
            active.append(item.id)
        }
        faces = []
        for id in active {
            if isCancelled() { return false }
            guard var photo = photos[id] else { continue }
            resolve(&photo.rows, evidence: descriptors[id] ?? [:], gallery: &gallery,
                    previouslyUnassigned: previouslyUnassigned, isCancelled: isCancelled)
            faces.append(contentsOf: photo.rows)
            photos[id] = photo
        }
        let repeated = RepeatedFaceMatcher.resolve(faces, descriptors: descriptors, reviewOnly: reviewOnly,
                                                   primary: gallery.references.mapValues { $0.map(\.vector) },
                                                   protected: previouslyQueued, isCancelled: isCancelled)
        guard !isCancelled() else { return false }
        for (row, target) in repeated.matches {
            faces[row].personID = target
            faces[row].identitySource = .corroborated
            faces[row].candidatePersonIDs = []
            faces[row].requiresIdentityConfirmation = false
            commitRow(at: row)
        }
        // Another newly confirmed occupant can no longer be offered as a
        // candidate to a different face in that frame.
        let byPhoto = Dictionary(grouping: repeated.matches.keys, by: { faces[$0].photoID })
        for i in faces.indices where faces[i].personID == nil {
            if let new = byPhoto[faces[i].photoID] {
                let taken = Set(new.compactMap { repeated.matches[$0] })
                faces[i].candidatePersonIDs.removeAll(where: taken.contains)
                commitRow(at: i)
            }
        }
        repeatedMatches = repeated.groups.map { $0.map { faces[$0].id } }
        return !isCancelled()
    }

    private static func rows(item: PhotoItem, analysis: PhotoAnalysis, previous: [ShootPersonFace],
                             fingerprint: String, options: ScoringOptions, isCancelled: () -> Bool) -> [ShootPersonFace] {
        let boxes = analysis.faces.enumerated().compactMap { index, face -> (Int, CGRect)? in
            guard let box = face.visibleBoundingBox else { return nil }
            return (index, box)
        }
        // Vision can return the same detections in another order on reopening.
        // Transfer manual decisions only on a unique geometric match in both directions.
        let prior = previous.filter { $0.boundingBox != nil }
        var oldForNew = Array(repeating: [Int](), count: boxes.count)
        var newCountForOld = Array(repeating: 0, count: prior.count)
        for i in boxes.indices {
            if isCancelled() { return [] }
            for j in prior.indices {
                let b = boxes[i].1, old = prior[j].boundingBox!
                let overlap = b.intersection(old)
                guard !overlap.isNull, !overlap.isEmpty else { continue }
                let area = overlap.width * overlap.height
                if area / (b.width * b.height + old.width * old.height - area) >= 0.65 {
                    oldForNew[i].append(j)
                    newCountForOld[j] += 1
                }
            }
        }
        let protectedIDs = Set(previous.filter {
            $0.manualBucket != nil || $0.identitySource == .manual || $0.isIgnored
        }.map(\.id))
        var rebound = Set<String>()
        let detected = boxes.indices.map { i in
            let (index, box) = boxes[i]
            let quality = PersonPhotoQuality.assess(analysis.faces[index], in: analysis, options: options)
            if oldForNew[i].count == 1, let j = oldForNew[i].first, newCountForOld[j] == 1 {
                var row = prior[j]
                rebound.insert(row.id)
                row.faceIndex = index
                row.boundingBox = box
                row.automaticBucket = quality.0
                row.reason = quality.1
                return row
            }
            var id = key(item.id, fingerprint, index, box)
            while protectedIDs.contains(id) { id += "-unmatched" }
            return ShootPersonFace(id: id, photoID: item.id, faceIndex: index,
                                   boundingBox: box, automaticBucket: quality.0, reason: quality.1)
        }
        // A changed detector or source representation can move or lose a box on
        // the same original. Keep explicit choices attached to the whole photo
        // when there is no unique matching face to inherit them.
        var kept = previous.filter {
            $0.faceIndex < -1 || ($0.faceIndex == -1 && (detected.isEmpty || $0.personID != nil || $0.isIgnored))
        }
        var nextIndex = min(-1, kept.map(\.faceIndex).min() ?? -1)
        for var row in prior where protectedIDs.contains(row.id) && !rebound.contains(row.id) {
            guard nextIndex > Int.min + 1 else { break }
            nextIndex -= 1
            row.faceIndex = nextIndex
            row.boundingBox = nil
            row.automaticBucket = .review
            row.reason = "The face location changed during analysis. Review the whole photo."
            row.candidatePersonIDs = []
            kept.append(row)
        }
        if detected.isEmpty && kept.isEmpty {
            return [ShootPersonFace(id: key(item.id, fingerprint, -1, nil), photoID: item.id, faceIndex: -1,
                automaticBucket: .review, reason: "No face could be assessed. Review the whole photo.")]
        }
        return detected + kept
    }

    private static func key(_ path: String, _ fingerprint: String, _ index: Int, _ box: CGRect?) -> String {
        let coordinates = box.map { [$0.minX, $0.minY, $0.width, $0.height].map { String(Double($0).bitPattern) }.joined(separator: ",") } ?? ""
        let source = "\(path.utf8.count):\(path):\(fingerprint):\(index):\(coordinates)"
        return Data(SHA256.hash(data: Data(source.utf8))).base64EncodedString()
    }

    private struct Proposal {
        var candidates: [Int] = []
        var match: Int?
        var distinct = false
    }

    private struct Gallery {
        // Only seeds and manually confirmed appearances can become references.
        // A chain of plausible automatic matches cannot gradually drift to another person.
        var knownPeople = Set<Int>()
        var references = [Int: [(vector: [Float], manual: Bool)]]()

        mutating func add(_ vector: [Float], person: Int, manual: Bool) {
            guard ShootFaceMatcher.similarity(vector, vector) != nil else { return }
            var refs = references[person, default: []]
            if refs.count < 3 { refs.append((vector, manual)) }
            else if manual, let i = refs.lastIndex(where: { !$0.manual }) { refs[i] = (vector, true) }
            references[person] = refs
            knownPeople.insert(person)
        }

        func proposal(for vector: [Float], isCancelled: () -> Bool) -> Proposal {
            // Exact search over bounded reference sets, including large events.
            guard ShootFaceMatcher.similarity(vector, vector) != nil else { return Proposal() }
            var hits = [(person: Int, score: Float)]()
            var complete = knownPeople.count == references.count
            for (position, entry) in references.enumerated() {
                if position.isMultiple(of: 128) && isCancelled() { return Proposal() }
                let (person, refs) = entry
                var best: Float?
                for ref in refs {
                    if let score = ShootFaceMatcher.similarity(ref.vector, vector) {
                        best = max(best ?? score, score)
                    }
                }
                guard let best else { complete = false; continue }
                if best >= ShootFaceMatcher.reviewThreshold { hits.append((person, best)) }
            }
            hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.person < $1.person }
            let candidates = hits.prefix(3).map(\.person)
            guard let best = hits.first else { return Proposal(distinct: complete) }
            let separated = hits.count == 1 || best.score - hits[1].score >= 0.08
            return Proposal(candidates: candidates, match: complete && separated && best.score >= ShootFaceMatcher.autoThreshold ? best.person : nil)
        }
    }

    private mutating func resolve(_ rows: inout [ShootPersonFace], evidence: [Int: [Float]], gallery: inout Gallery,
                                  previouslyUnassigned: Set<String>, isCancelled: () -> Bool) {
        var occupied = Set(rows.compactMap(\.personID))
        var proposals = [Int: Proposal]()
        var claims = [Int: Int]()
        for i in rows.indices where rows[i].personID == nil && !rows[i].isIgnored {
            guard rows[i].faceIndex >= 0, let vector = evidence[rows[i].faceIndex] else {
                rows[i].candidatePersonIDs = []
                continue
            }
            let proposal = gallery.proposal(for: vector, isCancelled: isCancelled)
            proposals[i] = proposal
            if let person = proposal.match { claims[person, default: 0] += 1 }
        }
        // All faces see the same gallery before this frame. A lookalike cannot
        // take the identity just created for another face in this very photo.
        for i in rows.indices {
            guard let proposal = proposals[i] else { continue }
            rows[i].candidatePersonIDs = proposal.candidates.filter { !occupied.contains($0) }
            guard !rows[i].requiresIdentityConfirmation else { continue }
            if let person = proposal.match, !occupied.contains(person), claims[person] == 1 {
                rows[i].personID = person
                rows[i].identitySource = .matched
                occupied.insert(person)
            } else if proposal.distinct, !previouslyUnassigned.contains(rows[i].id),
                      nextPersonID < Int.max - 1, let vector = evidence[rows[i].faceIndex] {
                rows[i].personID = nextPersonID
                rows[i].identitySource = .seed
                gallery.add(vector, person: nextPersonID, manual: false)
                occupied.insert(nextPersonID)
                nextPersonID += 1
            } else if !proposal.candidates.isEmpty {
                // Once a plausible identity has been flagged for review, only
                // the photographer can confirm it, even if new references arrive.
                rows[i].requiresIdentityConfirmation = true
            }
        }
        for i in rows.indices {
            if rows[i].personID != nil { rows[i].candidatePersonIDs = [] }
            else { rows[i].candidatePersonIDs.removeAll { occupied.contains($0) } }
        }
    }

    /// Attach someone the photographer can see even though the detector missed
    /// their face. Until manually rated, a whole-photo appearance is Needs review.
    @discardableResult public mutating func addMissingPerson(photoID: String, to personID: Int?) -> Bool {
        guard let last = faces.lastIndex(where: { $0.photoID == photoID }), let photo = photos[photoID] else { return false }
        if let personID {
            guard faces.contains(where: { $0.personID == personID }),
                  !photo.rows.contains(where: { $0.personID == personID }) else { return false }
        } else if nextPersonID >= Int.max - 1 { return false }
        if let placeholder = photo.rows.first(where: { $0.faceIndex == -1 && $0.personID == nil }) {
            if placeholder.isIgnored { setIgnored(false, for: placeholder.id) }
            return assign(faceID: placeholder.id, to: personID)
        }
        let minimum = min(-1, photo.rows.map(\.faceIndex).min() ?? -1)
        guard minimum > Int.min + 1 else { return false }
        let index = minimum - 1
        let target = personID ?? nextPersonID
        if personID == nil { nextPersonID += 1 }
        let row = ShootPersonFace(id: Self.key(photoID, photo.fingerprint, index, nil), photoID: photoID,
            faceIndex: index, personID: target, identitySource: .manual, automaticBucket: .review,
            reason: "You added this person. Review the whole photo before choosing a folder.")
        faces.insert(row, at: last + 1)
        photos[photoID]?.rows.append(row)
        removeCandidate(target, from: photoID)
        return true
    }

    /// A nil target creates a new person. A face can appear under only one
    /// person, and one source can occur only once in a given person's folder.
    @discardableResult public mutating func assign(faceID: String, to personID: Int?) -> Bool {
        guard let i = faces.firstIndex(where: { $0.id == faceID }), !faces[i].isIgnored else { return false }
        let previousPerson = faces[i].personID
        let target = personID ?? nextPersonID
        let source = faces[i].photoID
        if let personID {
            guard faces.contains(where: { $0.personID == personID }),
                  !faces.contains(where: { $0.photoID == source && $0.id != faceID && $0.personID == personID }) else { return false }
        } else {
            guard nextPersonID < Int.max - 1 else { return false }
            nextPersonID += 1
        }
        if faces[i].personID != target { faces[i].manualBucket = nil }
        faces[i].personID = target
        faces[i].identitySource = .manual
        faces[i].requiresIdentityConfirmation = false
        faces[i].candidatePersonIDs = []
        commitRow(at: i)
        removeFromRepeated(faceID)
        removeCandidate(target, from: source)
        clearUnavailableCandidate(previousPerson)
        return true
    }

    @discardableResult public mutating func setBucket(_ bucket: PersonBucket?, for faceID: String) -> Bool {
        guard let i = faces.firstIndex(where: { $0.id == faceID }), faces[i].personID != nil else { return false }
        faces[i].manualBucket = bucket
        commitRow(at: i)
        return true
    }

    @discardableResult public mutating func setIgnored(_ ignored: Bool, for faceID: String) -> Bool {
        guard let i = faces.firstIndex(where: { $0.id == faceID }), faces[i].isIgnored != ignored else { return false }
        let previousPerson = faces[i].personID
        faces[i].isIgnored = ignored
        faces[i].personID = nil
        faces[i].identitySource = .pending
        faces[i].requiresIdentityConfirmation = true
        faces[i].manualBucket = nil
        faces[i].candidatePersonIDs = []
        commitRow(at: i)
        removeFromRepeated(faceID)
        clearUnavailableCandidate(previousPerson)
        return true
    }

    private mutating func removeFromRepeated(_ id: String) {
        guard let i = repeatedMatches.firstIndex(where: { $0.contains(id) }) else { return }
        repeatedMatches[i].removeAll { $0 == id }
        if repeatedMatches[i].count < 2 { repeatedMatches.remove(at: i) }
    }

    /// Confirm the current group as one operation. If the target already occurs
    /// in any affected photo, preserve every row and let the user review it.
    @discardableResult public mutating func assignRepeated(faceID: String, to personID: Int?) -> Bool {
        guard let g = repeatedMatches.firstIndex(where: { $0.contains(faceID) }) else { return false }
        let group = Set(repeatedMatches[g])
        let rows = faces.indices.filter { group.contains(faces[$0].id) }
        let sources = Set(rows.map { faces[$0].photoID })
        guard rows.count >= 2, rows.count == group.count, sources.count == rows.count,
              rows.allSatisfy({ faces[$0].personID == nil && !faces[$0].isIgnored }) else { return false }
        let target = personID ?? nextPersonID
        if let personID {
            guard faces.contains(where: { $0.personID == personID }),
                  !faces.contains(where: { $0.personID == personID && sources.contains($0.photoID) }) else { return false }
        } else {
            guard nextPersonID < Int.max - 1 else { return false }
            nextPersonID += 1
        }
        for i in rows {
            faces[i].personID = target
            faces[i].identitySource = .manual
            faces[i].requiresIdentityConfirmation = false
            faces[i].candidatePersonIDs = []
            commitRow(at: i)
        }
        repeatedMatches.remove(at: g)
        for i in faces.indices where sources.contains(faces[i].photoID) && faces[i].candidatePersonIDs.contains(target) {
            faces[i].candidatePersonIDs.removeAll { $0 == target }
            commitRow(at: i)
        }
        return true
    }

    private mutating func removeCandidate(_ person: Int, from photoID: String) {
        for i in faces.indices where faces[i].photoID == photoID && faces[i].candidatePersonIDs.contains(person) {
            faces[i].candidatePersonIDs.removeAll { $0 == person }
            commitRow(at: i)
        }
    }

    private mutating func clearUnavailableCandidate(_ person: Int?) {
        guard let person, !faces.contains(where: { $0.personID == person }) else { return }
        for i in faces.indices where faces[i].candidatePersonIDs.contains(person) {
            faces[i].candidatePersonIDs.removeAll { $0 == person }
            commitRow(at: i)
        }
    }

    private mutating func commitRow(at visibleIndex: Int) {
        let row = faces[visibleIndex]
        guard let j = photos[row.photoID]?.rows.firstIndex(where: { $0.id == row.id }) else { return }
        photos[row.photoID]?.rows[j] = row
    }
}
