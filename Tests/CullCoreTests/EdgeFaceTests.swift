import XCTest
@testable import CullCore

final class EdgeFaceTests: XCTestCase {
    private var photo = PhotoItem(url: URL(fileURLWithPath: "/Shoot/group.jpg"))

    private func face(_ box: CGRect) -> FaceInfo {
        FaceInfo(boundingBox: box, sharpness: 200, leftEyeOpenness: 0.3, rightEyeOpenness: 0.3,
                 leftEyeConfidence: 1, rightEyeConfidence: 1, yaw: 0, pitch: 0,
                 leftPupilPosition: CGPoint(x: 0.5, y: 0.5), rightPupilPosition: CGPoint(x: 0.5, y: 0.5))
    }

    private func reconcile(_ boxes: [CGRect], index: inout ShootPeopleIndex) {
        var item = photo
        item.analysis = PhotoAnalysis(pixelWidth: 2000, pixelHeight: 1200, captureDate: nil, sharpness: 200,
                                      subjectSharpness: 200, meanLuminance: 0.5, highlightClipping: 0,
                                      shadowClipping: 0, faces: boxes.map(face))
        index.reconcile(items: [item], fingerprints: [item.id: "unchanged"], descriptors: [:])
    }

    func testPartialBoxesRemainIndividuallyReviewableAtEveryEdge() throws {
        let boxes = [CGRect(x: -0.03, y: 0.2, width: 0.16, height: 0.2),
                     CGRect(x: 0.9, y: 0.2, width: 0.2, height: 0.15),
                     CGRect(x: 0.3, y: -0.05, width: 0.1, height: 0.15),
                     CGRect(x: 0.4, y: 0.92, width: 0.13, height: 0.15),
                     CGRect(x: 0, y: 0.4, width: 0.17, height: 0.2)]
        var index = ShootPeopleIndex()
        reconcile(boxes, index: &index)
        XCTAssertEqual(index.pending.map(\.faceIndex), Array(boxes.indices))
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        for row in index.faces {
            let expected = boxes[row.faceIndex].intersection(unit)
            let visible = try XCTUnwrap(row.boundingBox)
            XCTAssertEqual(visible.minX, expected.minX, accuracy: 0.000001)
            XCTAssertEqual(visible.minY, expected.minY, accuracy: 0.000001)
            XCTAssertEqual(visible.width, expected.width, accuracy: 0.000001)
            XCTAssertEqual(visible.height, expected.height, accuracy: 0.000001)
            if row.faceIndex < 4 {
                XCTAssertEqual(row.automaticBucket, .review)
                XCTAssertTrue(row.reason.lowercased().contains("edge"))
            }
        }
        XCTAssertEqual(index.faces.last?.automaticBucket, .good, "A face merely touching the edge can have complete evidence")
    }

    func testEmptyAndInvalidBoxesCannotBecomeFaces() {
        var index = ShootPeopleIndex()
        reconcile([.zero, .null, .infinite, CGRect(x: -0.2, y: 0.1, width: 0.2, height: 0.2),
                   CGRect(x: 2, y: 0.1, width: 0.1, height: 0.2),
                   CGRect(x: 0.4, y: 0.2, width: -0.2, height: 0.1)], index: &index)
        XCTAssertEqual(index.faces.map(\.faceIndex), [-1])
    }

    func testAddingAnEdgeDetectionPreservesPriorManualRatingsAndFaceIDs() throws {
        var index = ShootPeopleIndex()
        let center = CGRect(x: 0.4, y: 0.3, width: 0.15, height: 0.2)
        let edge = CGRect(x: -0.01, y: 0.4, width: 0.12, height: 0.2)
        reconcile([center], index: &index)
        let stableID = try XCTUnwrap(index.faces.first).id
        XCTAssertTrue(index.assign(faceID: stableID, to: nil))
        XCTAssertTrue(index.setBucket(.bad, for: stableID))
        var restored = try JSONDecoder().decode(ShootPeopleIndex.self, from: JSONEncoder().encode(index))
        reconcile([edge, center], index: &restored)
        XCTAssertEqual(restored.faces.count, 2)
        XCTAssertEqual(restored.faces.first(where: { $0.faceIndex == 1 })?.id, stableID)
        XCTAssertEqual(restored.faces.first(where: { $0.id == stableID })?.manualBucket, .bad)
        XCTAssertEqual(restored.pending.map(\.faceIndex), [0])
    }

    func testAmbiguousOverlapCannotOverwriteManualChoiceAtSameArrayPosition() throws {
        var index = ShootPeopleIndex()
        let box = CGRect(x: 0.4, y: 0.3, width: 0.15, height: 0.2)
        reconcile([box], index: &index)
        let picked = try XCTUnwrap(index.faces.first).id
        XCTAssertTrue(index.assign(faceID: picked, to: nil))
        XCTAssertTrue(index.setBucket(.good, for: picked))
        for _ in 0..<2 {
            reconcile([box, box.offsetBy(dx: 0.01, dy: 0)], index: &index)
            XCTAssertEqual(index.entries(for: 1).map(\.id), [picked])
            XCTAssertNil(index.entries(for: 1).first?.boundingBox)
            XCTAssertEqual(index.entries(for: 1).first?.manualBucket, .good)
            XCTAssertEqual(index.pending.count, 2)
            XCTAssertEqual(Set(index.faces.map(\.id)).count, 3)
            index = try JSONDecoder().decode(ShootPeopleIndex.self, from: JSONEncoder().encode(index))
        }
    }

    func testUnresolvedReanalysisDoesNotEraseManualWork() throws {
        for replacement in [[], [CGRect(x: 0.7, y: 0.6, width: 0.1, height: 0.1)]] {
            var index = ShootPeopleIndex()
            let before = [CGRect(x: 0.1, y: 0.3, width: 0.12, height: 0.2),
                          CGRect(x: 0.35, y: 0.2, width: 0.12, height: 0.2)]
            reconcile(before, index: &index)
            let picked = index.faces[0].id, ignored = index.faces[1].id
            XCTAssertTrue(index.assign(faceID: picked, to: nil))
            XCTAssertTrue(index.setBucket(.good, for: picked))
            XCTAssertTrue(index.setIgnored(true, for: ignored))
            for _ in 0..<2 {
                reconcile(replacement, index: &index)
                XCTAssertEqual(index.entries(for: 1).map(\.id), [picked])
                XCTAssertEqual(index.entries(for: 1).first?.bucket, .good)
                XCTAssertEqual(index.ignored.map(\.id), [ignored])
                XCTAssertNil(index.entries(for: 1).first?.boundingBox)
                XCTAssertEqual(index.pending.count, replacement.count)
                index = try JSONDecoder().decode(ShootPeopleIndex.self, from: JSONEncoder().encode(index))
            }
        }
    }
}
