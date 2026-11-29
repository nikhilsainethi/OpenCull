import XCTest
@testable import CullCore

final class ShootPeopleIndexTests: XCTestCase {
    let a: [Float] = [1, 0, 0, 0]
    let b: [Float] = [0, 1, 0, 0]

    func face(_ x: CGFloat, eyes: Float = 0.32, focus: Float? = 300, pupils: CGFloat? = 0.5) -> FaceInfo {
        let point = pupils.map { CGPoint(x: $0, y: 0.5) }
        return FaceInfo(boundingBox: CGRect(x: x, y: 0.2, width: 0.14, height: 0.2),
            sharpness: focus, leftEyeOpenness: eyes, rightEyeOpenness: eyes,
            leftEyeConfidence: 0.98, rightEyeConfidence: 0.98, yaw: 0, pitch: 0,
            leftPupilPosition: point, rightPupilPosition: point)
    }

    func shot(_ name: String, _ faces: [FaceInfo]) -> PhotoItem {
        var item = PhotoItem(url: URL(fileURLWithPath: "/shoot/" + name + ".jpg"))
        item.analysis = PhotoAnalysis(pixelWidth: 3000, pixelHeight: 2000, captureDate: nil,
            sharpness: 300, subjectSharpness: 1, meanLuminance: 0.5,
            highlightClipping: 0.01, shadowClipping: 0.02, faces: faces)
        return item
    }

    func index(_ items: [PhotoItem], _ vectors: [String: [Int: [Float]]]) -> ShootPeopleIndex {
        var value = ShootPeopleIndex()
        value.reconcile(items: items, fingerprints: Dictionary(uniqueKeysWithValues: items.map { ($0.id, "v1") }), descriptors: vectors)
        return value
    }

    func testSoloAndGroupSharePersonButOneBlinkOnlyAffectsThatPersonsBucket() throws {
        let group = shot("A-group", [face(0.1), face(0.6, eyes: 0.03)])
        let solo = shot("B-solo", [face(0.4)])
        var value = index([solo, group], [group.id:[0:a, 1:b], solo.id:[0:b]])
        XCTAssertEqual(value.personIDs, [1, 2])
        XCTAssertEqual(value.entries(for: 1, bucket: .good).map(\.photoID), [group.id])
        let personTwo = try XCTUnwrap(value.entries(for: 2, bucket: .bad).first)
        XCTAssertEqual(personTwo.photoID, group.id)
        XCTAssertEqual(value.entries(for: 2, bucket: .good).map(\.photoID), [solo.id])
        XCTAssertTrue(value.setBucket(.good, for: personTwo.id))
        XCTAssertEqual(value.goodPhotoIDsByPerson[2], [group.id, solo.id])
        XCTAssertTrue(value.setBucket(.review, for: personTwo.id))
        XCTAssertEqual(value.goodPhotoIDsByPerson[2], [solo.id])
        XCTAssertTrue(value.setBucket(nil, for: personTwo.id))
        XCTAssertEqual(value.entries(for: 2, bucket: .bad).count, 1)
    }

    func testConflictingAndUnavailableIdentityStayOutsideEveryFolder() throws {
        let both = shot("A", [face(0.1), face(0.6)])
        let uncertain = shot("B", [face(0.2), face(0.55)])
        var value = index([uncertain, both], [both.id:[0:a, 1:b], uncertain.id:[0:[0.707,0.707,0,0]]])
        XCTAssertEqual(value.pending.count, 2)
        let amb = try XCTUnwrap(value.pending.first { $0.faceIndex == 0 })
        XCTAssertEqual(Set(amb.candidatePersonIDs), [1, 2])
        let missing = try XCTUnwrap(value.pending.first { $0.faceIndex == 1 })
        XCTAssertFalse(value.setBucket(.good, for: missing.id))
        XCTAssertTrue(value.assign(faceID: amb.id, to: 1))
        XCTAssertFalse(value.assign(faceID: missing.id, to: 1))
        XCTAssertTrue(value.assign(faceID: missing.id, to: nil))
        XCTAssertEqual(value.personIDs, [1,2,3])
        XCTAssertTrue(value.pending.isEmpty)
    }

    func testTwoCompetingFacesNeverSilentlyTakeTheSamePerson() {
        let solo = shot("A", [face(0.2)])
        let lookalikes = shot("B", [face(0.2), face(0.65)])
        let value = index([solo, lookalikes], [solo.id:[0:a], lookalikes.id:[0:a, 1:a]])
        XCTAssertEqual(value.personIDs, [1])
        XCTAssertEqual(value.pending.count, 2)
        XCTAssertTrue(value.pending.allSatisfy { $0.candidatePersonIDs == [1] })
    }

    func testUncertainGazeBorderlineSoftnessAndMissingMeasurementsBelongInReview() {
        let group = shot("A", [face(0.03,pupils: 0.90), face(0.22,pupils: nil),
            face(0.42,focus: 63), face(0.59,focus:nil), face(0.80,focus:10)])
        let value = index([group], [group.id:[0:a,1:b,2:a,3:b,4:a]])
        XCTAssertEqual(value.faces.map(\.bucket), [.review,.review,.review,.review,.bad])
        XCTAssertTrue(value.faces.allSatisfy { !$0.reason.isEmpty })
    }

    func testRoundTripHideRestoreReorderedFacesAndSourceReplacement() throws {
        let group = shot("A", [face(0.1),face(0.6)])
        var value = index([group], [group.id:[0:a, 1:b]])
        let old = try XCTUnwrap(value.entries(for: 2).first)
        XCTAssertTrue(value.setBucket(.bad, for: old.id))
        value = try JSONDecoder().decode(ShootPeopleIndex.self, from: JSONEncoder().encode(value))
        XCTAssertTrue(value.faces.isEmpty)
        value.reconcile(items: [], fingerprints: [:], descriptors: [:])
        let reordered = shot("A", [face(0.6), face(0.1)])
        value.reconcile(items: [reordered], fingerprints: [group.id:"v1"], descriptors: [group.id:[0:b,1:a]])
        XCTAssertEqual(value.entries(for: 2).first?.id, old.id)
        XCTAssertEqual(value.entries(for: 2).first?.faceIndex, 0)
        XCTAssertEqual(value.entries(for: 2).first?.manualBucket, .bad)
        var unreadable = reordered
        unreadable.analysis = nil
        value.reconcile(items: [unreadable], fingerprints: [group.id:"v1"], descriptors: [:])
        XCTAssertTrue(value.faces.isEmpty)
        value.reconcile(items: [group], fingerprints: [group.id:"v2"], descriptors: [group.id:[0:a,1:b]])
        XCTAssertFalse(value.setBucket(.bad, for: old.id))
        XCTAssertTrue(value.faces.allSatisfy { $0.manualBucket == nil })
        XCTAssertFalse(value.personIDs.contains(2))
    }

    func testNoFaceReviewAndIgnoreRestoreRemainManualAcrossReconciliation() throws {
        let empty = shot("B", [])
        let solo = shot("A", [face(0.2)])
        var value = index([empty, solo], [solo.id:[0:a]])
        let unknown = try XCTUnwrap(value.pending.first)
        XCTAssertEqual(unknown.faceIndex, -1)
        XCTAssertEqual(unknown.automaticBucket, .review)
        XCTAssertTrue(value.setIgnored(true, for: unknown.id))
        XCTAssertTrue(value.pending.isEmpty)
        XCTAssertEqual(value.ignored.map(\.id), [unknown.id])
        XCTAssertTrue(value.setIgnored(false, for: unknown.id))
        XCTAssertTrue(value.assign(faceID: unknown.id, to: 1))
        XCTAssertEqual(value.goodPhotoIDsByPerson[1], [solo.id])
        XCTAssertTrue(value.setBucket(.good, for: unknown.id))
        XCTAssertEqual(value.goodPhotoIDsByPerson[1], [solo.id, empty.id])
        let rated = try XCTUnwrap(value.entries(for: 1).first { $0.photoID == solo.id })
        XCTAssertTrue(value.setIgnored(true, for: rated.id))
        XCTAssertTrue(value.setIgnored(false, for: rated.id))
        value.reconcile(items: [solo,empty], fingerprints: [solo.id:"v1",empty.id:"v1"], descriptors: [solo.id:[0:a]])
        XCTAssertEqual(value.pending.map(\.id), [rated.id], "Restoring should ask for identity again.")
    }

    func testChangingPersonClearsPreviousPersonsOverrideAndCannotLeaveStaleCandidates() throws {
        let first = shot("A", [face(0.2)])
        let maybe = shot("B", [face(0.2)])
        var value = index([first, maybe], [first.id:[0:a],maybe.id:[0:[0.36,0.93,0,0]]])
        let unknown = try XCTUnwrap(value.pending.first)
        XCTAssertEqual(unknown.candidatePersonIDs, [1])
        let known = try XCTUnwrap(value.entries(for: 1).first)
        XCTAssertTrue(value.setBucket(.bad, for: known.id))
        XCTAssertTrue(value.assign(faceID: known.id, to: nil))
        XCTAssertEqual(value.entries(for: 2).first?.manualBucket, nil)
        XCTAssertTrue(try XCTUnwrap(value.pending.first).candidatePersonIDs.isEmpty)
    }

    func testUnrepresentedKnownPersonCannotSilentlyBeDuplicatedWhenNewFacesArrive() {
        let known = shot("A", [face(0.3)])
        let portrait = shot("B", [face(0.8)])
        var value = index([known], [known.id:[0:a]])
        value.reconcile(items: [known,portrait], fingerprints: [known.id:"v1",portrait.id:"v1"],
                        descriptors: [portrait.id:[0:a]])
        XCTAssertEqual(value.personIDs, [1])
        XCTAssertEqual(value.pending.map(\.photoID), [portrait.id])
    }

    func testCorruptStoredDuplicateMembershipCannotProduceDuplicateExport() throws {
        let group = shot("A", [face(0.1),face(0.6)])
        let value = index([group], [group.id:[0:a,1:b]])
        let encoder = JSONEncoder()
        let encoded = try encoder.encode(value)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String:Any])
        var photos = try XCTUnwrap(json["photos"] as? [String:Any])
        var photo = try XCTUnwrap(photos[group.id] as? [String:Any])
        var rows = try XCTUnwrap(photo["rows"] as? [[String:Any]])
        rows[1]["personID"] = rows[0]["personID"]
        photo["rows"] = rows; photos[group.id] = photo; json["photos"] = photos
        XCTAssertThrowsError(try JSONDecoder().decode(ShootPeopleIndex.self,from: JSONSerialization.data(withJSONObject: json)))
    }

    func testManuallyAddAMissedPersonToAGroupAndPersistWithoutDuplicate() throws {
        let group = shot("A", [face(0.3)])
        let solo = shot("B", [face(0.2)])
        let vectors = [group.id:[0:a],solo.id:[0:b]]
        var value = index([group,solo],vectors)
        XCTAssertTrue(value.addMissingPerson(photoID: group.id, to: 2))
        XCTAssertFalse(value.addMissingPerson(photoID: group.id, to: 2))
        let missed = try XCTUnwrap(value.entries(for: 2,bucket:.review).first)
        XCTAssertLessThan(missed.faceIndex, 0)
        XCTAssertTrue(value.setBucket(.good,for:missed.id))
        value = try JSONDecoder().decode(ShootPeopleIndex.self,from:JSONEncoder().encode(value))
        value.reconcile(items:[solo,group],fingerprints:[group.id:"v1",solo.id:"v1"],descriptors:vectors)
        XCTAssertEqual(value.goodPhotoIDsByPerson[2], [group.id,solo.id])
        XCTAssertTrue(value.pending.isEmpty)
        value.reconcile(items:[group,solo], fingerprints:[group.id:"changed",solo.id:"v1"], descriptors:vectors)
        XCTAssertEqual(value.goodPhotoIDsByPerson[2], [solo.id])
    }

    func testWholePhotoCanBeFiledForSeveralPeopleWithoutASecondInboxCopy() {
        let group = shot("A", [])
        var value = index([group],[:])
        XCTAssertTrue(value.addMissingPerson(photoID: group.id, to: nil))
        XCTAssertTrue(value.addMissingPerson(photoID: group.id, to: nil))
        XCTAssertEqual(value.entries(for:1,bucket:.review).count,1)
        XCTAssertEqual(value.entries(for:2,bucket:.review).count,1)
        XCTAssertTrue(value.pending.isEmpty)
        value.reconcile(items:[group], fingerprints:[group.id:"v1"], descriptors:[:])
        XCTAssertEqual(value.personIDs,[1,2])
        XCTAssertTrue(value.pending.isEmpty)
        XCTAssertTrue(value.goodPhotoIDsByPerson.isEmpty)
    }

    func testCancelledScanDoesNotInstallPartialFolderChanges() {
        let first = shot("A", [face(0.1)])
        var value = index([first], [first.id:[0:a]])
        let before = value
        let batch = (0..<50).map { shot("B-\($0)", [face(0.1)]) }
        var checks = 0
        value.reconcile(items:batch, fingerprints: Dictionary(uniqueKeysWithValues: batch.map { ($0.id,"v1") }),
            descriptors: [:], isCancelled: { checks += 1; return checks >= 4 })
        XCTAssertEqual(value, before)
        XCTAssertLessThan(checks, 10)
    }

    func testAlreadyFlaggedIdentityStaysInReviewUntilAPersonAnswers() throws {
        let a1 = shot("A",[face(0.1)]), a2 = shot("B",[face(0.1)])
        var value = index([a1,a2],[a1.id:[0:a],a2.id:[0:[0.35,0.94,0,0]]])
        let uncertain = try XCTUnwrap(value.pending.first)
        value.reconcile(items:[a1,a2],fingerprints:[a1.id:"v1",a2.id:"v1"],
                        descriptors:[a1.id:[0:a],a2.id:[0:a]])
        XCTAssertEqual(value.pending.map(\.id),[uncertain.id])
        XCTAssertEqual(value.goodPhotoIDsByPerson[1],[a1.id])
        XCTAssertTrue(value.assign(faceID: uncertain.id,to:1))
        XCTAssertEqual(value.goodPhotoIDsByPerson[1],[a1.id,a2.id])
    }
}
