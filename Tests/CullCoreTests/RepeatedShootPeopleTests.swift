import XCTest
@testable import CullCore

final class RepeatedShootPeopleTests: XCTestCase {
    private func vector(_ angle: Double) -> [Float] {
        let r = angle * Double.pi / 180
        return [Float(cos(r)), Float(sin(r)), 0]
    }

    private func shot(_ name: String, _ angles: [Double]) -> (PhotoItem, [Int: [Float]]) {
        var photo = PhotoItem(url: URL(fileURLWithPath: "/repeat/" + name + ".jpg"))
        let faces = angles.indices.map { i in
            FaceInfo(boundingBox: CGRect(x: 0.1 + 0.3 * Double(i), y: 0.2, width: 0.15, height: 0.18), sharpness: 80)
        }
        photo.analysis = PhotoAnalysis(pixelWidth: 1200, pixelHeight: 900, captureDate: nil,
            sharpness: 80, subjectSharpness: 80, meanLuminance: 0.5, highlightClipping: 0, shadowClipping: 0, faces: faces)
        return (photo, Dictionary(uniqueKeysWithValues: angles.enumerated().map { ($0, vector($1)) }))
    }

    private func refresh(_ value: inout ShootPeopleIndex, _ input: [(PhotoItem, [Int: [Float]])]) {
        value.reconcile(items: input.map(\.0), fingerprints: Dictionary(uniqueKeysWithValues: input.map { ($0.0.id, "v1") }),
                        descriptors: Dictionary(uniqueKeysWithValues: input.map { ($0.0.id, $0.1) }))
    }

    func testFreshScanUsesTwoStrongIndependentReferencePhotos() {
        let input = [shot("A", [0]), shot("B", [48]), shot("C", [50]), shot("D", [71])]
        var value = ShootPeopleIndex()
        refresh(&value, input)
        XCTAssertEqual(value.entries(for: 1).count, 4)
        var single = ShootPeopleIndex()
        refresh(&single, [input[0], input[1], input[3]])
        XCTAssertEqual(single.pending.map(\.photoID), [input[3].0.id], "A single nearby automatic match must not propagate an identity.")
    }

    func testRepeatedUnassignedFacesAreReviewedTogetherAndConfirmedAtomically() throws {
        let input = [shot("A", [0]), shot("B", [70]), shot("C", [71]), shot("D", [72])]
        var value = ShootPeopleIndex()
        refresh(&value, input)
        let pending = value.pending
        XCTAssertEqual(value.personIDs, [1])
        XCTAssertEqual(value.repeatedMatches, [pending.map(\.id)])
        XCTAssertFalse(value.assignRepeated(faceID: pending[0].id, to: 999))
        XCTAssertNil(value.faces.first(where: { $0.id == pending[0].id })?.personID)
        XCTAssertTrue(value.assignRepeated(faceID: pending[0].id, to: nil))
        XCTAssertTrue(value.pending.isEmpty)
        XCTAssertTrue(value.repeatedMatches.isEmpty)
        XCTAssertEqual(value.entries(for: 2).map(\.identitySource), [.manual, .manual, .manual])
        var reopened = try JSONDecoder().decode(ShootPeopleIndex.self, from: JSONEncoder().encode(value))
        refresh(&reopened, input)
        XCTAssertEqual(reopened.entries(for: 2).map(\.id), pending.map(\.id))
    }

    func testBatchCannotCollideWithAPersonInAnyMemberPhotoAndHonorsOutlierRemoval() throws {
        let input = [shot("A", [0]), shot("B", [0, 72]), shot("C", [71]), shot("D", [73])]
        var value = ShootPeopleIndex()
        refresh(&value, input)
        let pending = value.pending
        XCTAssertEqual(value.repeatedMatches, [pending.map(\.id)])
        XCTAssertFalse(value.assignRepeated(faceID: pending.last!.id, to: 1))
        XCTAssertEqual(value.pending.count, 3)
        XCTAssertTrue(value.setIgnored(true, for: pending[0].id))
        XCTAssertEqual(value.repeatedMatches, [Array(pending.dropFirst()).map(\.id)])
        XCTAssertTrue(value.assignRepeated(faceID: pending.last!.id, to: 1))
        XCTAssertEqual(value.ignored.map(\.id), [pending[0].id])
    }

    func testTwoFacesInOnePhotoCannotJoinOneRepeatedGroup() {
        let input = [shot("A", [0]), shot("B", [70,70]), shot("C", [70])]
        var value = ShootPeopleIndex()
        refresh(&value, input)
        let lookup = Dictionary(uniqueKeysWithValues: value.faces.map { ($0.id,$0.photoID) })
        for members in value.repeatedMatches {
            XCTAssertEqual(Set(members.compactMap { lookup[$0] }).count, members.count)
        }
        XCTAssertEqual(value.pending.count, 3)
    }

    func testPreviouslyQueuedAppearanceStillNeedsConfirmationWithBetterReferences() throws {
        let input = [shot("A", [0]), shot("B", [48]), shot("C", [50]), shot("D", [71])]
        var index = ShootPeopleIndex()
        refresh(&index, [input[0],input[3]])
        let queued = try XCTUnwrap(index.pending.first)
        refresh(&index, input)
        XCTAssertEqual(index.pending.map(\.id), [queued.id])
    }
    func testSupplementalEvidenceGroupsStrongProfileRepeatsWithoutFilingOrExporting() throws {
        let input = [shot("A", [0]), shot("B", [0]), shot("C", [0]), shot("D", [0]), shot("E", [0])]
        let items = input.map(\.0)
        var value = ShootPeopleIndex()
        value.reconcile(items: items, fingerprints: Dictionary(uniqueKeysWithValues: items.map { ($0.id, "v1") }),
                        descriptors: Dictionary(uniqueKeysWithValues: input.map { ($0.0.id,$0.1) }),
                        reviewOnly: [items[3].id: [0], items[4].id: [0]])
        XCTAssertEqual(value.pending.map(\.photoID), [items[3].id,items[4].id])
        XCTAssertEqual(value.repeatedMatches.first, value.pending.map(\.id))
        XCTAssertEqual(value.entries(for: 1).count, 3)
        XCTAssertTrue(value.assignRepeated(faceID: try XCTUnwrap(value.pending.first?.id), to: 1))
        XCTAssertEqual(value.entries(for: 1).count, 5)
    }
    func testSupplementalProfilesCannotBridgeTwoFrontalReviewGroups() {
        let input = [shot("A", [0]), shot("B", [70]), shot("C", [71]), shot("D", [70]), shot("E", [71])]
        let items = input.map(\.0)
        var value = ShootPeopleIndex()
        value.reconcile(items: items, fingerprints: Dictionary(uniqueKeysWithValues: items.map { ($0.id, "v1") }),
                        descriptors: Dictionary(uniqueKeysWithValues: input.map { ($0.0.id,$0.1) }),
                        reviewOnly: [items[3].id: [0], items[4].id: [0]])
        XCTAssertEqual(value.repeatedMatches.map(\.count), [2,2], "Less reliable geometry must be corroborated within its own pool.")
    }

    func testMarginalDirectMatchCannotPropagateItsIdentityToAnotherPhoto() {
        let input = [shot("A", [0]), shot("B", [56.5]), shot("C", [52]), shot("D", [72])]
        var value = ShootPeopleIndex()
        refresh(&value, input)
        XCTAssertEqual(value.entries(for: 1).map(\.photoID), input.prefix(3).map { $0.0.id })
        XCTAssertEqual(value.pending.map(\.photoID), [input[3].0.id])
    }

    func testUnscoredKnownRivalRequiresDirectIdentityConfirmation() {
        let input = [shot("A", [0]), shot("B", []), shot("C", [0])]
        var value = ShootPeopleIndex()
        refresh(&value, Array(input.prefix(2)))
        XCTAssertTrue(value.addMissingPerson(photoID: input[1].0.id, to: nil))
        refresh(&value, input)
        XCTAssertEqual(value.pending.map(\.photoID), [input[2].0.id])
        XCTAssertEqual(value.pending.first?.candidatePersonIDs, [1])
    }

    func testReturningUnassignedFaceCannotSeedADuplicatePersonOnUpgrade() {
        let known = shot("A", [0])
        let previous = shot("B", [90])
        var value = ShootPeopleIndex()
        refresh(&value, [known, (previous.0, [:])])
        var partial = value
        refresh(&partial, [previous])
        XCTAssertTrue(partial.personIDs.isEmpty, "A temporarily hidden person still establishes the original shoot.")
        XCTAssertEqual(partial.pending.map(\.photoID), [previous.0.id])
        var emptyGallery = ShootPeopleIndex()
        refresh(&emptyGallery, [(previous.0, [:])])
        refresh(&emptyGallery, [previous])
        XCTAssertEqual(emptyGallery.personIDs, [1], "A shoot with no previous person can start after extraction recovers.")
        refresh(&value, [known, previous])
        XCTAssertEqual(value.personIDs, [1])
        XCTAssertEqual(value.pending.map(\.photoID), [previous.0.id])
        refresh(&value, [known, previous, shot("C", [90])])
        XCTAssertEqual(value.personIDs, [1, 2], "A fresh, distinct appearance can still seed a new person.")
    }
}
