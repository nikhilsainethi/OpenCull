import CoreGraphics
import XCTest
@testable import CullCore

final class ProfileAlignmentTests: XCTestCase {
    // Two sets of upright 112px-space landmarks from a symmetric synthetic head.
    // The second person's head is turned strongly towards image-left.
    let frontal = [CGPoint(x: 38, y: 60), CGPoint(x: 74, y: 60), CGPoint(x: 56, y: 40),
                   CGPoint(x: 42, y: 20), CGPoint(x: 71, y: 20)]
    let turned = [CGPoint(x: 46, y: 60), CGPoint(x: 66, y: 60), CGPoint(x: 40, y: 40),
                  CGPoint(x: 44, y: 20), CGPoint(x: 59, y: 20)]

    func testProfileRequiresConsistentMeasuredYawAndFrontalFacesKeepTheirAlignment() {
        XCTAssertEqual(ShootFaceMatcher.validatedAlignment(from: frontal, yaw: nil)?.reviewOnly, false)
        XCTAssertNil(ShootFaceMatcher.validatedAlignment(from: turned, yaw: nil))
        XCTAssertNil(ShootFaceMatcher.validatedAlignment(from: turned, yaw: 0.95))
        XCTAssertEqual(ShootFaceMatcher.validatedAlignment(from: turned, yaw: -0.95)?.reviewOnly, true)
        XCTAssertNil(ShootFaceMatcher.validatedAlignment(from: turned, yaw: .nan))
    }

    func testPoseCannotRescueImpossibleOrDegenerateLandmarks() {
        let inconsistent = [CGPoint(x: 38, y: 61), CGPoint(x: 73, y: 61), CGPoint(x: 2, y: 92),
                            CGPoint(x: 36, y: 32), CGPoint(x: 66, y: 32)]
        XCTAssertNil(ShootFaceMatcher.validatedAlignment(from: inconsistent, yaw: -1))
        XCTAssertNil(ShootFaceMatcher.validatedAlignment(from: Array(repeating: .zero, count: 5), yaw: 1))
    }
}
