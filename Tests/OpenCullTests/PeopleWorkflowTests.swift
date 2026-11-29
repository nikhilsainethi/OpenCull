import CullCore
import XCTest
@testable import OpenCull

final class PeopleWorkflowTests: XCTestCase {
    private let featureA = [Float](repeating: 0, count: 127) + [1]
    private let featureB = [1] + [Float](repeating: 0, count: 127)

    @MainActor private func fixture() async throws -> (LibraryModel, URL, URL, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OpenCull-PeopleQA-\(UUID())")
        let shoot = root.appendingPathComponent("Shoot"), state = root.appendingPathComponent("State")
        try FileManager.default.createDirectory(at: shoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let face = FaceInfo(boundingBox: CGRect(x: 0.2, y: 0.2, width: 0.20, height: 0.25), sharpness: 280,
                            leftEyeOpenness: 0.34, rightEyeOpenness: 0.34, leftEyeConfidence: 1,
                            rightEyeConfidence: 1, yaw: 0, pitch: 0, leftPupilPosition: CGPoint(x: 0.5, y: 0.5),
                            rightPupilPosition: CGPoint(x: 0.5, y: 0.5))
        var closed = face
        closed.boundingBox.origin.x = 0.65
        closed.leftEyeOpenness = 0.02; closed.rightEyeOpenness = 0.02
        for name in ["A.jpg","B.jpg"] { try Data(name.utf8).write(to: shoot.appendingPathComponent(name)) }
        let store = SessionStore(folder: shoot, baseDirectory: state.appendingPathComponent("Sessions"))
        var cache = [String: PhotoAnalysis]()
        for item in try PhotoScanner.scan(folder: shoot) {
            cache[store.analysisKey(for: item)] = PhotoAnalysis(pixelWidth: 1100, pixelHeight: 900, captureDate: nil,
                sharpness: 280, subjectSharpness: 280, meanLuminance: 0.5, highlightClipping: 0, shadowClipping: 0,
                faces: item.fileName == "A.jpg" ? [face, closed] : [face])
        }
        try store.saveAnalysis(cache)
        let a = featureA, b = featureB
        let model = LibraryModel(appDataDirectory: state, defaults: UserDefaults(suiteName: UUID().uuidString)!,
                     describeFaces: { item in item.fileName == "A.jpg" ? [0:a, 1:b] : [0:a] })
        await model.open(shoot)
        return (model, shoot, state, root)
    }

    @MainActor private func build(_ model: LibraryModel) async throws {
        model.refreshPeople()
        for _ in 0..<1000 where model.isIndexingPeople { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.hasIndexedPeople, model.peopleProgress)
    }

    @MainActor func testPerShootChoicesReopenAndExportOnlyEachPersonsGoodOriginals() async throws {
        let (model, shoot, state, root) = try await fixture()
        try await build(model)
        XCTAssertEqual(model.shootPeople.personIDs, [1,2])
        let group = try XCTUnwrap(model.items.first { $0.fileName == "A.jpg" }).url
        let memberships = model.shootPeople.faces.filter { $0.photoID == group.path }
        XCTAssertEqual(memberships.count, 2)
        let good = try XCTUnwrap(memberships.first { $0.bucket == .good })
        let bad = try XCTUnwrap(memberships.first { $0.bucket == .bad })
        model.setPersonBucket(.review, faceID: good.id)
        model.setPersonBucket(.good, faceID: bad.id)
        XCTAssertEqual(model.item(withID: group.path)?.decision, .undecided)
        XCTAssertTrue(model.flushPendingSaves())

        // Previously computed descriptors and per-person overrides survive relaunch.
        let reopened = LibraryModel(appDataDirectory: state, defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                   describeFaces: { _ in throw CocoaError(.fileReadUnknown) })
        await reopened.open(shoot)
        try await build(reopened)
        XCTAssertEqual(reopened.shootPeople.faces.first { $0.id == good.id }?.bucket, .review)
        let delivery = try await reopened.exportPeoplePicks(to: root)
        let first = try XCTUnwrap(good.personID), second = try XCTUnwrap(bad.personID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: delivery.appendingPathComponent("Person \(first)/A.jpg").path))
        XCTAssertEqual(try Data(contentsOf: delivery.appendingPathComponent("Person \(second)/A.jpg")), try Data(contentsOf: group))
        XCTAssertEqual(try Data(contentsOf: delivery.appendingPathComponent("Person \(first)/B.jpg")), Data("B.jpg".utf8))
    }

    @MainActor func testCachedProfileEvidenceStillRequiresManualIdentityConfirmation() async throws {
        let (model, shoot, state, _) = try await fixture()
        let items = model.items
        let store = SessionStore(folder: shoot, baseDirectory: state.appendingPathComponent("Sessions"))
        let fingerprints = Dictionary(uniqueKeysWithValues: items.map { ($0.id, store.fingerprint(for: $0)) })
        let a = featureA, b = featureB
        let extract: FaceEvidenceReader = { item in
            item.fileName == "A.jpg"
                ? ShootFaceEvidence(descriptors: [0: a, 1: b])
                : ShootFaceEvidence(descriptors: [0: a], reviewOnly: [0])
        }
        let useCache: FaceEvidenceReader = { _ in
            XCTFail("The saved descriptors should be reused.")
            throw CocoaError(.fileReadUnknown)
        }
        for reader in [extract, useCache] {
            let result = try await PeopleIndexing.build(items: items, fingerprints: fingerprints, store: store,
                scoring: .init(), readFaces: reader, cancellation: Progress(totalUnitCount: -1)) { _, _ in }
            let turned = try XCTUnwrap(result.index.faces.first { $0.photoID.hasSuffix("/B.jpg") })
            XCTAssertNil(turned.personID)
            XCTAssertEqual(turned.candidatePersonIDs, [1])
            XCTAssertEqual(result.failed, 0)
        }
    }

    @MainActor func testReorderedDetectionsRecomputeDescriptorsAndPreserveChoicesOnTheSameFace() async throws {
        let (model, shoot, state, _) = try await fixture()
        try await build(model)
        let group = try XCTUnwrap(model.items.first { $0.fileName == "A.jpg" })
        let original = try XCTUnwrap(model.shootPeople.faces.first { $0.photoID == group.id && $0.faceIndex == 0 })
        model.setPersonBucket(.review, faceID: original.id)
        XCTAssertTrue(model.flushPendingSaves())

        let store = SessionStore(folder: shoot, baseDirectory: state.appendingPathComponent("Sessions"))
        var cache = try store.readAnalysis()
        let key = store.analysisKey(for: group)
        cache[key]?.faces.reverse()
        try store.saveAnalysis(cache)
        let extracted = expectation(description: "Recompute changed face ordering")
        let a = featureA, b = featureB
        let reopened = LibraryModel(appDataDirectory: state, defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                    describeFaces: { item in
            XCTAssertEqual(item.fileName, "A.jpg")
            extracted.fulfill()
            return [0: b, 1: a]
        })
        await reopened.open(shoot)
        try await build(reopened)
        await fulfillment(of: [extracted], timeout: 2)
        let row = try XCTUnwrap(reopened.shootPeople.faces.first { $0.id == original.id })
        XCTAssertEqual(row.faceIndex, 1)
        XCTAssertEqual(row.personID, original.personID)
        XCTAssertEqual(row.manualBucket, .review)
    }

    @MainActor func testDamagedPeopleDecisionsArePreservedAndReported() async throws {
        let (model, shoot, state, _) = try await fixture()
        XCTAssertTrue(model.flushPendingSaves())
        let store = SessionStore(folder: shoot, baseDirectory: state.appendingPathComponent("Sessions"))
        let file = store.directory.appendingPathComponent("people.json")
        let damaged = Data("damaged prior choices".utf8)
        try damaged.write(to: file)
        model.refreshPeople()
        for _ in 0..<500 where model.isIndexingPeople { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.hasIndexedPeople)
        XCTAssertEqual(model.alert?.title, "Could not group people")
        XCTAssertTrue(model.flushPendingSaves())
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }

    @MainActor func testSwitchingAlbumsDiscardsInFlightIdentityResults() async throws {
        let (original, shoot, state, root) = try await fixture()
        XCTAssertTrue(original.flushPendingSaves())
        let started = expectation(description: "Descriptor worker entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let model = LibraryModel(appDataDirectory: state, defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                 describeFaces: { _ in
            started.fulfill()
            guard release.wait(timeout: .now() + 10) == .success else { throw CocoaError(.userCancelled) }
            return [0: [Float](repeating: 1, count: 128)]
        })
        await model.open(shoot)
        model.refreshPeople()
        await fulfillment(of: [started], timeout: 5)
        let other = root.appendingPathComponent("New shoot")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        await model.open(other)
        release.signal()
        try await build(model)
        XCTAssertEqual(model.folder, other)
        XCTAssertTrue(model.shootPeople.faces.isEmpty)
    }

    @MainActor func testAlbumChangeInvalidatesIndexAndSourceReplacementAbortsCopy() async throws {
        let (model, shoot, _, root) = try await fixture()
        try await build(model)
        try Data("replaced original".utf8).write(to: shoot.appendingPathComponent("B.jpg"))
        do { _ = try await model.exportPeoplePicks(to: root); XCTFail("Changed original exported") } catch { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Shoot – People").path))
        let empty = root.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        await model.open(empty)
        XCTAssertTrue(model.shootPeople.faces.isEmpty)
        XCTAssertFalse(model.hasIndexedPeople)
        try await build(model)
        XCTAssertTrue(model.shootPeople.goodPhotoIDsByPerson.isEmpty)
    }
}
