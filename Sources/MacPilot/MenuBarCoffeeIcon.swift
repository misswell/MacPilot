import AppKit

extension MenuBarCoffeeTelemetry {
    static let unknown = Self(batteryPercent: nil, wifiDots: 0)

    /// One read at a time, independent of model ticks. Both menu implementations
    /// cancel this loop with the lifetime of their visible status item.
    @MainActor
    static func observe(_ receive: @MainActor (Self) -> Void) async {
        var previous: Self?
        while !Task.isCancelled {
            let sample = await Task.detached(priority: .utility) { Self.read() }.value
            guard !Task.isCancelled else { return }
            if sample != previous {
                previous = sample
                receive(sample)
            }
            do { try await Task.sleep(for: .seconds(10), tolerance: .seconds(1)) }
            catch { return }
        }
    }
}

enum MenuBarCoffeeIcon: Equatable, Sendable {
    case warning
    case cup(awake: Bool, telemetry: MenuBarCoffeeTelemetry)

    init(awake: Bool, needsAttention: Bool, telemetry: MenuBarCoffeeTelemetry) {
        self = needsAttention ? .warning : .cup(awake: awake, telemetry: telemetry)
    }

    @MainActor
    func image() -> NSImage {
        if self == .warning,
           let symbol = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "MacPilot") {
            symbol.isTemplate = true
            symbol.size = NSSize(width: 18, height: 18)
            return symbol
        }
        let size = NSSize(width: 19, height: 19)
        let image = NSImage(size: size, flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: rect.width / 24, y: rect.height / 24)
            draw(in: context)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "MacPilot"
        return image
    }

    /// Top-left origin in the 24-unit coordinate space of the approved SVG.
    func draw(in c: CGContext) {
        guard case let .cup(awake, telemetry) = self else { return }
        c.setStrokeColor(gray: 0, alpha: 1)
        c.setFillColor(gray: 0, alpha: 1)
        c.setLineCap(.round)
        c.setLineWidth(1.85)
        func ring(_ fraction: CGFloat, alpha: CGFloat) {
            c.setAlpha(alpha)
            c.addArc(center: CGPoint(x: 12, y: 11.65), radius: 10,
                     startAngle: 138 * .pi / 180, endAngle: (138 + fraction * 264) * .pi / 180,
                     clockwise: false)
            c.strokePath()
        }
        // A uniform mid-tone track distinguishes a desktop Mac from 0% or 100%.
        ring(1, alpha: telemetry.batteryPercent == nil ? 0.55 : 0.23)
        if let percent = telemetry.batteryPercent, percent > 0 {
            ring(CGFloat(min(percent, 100)) / 100, alpha: 1)
        }

        c.setAlpha(1)
        // Narrow the silhouette around the bowl's center, keeping the steam aligned.
        c.saveGState()
        c.translateBy(x: 11, y: 0)
        c.scaleBy(x: 0.95, y: 1)
        c.translateBy(x: -11, y: 0)
        c.move(to: CGPoint(x: 6.15, y: 10.55))
        c.addQuadCurve(to: CGPoint(x: 6.7, y: 10), control: CGPoint(x: 6.15, y: 10))
        c.addLine(to: CGPoint(x: 16.15, y: 10))
        c.addCurve(to: CGPoint(x: 15.05, y: 15.95), control1: CGPoint(x: 20.6, y: 10),
                   control2: CGPoint(x: 19.7, y: 16.1))
        c.addQuadCurve(to: CGPoint(x: 11.45, y: 17.65), control: CGPoint(x: 13.88, y: 17.65))
        c.addLine(to: CGPoint(x: 10.5, y: 17.65))
        c.addCurve(to: CGPoint(x: 6.15, y: 12.95), control1: CGPoint(x: 7.8, y: 17.65),
                   control2: CGPoint(x: 6.15, y: 15.62))
        c.closePath()
        c.move(to: CGPoint(x: 15.69, y: 11.48))
        c.addLine(to: CGPoint(x: 15.69, y: 13))
        c.addQuadCurve(to: CGPoint(x: 15.48, y: 14.46), control: CGPoint(x: 15.69, y: 13.74))
        c.addCurve(to: CGPoint(x: 16.35, y: 11.48), control1: CGPoint(x: 17.68, y: 14.28),
                   control2: CGPoint(x: 18.34, y: 11.48))
        c.closePath()
        c.fillPath(using: .evenOdd)
        c.restoreGState()

        if awake {
            // Keep the steam at 1.21 pt even on a 1x display.
            c.setLineWidth(1.21 * 24 / 19)
            for x: CGFloat in [9.25, 12.65] {
                c.move(to: CGPoint(x: x, y: 7.84))
                c.addCurve(to: CGPoint(x: x + 0.39, y: 5.25), control1: CGPoint(x: x - 0.32, y: 6.86),
                           control2: CGPoint(x: x + 0.71, y: 6.23))
            }
            c.strokePath()
        }
        for index in 0..<4 {
            c.setAlpha(index < telemetry.wifiDots ? 1 : 0.24)
            c.fillEllipse(in: CGRect(x: 5.82 + CGFloat(index) * 3.4, y: 19.69, width: 2.16, height: 2.16))
        }
    }
}
