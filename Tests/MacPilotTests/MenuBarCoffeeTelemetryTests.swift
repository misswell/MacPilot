import Foundation
import IOKit.ps
import Testing
@testable import MacPilot

struct MenuBarCoffeeTelemetryTests {
    @Test func disconnectedAndUnknownRSSIMapsToZeroDots() {
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: nil) == 0)
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: 0) == 0)
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: 1) == 0)
    }

    @Test func rssiThresholdsAreInclusiveAndWeakSignalUsesOneDot() {
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: -120) == 1)
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: -81) == 1)
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: -80) == 2)
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: -79) == 2)
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: -71) == 2)
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: -70) == 3)
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: -69) == 3)
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: -61) == 3)
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: -60) == 4)
        #expect(MenuBarCoffeeTelemetry.wifiDots(forRSSI: -59) == 4)
    }

    @Test func internalBatteryPercentIsScaledRoundedAndClamped() {
        #expect(battery(current: 80, maximum: 100) == 80)
        #expect(battery(current: 1, maximum: 3) == 33)
        #expect(battery(current: 2, maximum: 3) == 67)
        #expect(battery(current: -10, maximum: 100) == 0)
        #expect(battery(current: 120, maximum: 100) == 100)
    }

    @Test func invalidOrNonInternalPowerSourcesDoNotProduceBatteryPercent() {
        #expect(battery(current: 50, maximum: 0) == nil)
        #expect(battery(current: 50, maximum: -1) == nil)

        let ups: [String: Any] = [
            kIOPSTypeKey: kIOPSUPSType,
            kIOPSCurrentCapacityKey: NSNumber(value: 50),
            kIOPSMaxCapacityKey: NSNumber(value: 100)
        ]
        let missingType: [String: Any] = [
            kIOPSCurrentCapacityKey: NSNumber(value: 50),
            kIOPSMaxCapacityKey: NSNumber(value: 100)
        ]

        #expect(MenuBarCoffeeTelemetry.batteryPercent(fromPowerSource: ups) == nil)
        #expect(MenuBarCoffeeTelemetry.batteryPercent(fromPowerSource: missingType) == nil)
    }

    @Test func telemetryValueCarriesMeasuredFieldsAndSupportsEquality() {
        let telemetry = MenuBarCoffeeTelemetry(batteryPercent: 72, wifiDots: 3)

        #expect(telemetry.batteryPercent == 72)
        #expect(telemetry.wifiDots == 3)
        #expect(telemetry == MenuBarCoffeeTelemetry(batteryPercent: 72, wifiDots: 3))
        #expect(telemetry != MenuBarCoffeeTelemetry(batteryPercent: nil, wifiDots: 0))
    }

    private func battery(current: Int, maximum: Int) -> Int? {
        let description: [String: Any] = [
            kIOPSTypeKey: kIOPSInternalBatteryType,
            kIOPSCurrentCapacityKey: NSNumber(value: current),
            kIOPSMaxCapacityKey: NSNumber(value: maximum)
        ]
        return MenuBarCoffeeTelemetry.batteryPercent(fromPowerSource: description)
    }
}
