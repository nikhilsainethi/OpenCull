import CoreImage
import CoreML
import Foundation
import Vision

/// Generates local face-specific descriptors only when indexing a shoot's people.
/// The keys refer to the original PhotoAnalysis.faces array, including any skipped faces.
public enum ShootFaceMatcher {
    // Conservative cosine bands for our Vision alignment of the bundled SFace model.
    // These are operating thresholds, not probabilities. Callers also check runner-up ambiguity.
    public static let autoThreshold: Float = 0.55
    public static let reviewThreshold: Float = 0.28

    private enum ModelError: LocalizedError {
        case missing, invalidOutput, pixelBuffer
        var errorDescription: String? {
            switch self {
            case .missing: return "The local face recognition model is missing from OpenCull."
            case .invalidOutput: return "The local face recognition model returned an invalid descriptor."
            case .pixelBuffer: return "The face crop could not be prepared."
            }
        }
    }

    private static let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
    private static let extent = CGRect(x: 0, y: 0, width: 112, height: 112)

    // Published SFace alignment in a 112x112 RGB image, converted to Core Image's bottom-left origin.
    private static let template = [
        CGPoint(x: 38.2946, y: 112 - 51.6963), CGPoint(x: 73.5318, y: 112 - 51.5014),
        CGPoint(x: 56.0252, y: 112 - 71.7366), CGPoint(x: 41.5493, y: 112 - 92.3655),
        CGPoint(x: 70.7299, y: 112 - 92.2041)
    ]

    private static let model = Result<MLModel, Error> {
        guard let file = modelResource() else { throw ModelError.missing }
        let compiled = try MLModel.compileModel(at: file)
        let config = MLModelConfiguration()
        config.computeUnits = .all
        return try MLModel(contentsOf: compiled, configuration: config)
    }

    private final class ResourceAnchor {}

    private static func modelResource() -> URL? {
        func file(in bundle: Bundle) -> URL? {
            bundle.url(forResource: "SFace", withExtension: "mlmodel", subdirectory: "PersonRecognition")
        }
        if let packaged = file(in: .main) { return packaged }

        // The distributed app stages the resource directly. SwiftPM places it in a
        // package bundle for CLI/tests. An incomplete installation must throw an
        // actionable error; the generated Bundle.module accessor can trap in that case.
        let anchor = Bundle(for: ResourceAnchor.self)
        var roots = [Bundle.main.resourceURL, anchor.resourceURL, Bundle.main.bundleURL,
                     anchor.bundleURL.deletingLastPathComponent()]
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["PACKAGE_RESOURCE_BUNDLE_PATH"] {
            roots.append(URL(fileURLWithPath: path))
        }
        #endif
        for root in roots.compactMap({ $0 }) {
            let url = root.appendingPathComponent("OpenCull_CullCore.bundle")
            if let bundle = Bundle(url: url), let model = file(in: bundle) { return model }
        }
        return nil
    }

    /// Cosine similarity. Invalid or incomparable vectors have no match score.
    public static func similarity(_ a: [Float], _ b: [Float]) -> Float? {
        guard !a.isEmpty, a.count == b.count else { return nil }
        var dot = 0.0, lhs = 0.0, rhs = 0.0
        for i in a.indices {
            let x = Double(a[i]), y = Double(b[i])
            dot += x * y
            lhs += x * x
            rhs += y * y
        }
        let norm = sqrt(lhs * rhs)
        guard norm.isFinite, norm > 0 else { return nil }
        return Float(max(-1, min(1, dot / norm)))
    }

    public static func descriptors(for item: PhotoItem) throws -> [Int: [Float]] {
        let faces = item.analysis?.faces ?? []
        guard !faces.isEmpty else { return [:] }
        try Task.checkCancellation()
        // Decode the same upright representation as PhotoAnalyzer, including its RAW fallback.
        var input = ImageLoader.loadImage(url: item.url, maxPixelSize: 1600)
        if input == nil, let fallback = item.companions.first(where: { !ImageLoader.isRaw($0) }) {
            input = ImageLoader.loadImage(url: fallback, maxPixelSize: 1600)
        }
        guard let image = input else { throw AnalysisError.cannotDecode(item.url) }
        let size = CGSize(width: image.width, height: image.height)
        let boxes = faces.indices.compactMap { idx -> (Int, CGRect)? in
            let box = faces[idx].boundingBox
            guard box.origin.x.isFinite, box.origin.y.isFinite, box.width.isFinite, box.height.isFinite,
                  box.size.width * size.width >= 36, box.size.height * size.height >= 36,
                  box.minX >= 0, box.maxX <= 1.0001, box.minY >= 0, box.maxY <= 1.0001 else { return nil }
            return (idx, CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
        }
        guard !boxes.isEmpty else { return [:] }
        let request = VNDetectFaceLandmarksRequest()
        request.inputFaceObservations = boxes.map { VNFaceObservation(boundingBox: $0.1) }
        try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
        let source = CIImage(cgImage: image)
        var vectors: [Int: [Float]] = [:]
        for observation in request.results ?? [] {
            try Task.checkCancellation()
            // Vision does not guarantee detection order. Reassociate each landmark set only
            // with a single unambiguous original box before indexing the descriptor.
            let matches = boxes.filter { overlap($0.1, observation.boundingBox) >= 0.75 }
            guard matches.count == 1, let index = matches.first?.0, vectors[index] == nil,
                  let points = landmarks(observation, size: size),
                  let transform = alignment(from: points, to: template) else { continue }
            let residual = zip(points, template).reduce(0.0) { sum, pair in
                let projected = pair.0.applying(transform)
                let dx = Double(projected.x - pair.1.x), dy = Double(projected.y - pair.1.y)
                return sum + dx * dx + dy * dy
            }
            guard sqrt(residual / 5) <= 7 else { continue }
            vectors[index] = try alignedDescriptor(source.transformed(by: transform))
        }
        return vectors
    }

    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull else { return 0 }
        let area = intersection.width * intersection.height
        return area / (a.width * a.height + b.width * b.height - area)
    }

    private static func landmarks(_ face: VNFaceObservation, size: CGSize) -> [CGPoint]? {
        guard let landmarks = face.landmarks else { return nil }
        func center(_ region: VNFaceLandmarkRegion2D?) -> CGPoint? {
            let points = region?.pointsInImage(imageSize: size) ?? []
            guard !points.isEmpty else { return nil }
            return CGPoint(x: points.reduce(0) { $0 + $1.x } / CGFloat(points.count),
                           y: points.reduce(0) { $0 + $1.y } / CGFloat(points.count))
        }
        guard let eye1 = center(landmarks.leftEye), let eye2 = center(landmarks.rightEye),
              hypot(eye1.x - eye2.x, eye1.y - eye2.y) >= 12,
              let nose = landmarks.noseCrest?.pointsInImage(imageSize: size).min(by: { $0.y < $1.y }),
              let lips = landmarks.outerLips?.pointsInImage(imageSize: size),
              let leftMouth = lips.min(by: { $0.x < $1.x }), let rightMouth = lips.max(by: { $0.x < $1.x })
        else { return nil }
        return [eye1, eye2].sorted { $0.x < $1.x } + [nose, leftMouth, rightMouth]
    }

    /// Least-squares translation, rotation and uniform scale from measured to canonical landmarks.
    static func alignment(from source: [CGPoint], to target: [CGPoint]) -> CGAffineTransform? {
        guard source.count == 5, target.count == 5 else { return nil }
        func mean(_ points: [CGPoint]) -> CGPoint {
            CGPoint(x: points.reduce(0) { $0 + $1.x } / 5, y: points.reduce(0) { $0 + $1.y } / 5)
        }
        let s = mean(source), t = mean(target)
        var dot = CGFloat.zero, cross = CGFloat.zero, energy = CGFloat.zero
        for (p, q) in zip(source, target) {
            let x = p.x - s.x, y = p.y - s.y, u = q.x - t.x, v = q.y - t.y
            dot += x * u + y * v
            cross += x * v - y * u
            energy += x * x + y * y
        }
        guard energy.isFinite, energy > 0.001 else { return nil }
        let a = dot / energy, b = cross / energy
        guard a.isFinite, b.isFinite, a * a + b * b > 0.000001 else { return nil }
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: t.x - a * s.x + b * s.y, ty: t.y - b * s.x - a * s.y)
    }

    static func alignedDescriptor(_ image: CIImage) throws -> [Float] {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, 112, 112, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess,
              let buffer else { throw ModelError.pixelBuffer }
        context.render(image, to: buffer, bounds: extent, colorSpace: rgb)
        let input = try MLDictionaryFeatureProvider(dictionary: ["data": MLFeatureValue(pixelBuffer: buffer)])
        let output = try model.get().prediction(from: input)
        guard let vector = output.featureValue(for: "fc1")?.multiArrayValue, vector.count == 128,
              let normalized = Embedding.normalized((0..<128).map { vector[$0].floatValue }) else { throw ModelError.invalidOutput }
        return normalized.values
    }
}
