import CullCore
import Foundation

typealias FaceDescriptorReader = @Sendable (PhotoItem) throws -> [Int: [Float]]

typealias FaceEvidenceReader = @Sendable (PhotoItem) throws -> ShootFaceEvidence

struct PeopleIndexingResult: Sendable {
    let index: ShootPeopleIndex
    let photosWithoutFaces: Int
    let failed: Int
    let firstFailure: String?
}

/// Original photos and match evidence stay on this Mac. Cache keys bind the model,
/// source version and ordered Vision boxes so a reused face index cannot swap people.
enum PeopleIndexing {
    private static let worker = DispatchQueue(label: "io.github.opencull.people-index", qos: .userInitiated)
    private struct Record: Codable {
        let fingerprint: String
        let boxes: [CGRect]
        let descriptors: [Int: [Float]]
        let reviewOnly: Set<Int>
    }

    static func build(items: [PhotoItem], fingerprints: [String: String], store: SessionStore,
                      scoring: ScoringOptions, readFaces: @escaping FaceEvidenceReader,
                      cancellation: Progress, progress: @escaping @Sendable (Int, Int) -> Void) async throws -> PeopleIndexingResult {
        try await withCheckedThrowingContinuation { continuation in
            worker.async {
                continuation.resume(with: Result {
                    try index(items: items, fingerprints: fingerprints, store: store, scoring: scoring,
                              readFaces: readFaces, cancellation: cancellation, progress: progress)
                })
            }
        }
    }

    private static func index(items: [PhotoItem], fingerprints: [String: String], store: SessionStore,
                              scoring: ScoringOptions, readFaces: FaceEvidenceReader, cancellation: Progress,
                              progress: (Int, Int) -> Void) throws -> PeopleIndexingResult {
        let fm = FileManager.default
        let savedURL = store.directory.appendingPathComponent("people.json")
        var result = ShootPeopleIndex()
        if fm.fileExists(atPath: savedURL.path) {
            // A damaged decision document is kept intact; fresh suggestions cannot overwrite it.
            do { result = try JSONDecoder().decode(ShootPeopleIndex.self, from: Data(contentsOf: savedURL)) }
            catch {
                throw CocoaError(.fileReadCorruptFile, userInfo: [
                    NSUnderlyingErrorKey: error,
                    NSFilePathErrorKey: savedURL.path,
                    NSLocalizedDescriptionKey: "Could not read the saved people choices at \(savedURL.path). Restore a valid copy and choose Refresh people."
                ])
            }
        }
        let cacheURL = store.directory.appendingPathComponent("people-descriptors-v2-analysis-\(PhotoAnalysis.currentVersion).plist")
        var cache = (try? PropertyListDecoder().decode([String:Record].self, from: Data(contentsOf: cacheURL))) ?? [:]
        var verified = items, checked = fingerprints, evidence: [String:[Int:[Float]]] = [:]
        var reviewOnly: [String: Set<Int>] = [:]
        var failed = 0, noFaces = 0, changedCache = false, firstFailure: String?
        for i in verified.indices {
            if cancellation.isCancelled { throw CancellationError() }
            let item = verified[i]
            defer { if (i + 1).isMultiple(of: 10) || i + 1 == items.count { progress(i + 1, items.count) } }
            let actual = store.fingerprint(for: item)
            guard fingerprints[item.id] == actual else {
                checked[item.id] = actual
                verified[i].analysis = nil
                verified[i].analysisError = "Source changed. Reopen the album."
                failed += 1
                if firstFailure == nil { firstFailure = "\(item.fileName) changed. Reopen the album." }
                continue
            }
            guard let analysis = item.analysis, item.analysisError == nil else {
                failed += 1
                if firstFailure == nil { firstFailure = "\(item.fileName): \(item.analysisError ?? "Analysis incomplete.")" }
                continue
            }
            if analysis.faceDetectionFailed {
                verified[i].analysisError = "Face detection failed. Retry photo analysis."
                failed += 1
                if firstFailure == nil { firstFailure = "\(item.fileName): Face detection failed." }
                continue
            }
            guard !analysis.faces.isEmpty else { noFaces += 1; continue }
            let boxes = analysis.faces.map(\.boundingBox)
            let key = store.key(for: item.url)
            if let entry = cache[key], entry.fingerprint == actual, entry.boxes == boxes {
                evidence[item.id] = entry.descriptors
                reviewOnly[item.id] = entry.reviewOnly
                continue
            }
            do {
                let measured = try autoreleasepool { try readFaces(item) }
                guard actual == store.fingerprint(for: item) else {
                    verified[i].analysis = nil
                    verified[i].analysisError = "Source changed during grouping. Reopen the album."
                    checked[item.id] = store.fingerprint(for: item)
                    throw CocoaError(.fileReadUnknown)
                }
                evidence[item.id] = measured.descriptors
                reviewOnly[item.id] = measured.reviewOnly
                cache[key] = Record(fingerprint: actual, boxes: boxes, descriptors: measured.descriptors,
                                    reviewOnly: measured.reviewOnly)
                changedCache = true
            } catch {
                failed += 1
                if firstFailure == nil { firstFailure = "\(item.fileName): \(error.localizedDescription)" }
            }
        }
        if cancellation.isCancelled { throw CancellationError() }
        result.reconcile(items: verified, fingerprints: checked, descriptors: evidence, reviewOnly: reviewOnly, options: scoring,
                         isCancelled: { cancellation.isCancelled })
        if cancellation.isCancelled { throw CancellationError() }
        if changedCache {
            try fm.createDirectory(at: store.directory, withIntermediateDirectories: true)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(cache).write(to: cacheURL, options: .atomic)
        }
        return PeopleIndexingResult(index: result, photosWithoutFaces: noFaces, failed: failed, firstFailure: firstFailure)
    }
}
