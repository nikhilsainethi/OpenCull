import AppKit
import CullCore
import XCTest
@testable import OpenCull

final class PeopleBrowserTests: XCTestCase {
    @MainActor func testAlbumReviewHotkeysNeverChangeHiddenPhotoWhileBrowsingPeople() {
        let mode = WorkspaceMode(rawValue: "people")
        XCTAssertNotNil(mode, "People is reachable from the native workspace selector")
        if let mode {
            XCTAssertFalse(ReviewKeyboardNavigation.allows(NSView(), mode: mode))
        }
    }

    func testUncertainMatchCannotOfferPersonAlreadyInThatPhoto() throws {
        let known = try row("a", photo: "group", person: 1, source: "seed")
        let missing = try row("b", photo: "group", person: nil, source: "pending", candidates: [1, 3, 2])
        let other = try row("c", photo: "solo", person: 2, source: "manual")
        let third = try row("d", photo: "another", person: 3, source: "matched")
        let catalog = PeopleBrowserCatalog([known, missing, other, third])
        XCTAssertEqual(catalog.candidates(for: missing), [3, 2])
        XCTAssertEqual(catalog.pending.map(\.id), ["b"])
    }

    func testGroupPhotoRemainsVisibleUnderBothPeopleWithIndependentQuality() throws {
        let good = try row("a", photo: "group", person: 1, source: "seed")
        let bad = try row("b", photo: "group", person: 2, source: "seed", bucket: "bad")
        let uncertain = try row("c", photo: "other", person: nil, source: "pending", bucket: "review")
        let ignored = try row("d", photo: "sky", person: nil, source: "pending", ignored: true)
        let catalog = PeopleBrowserCatalog([good, bad, uncertain, ignored])
        XCTAssertEqual(catalog.personIDs, [1, 2])
        XCTAssertEqual(catalog.members[1]?.first?.photoID, catalog.members[2]?.first?.photoID)
        XCTAssertEqual(catalog.members[1]?.first?.bucket, .good)
        XCTAssertEqual(catalog.members[2]?.first?.bucket, .bad)
        XCTAssertEqual(catalog.ignored.map(\.id), ["d"])
        XCTAssertEqual(catalog.pending.map(\.id), ["c"])
        XCTAssertEqual(catalog.goodCount, 1)
    }

    func testCachedBucketListsKeepSelectionInsideTheFilter() throws {
        let first = try row("a", photo: "one", person: 1, source: "seed")
        let second = try row("b", photo: "two", person: 1, source: "matched", bucket: "bad")
        let catalog = PeopleBrowserCatalog([first, second])
        XCTAssertEqual(catalog.rows(in: .person(1), bucket: .bad).map(\.id), ["b"])
        XCTAssertNil(catalog.selected("a", in: .person(1), bucket: .bad))
        XCTAssertEqual(catalog.selected("b", in: .person(1), bucket: .bad)?.id, "b")
        XCTAssertNil(catalog.selected("b", in: .matches, bucket: nil))
    }

    func testAddingMissedPersonExcludesEveryoneAlreadyInTheGroup() throws {
        let one = try row("a", photo: "group", person: 1, source: "seed")
        let two = try row("b", photo: "group", person: 2, source: "manual", faceIndex: -2)
        let other = try row("c", photo: "solo", person: 3, source: "seed")
        let catalog = PeopleBrowserCatalog([one, two, other])
        XCTAssertEqual(catalog.availablePeople(for: "group"), [3])
    }

    func testReferencePrefersConfirmedFaceCropOverManuallyAssignedWholePhoto() throws {
        let whole = try row("a", photo: "opaque", person: 1, source: "manual", faceIndex: -1)
        let matched = try row("b", photo: "candidate", person: 1, source: "matched")
        let confirmed = try row("c", photo: "known", person: 1, source: "manual")
        XCTAssertEqual(PeopleBrowserCatalog([whole, matched]).referenceByPerson[1]?.id, "b")
        XCTAssertEqual(PeopleBrowserCatalog([whole, matched, confirmed]).referenceByPerson[1]?.id, "c")
    }

    func testRepeatedFacesKeepIndividualReviewAndExcludeOccupiedDestinations() throws {
        let a = try row("a", photo: "frame1", person: nil, source: "pending")
        let b = try row("b", photo: "frame2", person: nil, source: "pending")
        let occupied = try row("c", photo: "frame2", person: 1, source: "seed")
        let other = try row("d", photo: "frame3", person: 2, source: "seed")
        let catalog = PeopleBrowserCatalog([a, b, occupied, other], repeatedMatches: [["a", "b"]])
        XCTAssertEqual(catalog.repeatedKeys, ["a"])
        XCTAssertEqual(catalog.rows(in: .repeated("a"), bucket: nil).map(\.id), ["a", "b"])
        XCTAssertEqual(catalog.availablePeople(forGroup: "a"), [2])
        XCTAssertEqual(catalog.selected("b", in: .repeated("a"), bucket: nil)?.id, "b")
        XCTAssertNil(catalog.selected("d", in: .repeated("a"), bucket: nil))
        XCTAssertEqual(catalog.pending.count, 2)
    }

    // The browser projects persisted rows; fixtures deliberately isolate the projection
    // from the face matching thresholds and quality classifier.
    private func row(_ id: String, photo: String, person: Int?, source: String,
                     candidates: [Int] = [], bucket: String = "good", ignored: Bool = false,
                     faceIndex: Int = 0) throws -> ShootPersonFace {
        var fields: [String: Any] = ["id": id, "photoID": photo, "faceIndex": faceIndex, "identitySource": source,
            "candidatePersonIDs": candidates, "automaticBucket": bucket, "reason": "fixture", "isIgnored": ignored,
            "requiresIdentityConfirmation": source == "pending"]
        if let person { fields["personID"] = person }
        return try JSONDecoder().decode(ShootPersonFace.self, from: JSONSerialization.data(withJSONObject: fields))
    }
}
