import CoreGraphics
import Foundation

/// Aesthetic intent changes which measurements need a person's review.
public enum ShootingIntent: String, Codable, Sendable, CaseIterable, Identifiable {
    case general, posedPortrait, groupPortrait, candid, creative

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .general: return "General photography"
        case .posedPortrait: return "Posed portrait"
        case .groupPortrait: return "Posed group"
        case .candid: return "Candid / documentary"
        case .creative: return "Creative / intentional blur"
        }
    }
    public var help: String {
        switch self {
        case .general: return "Check focus and clear blinks; camera attention is neutral."
        case .posedPortrait: return "Review uncertain eyes or camera attention before accepting a posed portrait."
        case .groupPortrait: return "Check every significant face and review uncertain camera attention."
        case .candid: return "Looking away is neutral; focus and clear blinks still receive technical checks."
        case .creative: return "Soft focus may be intentional and requires review instead of automatic rejection."
        }
    }
    public var requiresCameraAttention: Bool { self == .posedPortrait || self == .groupPortrait }
}

public enum EyeState: String, Codable, Sendable {
    case open, closed, oneEyeClosed, unknown
}

public enum CameraAttention: String, Codable, Sendable {
    case towardCamera, awayFromCamera, unknown
}

/// Descriptions of local geometric evidence, not biometric identity or calibrated gaze.
public struct FaceAssessment: Sendable, Equatable {
    public var eyeState: EyeState
    public var bothEyesMeasuredOpen: Bool
    public var cameraAttention: CameraAttention
    public var headTurned: Bool
    public var eyeDescription: String
    public var attentionDescription: String
    public var headPoseDescription: String
    public var eyeConfidenceDescription: String
    public var attentionConfidenceDescription: String
    public var reviewMessages: [String]
    public var summary: String { [eyeDescription, headPoseDescription, attentionDescription].joined(separator: "; ") }
}

/// Conservative pure rules shared by scoring and per-face UI explanations.
public enum PeopleAssessment {
    public static let minimumEyeConfidence: Float = 0.65

    private static func validRatio(_ value: Float?) -> Float? {
        guard let value, value.isFinite, (0...1).contains(value) else { return nil }
        return value
    }

    private static func supported(_ value: Float?, confidence: Float?) -> Float? {
        guard let confidence = validRatio(confidence), confidence >= minimumEyeConfidence else { return nil }
        return validRatio(value)
    }

    private static func validAngle(_ value: Float?) -> Float? {
        guard let value, value.isFinite, abs(value) <= .pi else { return nil }
        return value
    }

    private static func validPupil(_ point: CGPoint?) -> CGPoint? {
        guard let point, point.x.isFinite, point.y.isFinite,
              (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
        return point
    }

    public static func assess(_ face: FaceInfo, intent: ShootingIntent = .general,
                              eyesClosedThreshold: Float = 0.16) -> FaceAssessment {
        let threshold = validRatio(eyesClosedThreshold) ?? 0.16
        // A partly narrowed eyelid can be a squint, especially when seen at an angle.
        // Only call closure well below the open threshold. Both eyes must meet it.
        let closedLimit = min(max(0, threshold - 0.025), threshold * 0.6)
        let yaw = validAngle(face.yaw), pitch = validAngle(face.pitch)
        let headTurned = (yaw.map { abs($0) > 0.3 } ?? false) || (pitch.map { abs($0) > 0.3 } ?? false)
        let frontal = yaw.map { abs($0) <= 0.3 } == true && pitch.map { abs($0) <= 0.3 } == true
        let poseUnreliable = (face.yaw != nil && yaw == nil) || (face.pitch != nil && pitch == nil)
        let left = supported(face.leftEyeOpenness, confidence: face.leftEyeConfidence)
        let right = supported(face.rightEyeOpenness, confidence: face.rightEyeConfidence)
        let bothOpen = left.map { $0 >= threshold } == true && right.map { $0 >= threshold } == true
        let hasIndividualEvidence = face.leftEyeOpenness != nil || face.rightEyeOpenness != nil
            || face.leftEyeConfidence != nil || face.rightEyeConfidence != nil

        var eyes: EyeState = .unknown
        if face.isSignificant && !poseUnreliable {
            if let left, let right, frontal {
                if left < closedLimit && right < closedLimit { eyes = .closed }
                else if (left < closedLimit && right >= threshold) || (right < closedLimit && left >= threshold) { eyes = .oneEyeClosed }
                else if left >= threshold && right >= threshold { eyes = .open }
            } else if bothOpen
                        || (headTurned && (left.map { $0 >= threshold } == true || right.map { $0 >= threshold } == true)) {
                // A supported open visible eye in a profile is not a blink. We make
                // no claim about the occluded eye and still leave gaze unknown.
                eyes = .open
            } else if !hasIndividualEvidence && !headTurned, let aggregate = validRatio(face.eyeOpenness) {
                // Old cached/test data has only the more-open eye. Preserve that contract,
                // without deriving a wink or camera attention from absent evidence.
                eyes = aggregate < threshold ? .closed : .open
            }
        }

        var attention: CameraAttention = .unknown
        if eyes == .open, frontal, let leftPupil = validPupil(face.leftPupilPosition),
           let rightPupil = validPupil(face.rightPupilPosition), left != nil, right != nil {
            let lx = leftPupil.x - 0.5, rx = rightPupil.x - 0.5
            let ly = leftPupil.y - 0.5, ry = rightPupil.y - 0.5
            let consistent = abs(lx - rx) <= 0.12 && abs(ly - ry) <= 0.20
            if consistent && abs(lx) <= 0.13 && abs(rx) <= 0.13 && abs(ly) <= 0.25 && abs(ry) <= 0.25 {
                attention = .towardCamera
            } else if consistent && lx * rx > 0 && abs(lx) >= 0.25 && abs(rx) >= 0.25
                        && abs(ly) <= 0.30 && abs(ry) <= 0.30 {
                attention = .awayFromCamera
            }
        }

        let eyeDescription: String
        switch eyes {
        case .open: eyeDescription = headTurned && !bothOpen ? "Visible eye appears open; hidden eye state unknown" : "Eyes appear open"
        case .closed: eyeDescription = "Both eyes appear closed"
        case .oneEyeClosed: eyeDescription = "One eye may be closed / wink"
        case .unknown: eyeDescription = "Eye state unknown"
        }
        let attentionDescription: String
        switch attention {
        case .towardCamera: attentionDescription = "Camera attention likely (pupil estimate)"
        case .awayFromCamera: attentionDescription = "May be looking away (pupil estimate)"
        case .unknown: attentionDescription = "Camera attention unknown"
        }
        let poseDescription = yaw == nil || pitch == nil ? "Head pose unavailable"
            : headTurned ? "Head turned or tilted; this does not establish gaze" : "Head approximately frontal"
        var messages: [String] = []
        if face.isSignificant {
            if eyes == .oneEyeClosed { messages.append("One eye may be closed or winking; inspect before accepting.") }
            if eyes == .unknown { messages.append("Eye state could not be assessed reliably (pose, occlusion or landmark support); inspect this face.") }
            if intent.requiresCameraAttention && eyes != .closed {
                switch attention {
                case .unknown: messages.append("Camera attention is unknown; head pose alone is not gaze. Review this posed face.")
                case .awayFromCamera: messages.append("Pupils suggest possible looking away; review this posed face rather than automatically rejecting it.")
                case .towardCamera: break
                }
            }
        }
        return FaceAssessment(eyeState: eyes, bothEyesMeasuredOpen: eyes == .open && bothOpen, cameraAttention: attention, headTurned: headTurned,
            eyeDescription: eyeDescription, attentionDescription: attentionDescription,
            headPoseDescription: poseDescription,
            eyeConfidenceDescription: eyes == .unknown ? "Insufficient reliable eye evidence" : hasIndividualEvidence ? "Supported landmark estimate; verify at 100%" : "Legacy aggregate eye estimate",
            attentionConfidenceDescription: attention == .unknown ? "Insufficient gaze evidence" : "Limited geometric estimate; not calibrated gaze tracking",
            reviewMessages: messages)
    }

    public static func assessments(for analysis: PhotoAnalysis, options: ScoringOptions = ScoringOptions()) -> [FaceAssessment] {
        analysis.significantFaces.map { assess($0, intent: options.shootingIntent, eyesClosedThreshold: options.eyesClosedThreshold) }
    }

    public static func reviewMessages(for analysis: PhotoAnalysis, options: ScoringOptions = ScoringOptions()) -> [String] {
        var messages: [String] = []
        for (index, face) in analysis.faces.enumerated() {
            if face.recoveredAtHigherResolution == true {
                messages.append("Face \(index + 1): Detected only at larger preview sizes. Inspect this face manually.")
            } else if face.crossesFrameEdge, face.visibleBoundingBox != nil, options.shootingIntent.requiresCameraAttention {
                messages.append("Face \(index + 1): Part of this face is outside the frame edge. Inspect its expression manually.")
            } else if face.isSignificant {
                messages += assess(face, intent: options.shootingIntent, eyesClosedThreshold: options.eyesClosedThreshold)
                    .reviewMessages.map { "Face \(index + 1): \($0)" }
            } else if options.shootingIntent == .groupPortrait,
                      let box = face.visibleBoundingBox, box.width >= 0.025, box.height >= 0.025 {
                messages.append("Face \(index + 1): Too small to assess eyes or camera attention reliably; review if part of the posed group.")
            }
        }
        if analysis.significantFaces.isEmpty && options.shootingIntent.requiresCameraAttention {
            messages.append("No significant face could be assessed for this posed photo; inspect people before accepting.")
        }
        return messages
    }
}
