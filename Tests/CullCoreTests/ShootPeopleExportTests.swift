import XCTest
@testable import CullCore

final class ShootPeopleExportTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OpenCull-PeopleExport-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func file(_ root: URL, _ name: String, _ bytes: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes.utf8).write(to: url)
        return url
    }

    func testOriginalBytesPairAndSidecarGoToEachGoodPersonWithoutNameCollisions() throws {
        let root = try directory(), shoot = root.appendingPathComponent("Wedding"), destination = root.appendingPathComponent("Delivery")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let raw = try file(shoot, "Card A/DSC001.ARW", "raw"), jpeg = try file(shoot, "Card A/DSC001.JPG", "jpeg")
        let xmp = try file(shoot, "Card A/DSC001.xmp", "original sidecar")
        let other = try file(shoot, "Card B/DSC001.JPG", "other person")
        let group = PhotoItem(url: raw, companions: [jpeg]), solo = PhotoItem(url: other)
        let delivered = try ShootPeopleExporter.export([1:[group, solo], 2:[group], 3:[]], from: shoot, to: destination)
        for person in ["Person 1","Person 2"] {
            for url in [raw,jpeg,xmp] {
                let copied = delivered.appendingPathComponent(person + "/Card A/" + url.lastPathComponent)
                XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: url))
            }
        }
        XCTAssertEqual(try String(contentsOf: delivered.appendingPathComponent("Person 1/Card B/DSC001.JPG")), "other person")
        XCTAssertFalse(FileManager.default.fileExists(atPath: delivered.appendingPathComponent("Person 2/Card B").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: delivered.appendingPathComponent("Person 3").path))
        let second = try ShootPeopleExporter.export([2:[solo]], from: shoot, to: destination)
        XCTAssertNotEqual(delivered, second)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.appendingPathComponent("Person 1").path))
        XCTAssertEqual(try String(contentsOf: raw), "raw")
    }

    func testLateSourceChangeRollsBackEntireDeliveryAndPreservesExistingFolder() throws {
        let root = try directory(), shoot = root.appendingPathComponent("Party"), destination = root.appendingPathComponent("Export")
        let existing = try file(destination, "Party – People/keep", "keep")
        let a = PhotoItem(url: try file(shoot, "a.jpg", "a")), b = PhotoItem(url: try file(shoot, "b.jpg", "b"))
        XCTAssertThrowsError(try ShootPeopleExporter.export([1:[a,b]], from: shoot, to: destination, validate: { $0.id != b.id }))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["Party – People"])
        XCTAssertEqual(try String(contentsOf: existing), "keep")
    }

    func testRecursiveScanOfShootSkipsDeliveriesButOpeningADeliveryStillWorks() throws {
        let root = try directory(), shoot = root.appendingPathComponent("Shoot")
        let photo = PhotoItem(url: try file(shoot, "Card A/one.jpg", "one"))
        let delivery = try ShootPeopleExporter.export([1: [photo], 2: [photo]], from: shoot, to: shoot)
        XCTAssertEqual(try PhotoScanner.scan(folder: shoot, recursive: true).map(\.fileName), ["one.jpg"])
        XCTAssertEqual(try PhotoScanner.scan(folder: delivery, recursive: true).map(\.fileName), ["one.jpg", "one.jpg"])
    }

    func testRejectsForeignSourceAndSymbolicSidecar() throws {
        let root = try directory(), shoot = root.appendingPathComponent("Shoot"), out = root.appendingPathComponent("Export")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let photo = PhotoItem(url: try file(shoot, "one.jpg", "one")), foreign = try file(root, "two.jpg", "two")
        XCTAssertThrowsError(try ShootPeopleExporter.export([1:[PhotoItem(url: foreign)]], from: shoot, to: out))
        try FileManager.default.createSymbolicLink(at: shoot.appendingPathComponent("one.xmp"), withDestinationURL: foreign)
        XCTAssertThrowsError(try ShootPeopleExporter.export([1:[photo]], from: shoot, to: out))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }
}
