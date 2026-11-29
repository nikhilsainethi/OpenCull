import CoreImage
import XCTest
@testable import CullCore

final class ShootFaceMatcherTests: XCTestCase {
    func testSimilarityRejectsInvalidAndComparesIndependentOfScale() throws {
        XCTAssertEqual(try XCTUnwrap(ShootFaceMatcher.similarity([3, 4], [6, 8])), 1, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(ShootFaceMatcher.similarity([-1, 0], [1, 0])), -1, accuracy: 0.0001)
        XCTAssertNil(ShootFaceMatcher.similarity([0, 0], [1, 0]))
        XCTAssertNil(ShootFaceMatcher.similarity([.nan, 1], [1, 0]))
        XCTAssertNil(ShootFaceMatcher.similarity([1], [1, 0]))
        XCTAssertNil(ShootFaceMatcher.similarity([], []))
    }

    func testAlignmentRecoversRotationTranslationAndScaleWithoutMirroring() throws {
        let source = [CGPoint(x: 82, y: 94), CGPoint(x: 152, y: 89), CGPoint(x: 120, y: 73),
                      CGPoint(x: 94, y: 50), CGPoint(x: 145, y: 46)]
        let expected = CGAffineTransform(a: 0.46, b: 0.14, c: -0.14, d: 0.46, tx: 5, ty: 9)
        let target = source.map { $0.applying(expected) }
        let transform = try XCTUnwrap(ShootFaceMatcher.alignment(from: source, to: target))
        for (p, q) in zip(source, target) {
            XCTAssertEqual(p.applying(transform).x, q.x, accuracy: 0.0001)
            XCTAssertEqual(p.applying(transform).y, q.y, accuracy: 0.0001)
        }
        XCTAssertNil(ShootFaceMatcher.alignment(from: Array(repeating: CGPoint.zero, count: 5), to: target))
        var invalid = source
        invalid[0].x = .nan
        XCTAssertNil(ShootFaceMatcher.alignment(from: invalid, to: target))
    }

    func testBundledModelProducesUnitDescriptorsAndUsesImageContent() throws {
        // Structured deterministic textures exercise real local model inference, independent of a camera roll.
        let extent = CGRect(x: 0, y: 0, width: 112, height: 112)
        let base = CIImage(color: CIColor(red: 0.3, green: 0.4, blue: 0.5)).cropped(to: extent)
        let stripe = CIImage(color: CIColor(red: 0.9, green: 0.8, blue: 0.7))
        let first = stripe.cropped(to: CGRect(x: 16, y: 10, width: 22, height: 80)).composited(over: base)
        let second = stripe.cropped(to: CGRect(x: 10, y: 65, width: 80, height: 22)).composited(over: base)
        let vector = try ShootFaceMatcher.alignedDescriptor(first)
        XCTAssertEqual(vector.count, 128)
        XCTAssertEqual(vector.reduce(Float(0)) { $0 + $1 * $1 }, 1, accuracy: 0.001)
        let duplicate = try ShootFaceMatcher.alignedDescriptor(first)
        XCTAssertGreaterThan(try XCTUnwrap(ShootFaceMatcher.similarity(vector, duplicate)), 0.999)
        let different = try ShootFaceMatcher.alignedDescriptor(second)
        XCTAssertLessThan(try XCTUnwrap(ShootFaceMatcher.similarity(vector, different)), 0.98)
    }
}
