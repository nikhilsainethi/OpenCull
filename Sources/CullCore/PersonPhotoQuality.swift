import Foundation

/// Evidence about the selected face drives its folder. Image-level culling flags
/// can include somebody else's blink or weak focus and are intentionally ignored.
enum PersonPhotoQuality {
    static func assess(_ face: FaceInfo, in photo: PhotoAnalysis, options: ScoringOptions) -> (PersonBucket, String) {
        guard face.isSignificant else { return (.review, "This face is too small for a reliable judgment.") }
        guard [photo.meanLuminance, photo.highlightClipping, photo.shadowClipping].allSatisfy({ (0...1).contains($0) })
        else { return (.review, "Exposure measurements are incomplete.") }
        let assessment = PeopleAssessment.assess(face, intent: options.shootingIntent, eyesClosedThreshold: options.eyesClosedThreshold)
        let bilateral = face.leftEyeConfidence.map { $0 >= PeopleAssessment.minimumEyeConfidence && $0 <= 1 } == true
            && face.rightEyeConfidence.map { $0 >= PeopleAssessment.minimumEyeConfidence && $0 <= 1 } == true
            && face.leftEyeOpenness != nil && face.rightEyeOpenness != nil
        if bilateral && assessment.eyeState == .closed {
            return (.bad, "Both eyes appear closed on this person.")
        }
        guard let focus = face.sharpness, focus.isFinite, focus >= 0 else {
            return (.review, "Focus could not be measured on this face.")
        }
        let threshold = options.blurAbsoluteThreshold
        guard threshold.isFinite, threshold >= 0 else { return (.review, "The face focus threshold needs review.") }
        if focus < threshold * 0.5 && options.shootingIntent != .creative && (photo.noiseLevel ?? 0) <= 10 {
            return (.bad, "Measured focus on this person's face is very soft.")
        }
        guard focus >= threshold * 1.25 else { return (.review, "Inspect the focus on this person's face.") }
        guard bilateral && assessment.eyeState == .open && !assessment.headTurned else {
            return (.review, "Inspect this person's eyes and expression. " + assessment.eyeDescription + ".")
        }
        guard assessment.cameraAttention == .towardCamera else {
            return (.review, assessment.attentionDescription + ". Check whether this expression works for you.")
        }
        if photo.highlightClipping > options.overexposedClipping || photo.meanLuminance > options.overexposedMean
            || (photo.meanLuminance < options.underexposedMean && photo.shadowClipping > options.underexposedClipping) {
            return (.review, "The photograph has an exposure warning. Inspect this person's face.")
        }
        if let noise = photo.noiseLevel, !noise.isFinite || noise > 10 {
            return (.review, "Noise or fine texture makes the face focus measurement uncertain.")
        }
        return (.good, "This person's face is in focus, the eyes appear open, and the pupil measurements suggest camera attention.")
    }
}
