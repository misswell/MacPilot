import CoreGraphics
import Foundation
import Vision

/// A locally detected region that can be covered by an opaque redaction.
/// Coordinates are normalized to the top-left origin used by `SmartAnnotation`.
struct SmartPrivacyCandidate: Equatable, Sendable {
    enum Kind: String, Sendable {
        case text
        case face
        case barcode
    }

    let kind: Kind
    let normalizedRect: CGRect
    let label: String
}

/// Pure preview state for smart occlusion. Detection and application stay on
/// the local device; the editor only renders candidates until the user applies
/// them, and the model records the applied masks as one undoable edit.
struct SmartAnnotationPrivacyPreview: Equatable, Sendable {
    private(set) var candidates: [SmartPrivacyCandidate] = []
    private(set) var isDetecting = false
    private(set) var errorKey: String?

    mutating func beginDetection() {
        isDetecting = true
        errorKey = nil
    }

    mutating func finishDetection(_ candidates: [SmartPrivacyCandidate]) {
        self.candidates = candidates
        isDetecting = false
        errorKey = nil
    }

    mutating func fail(errorKey: String = "scAnnotationPrivacyFailed") {
        candidates = []
        isDetecting = false
        self.errorKey = errorKey
    }

    mutating func cancel() {
        candidates = []
        isDetecting = false
        errorKey = nil
    }

    @MainActor
    @discardableResult
    mutating func apply(to model: SmartAnnotationModel) -> Int {
        guard !candidates.isEmpty else { return 0 }
        let count = model.appendRedactions(candidates.map(\.normalizedRect))
        candidates = []
        isDetecting = false
        errorKey = nil
        return count
    }
}

/// Local Vision-backed candidate detector for smart occlusion. Text uses the
/// same accurate recognition configuration as `SmartOCRService`; faces and
/// barcodes are added as always-sensitive entities. Nothing is uploaded.
enum SmartPrivacyDetector {
    static func detect(in image: CGImage) async throws -> [SmartPrivacyCandidate] {
        try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                var candidates: [SmartPrivacyCandidate] = []
                let handler = VNImageRequestHandler(cgImage: image, options: [:])

                let textRequest = VNRecognizeTextRequest()
                textRequest.recognitionLevel = .accurate
                textRequest.usesLanguageCorrection = true
                textRequest.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
                try handler.perform([textRequest])
                for observation in textRequest.results ?? [] {
                    guard let text = observation.topCandidates(1).first?.string,
                          isSensitiveEntity(text) else { continue }
                    candidates.append(SmartPrivacyCandidate(
                        kind: .text,
                        normalizedRect: normalizedTopLeftRect(fromVisionBoundingBox: observation.boundingBox),
                        label: text
                    ))
                }

                let faceRequest = VNDetectFaceRectanglesRequest()
                if (try? handler.perform([faceRequest])) != nil {
                    for observation in faceRequest.results ?? [] {
                        candidates.append(SmartPrivacyCandidate(
                            kind: .face,
                            normalizedRect: normalizedTopLeftRect(fromVisionBoundingBox: observation.boundingBox),
                            label: "Face"
                        ))
                    }
                }

                let barcodeRequest = VNDetectBarcodesRequest()
                if (try? handler.perform([barcodeRequest])) != nil {
                    for observation in barcodeRequest.results ?? [] {
                        candidates.append(SmartPrivacyCandidate(
                            kind: .barcode,
                            normalizedRect: normalizedTopLeftRect(fromVisionBoundingBox: observation.boundingBox),
                            label: observation.payloadStringValue ?? "Barcode"
                        ))
                    }
                }

                return deduplicated(candidates)
            }
        }.value
    }

    static func normalizedTopLeftRect(fromVisionBoundingBox box: CGRect) -> CGRect {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        return CGRect(
            x: box.minX,
            y: 1 - box.maxY,
            width: box.width,
            height: box.height
        ).standardized.intersection(unit)
    }

    static func isSensitiveEntity(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let patterns = [
            #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#,
            #"(?<!\d)(?:\+?\d[\d\s\-()]{7,}\d)(?!\d)"#,
            #"(?<!\d)(?:\d[ -]?){13,19}(?!\d)"#,
            #"(?<!\d)\d{15,18}[0-9Xx](?!\d)"#,
        ]
        if patterns.contains(where: { trimmed.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }) {
            return true
        }
        let lowered = trimmed.lowercased()
        return ["passwd", "secret", "token", "api key", "api_key", "密码", "口令", "密钥"]
            .contains { lowered.contains($0) }
    }

    private static func deduplicated(_ candidates: [SmartPrivacyCandidate]) -> [SmartPrivacyCandidate] {
        var result: [SmartPrivacyCandidate] = []
        for candidate in candidates {
            let overlapsExisting = result.contains { existing in
                existing.kind == candidate.kind && intersectionOverUnion(existing.normalizedRect, candidate.normalizedRect) > 0.8
            }
            if !overlapsExisting {
                result.append(candidate)
            }
        }
        return result
    }

    private static func intersectionOverUnion(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return 0 }
        let intersectionArea = intersection.width * intersection.height
        let unionArea = lhs.width * lhs.height + rhs.width * rhs.height - intersectionArea
        guard unionArea > 0 else { return 0 }
        return intersectionArea / unionArea
    }
}
