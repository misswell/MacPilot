import AppKit
import Testing
@testable import MacPilot

struct MenuBarCoffeeIconTests {
    @Test @MainActor func warningTakesPriorityAndTheCupIsATemplate() {
        let data = MenuBarCoffeeTelemetry(batteryPercent: 72, wifiDots: 3)
        let warning = MenuBarCoffeeIcon(awake: true, needsAttention: true, telemetry: data)
        #expect(warning == .warning)
        #expect(warning.image().isTemplate)
        let cup = MenuBarCoffeeIcon(awake: true, needsAttention: false, telemetry: data)
        #expect(cup == .cup(awake: true, telemetry: data))
        let image = cup.image()
        #expect(image.isTemplate)
        #expect(image.size == NSSize(width: 19, height: 19))
        #expect(image.tiffRepresentation != nil)
    }

    @Test func signalFillsFromLeftToRightIndependentlyOfSteam() throws {
        for dots in 0...4 {
            for awake in [false, true] {
                let alpha = try render(72, dots, awake)
                for index in 0..<4 {
                    #expect((alpha(6.9 + Double(index) * 3.4, 20.77) > 200) == (index < dots))
                }
                #expect((alpha(9.45, 6.5) > 200) == awake)
                #expect(alpha(11, 13) == 255)
                #expect(alpha(16.2, 12.5) == 0)
            }
        }
    }

    @Test func compactCupKeepsTheDotsRaisedAndTheHandleOpen() throws {
        let alpha = try render(100, 4, true)
        #expect(alpha(6.9, 19.9) > 200)
        #expect(alpha(6.9, 22.0) == 0)
        #expect(alpha(6.2, 11.5) == 0)
        #expect(alpha(6.6, 11.5) == 255)
        #expect(alpha(16.2, 12.5) == 0)
    }

    @Test func arcFillsClockwiseAndMissingBatteryHasANeutralTrack() throws {
        let half = try render(50, 0, false)
        #expect(half(2, 11.65) > 200)
        #expect(half(22, 11.65) < 100)
        let empty = try render(0, 0, false)
        let unknown = try render(nil, 0, false)
        let full = try render(100, 0, false)
        #expect(empty(12, 1.65) < unknown(12, 1.65))
        #expect(unknown(12, 1.65) < full(12, 1.65))
        #expect(full(22, 11.65) == 255)
    }

    @Test func chargeMarksDoNotReplaceSteamOrSignalAndRemainVisibleAtLowBattery() throws {
        let idle = try render(1, 2, true)
        let charging = try render(1, 2, true, .charging)
        let charged = try render(100, 2, true, .charged)
        #expect(idle(18.8, 3.5) < 100)
        #expect(charging(18.8, 3.5) > 200)
        #expect(charged(18.8, 3.5) == 0)
        #expect(charged(18.1, 5.9) > 200)
        #expect(charged(22, 11.65) > 200)
        #expect(charging(22, 11.65) < 100)
        for alpha in [idle, charging, charged] {
            #expect(alpha(9.45, 6.5) > 200)
            #expect(alpha(10.3, 20.77) > 200)
            #expect(alpha(13.7, 20.77) < 100)
        }
    }

    private func render(_ percent: Int?, _ dots: Int, _ awake: Bool,
                        _ state: MenuBarCoffeeTelemetry.ChargeState = .idle) throws -> (Double, Double) -> UInt8 {
        let context = try #require(CGContext(data: nil, width: 240, height: 240, bitsPerComponent: 8,
                                            bytesPerRow: 240, space: CGColorSpaceCreateDeviceGray(),
                                            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 240, height: 240))
        context.translateBy(x: 0, y: 240)
        context.scaleBy(x: 10, y: -10)
        let sample = MenuBarCoffeeTelemetry(batteryPercent: percent, wifiDots: dots, chargeState: state)
        MenuBarCoffeeIcon.cup(awake: awake, telemetry: sample).draw(in: context)
        let pixels = Array(UnsafeBufferPointer(start: try #require(context.data).assumingMemoryBound(to: UInt8.self),
                                               count: 240 * 240))
        return { x, y in 255 - pixels[Int(y * 10) * 240 + Int(x * 10)] }
    }
}
