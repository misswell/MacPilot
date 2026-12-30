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
        #expect(telemetry.chargeState == .idle)
        #expect(telemetry == MenuBarCoffeeTelemetry(batteryPercent: 72, wifiDots: 3))
        #expect(telemetry != MenuBarCoffeeTelemetry(batteryPercent: nil, wifiDots: 0))
    }

    @Test func chargeStateRequiresAnInternalBatteryOnACPower() {
        let charging = powerSource(
            type: kIOPSInternalBatteryType,
            state: kIOPSACPowerValue,
            charging: true
        )
        let unplugged = powerSource(
            type: kIOPSInternalBatteryType,
            state: kIOPSBatteryPowerValue,
            charging: true,
            charged: true
        )
        let ups = powerSource(
            type: kIOPSUPSType,
            state: kIOPSACPowerValue,
            charging: true
        )

        #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: charging) == .charging)
        #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: unplugged) == .idle)
        #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: ups) == .idle)
    }

    @Test func chargeStateUsesPowerFlagsWithoutGuessingFromPercent() {
        let chargingAtFull = powerSource(
            current: 100,
            maximum: 100,
            state: kIOPSACPowerValue,
            charging: true,
            charged: false
        )
        let chargedAtPartial = powerSource(
            current: 50,
            maximum: 100,
            state: kIOPSACPowerValue,
            charging: false,
            charged: true
        )
        let pausedAtFull = powerSource(
            current: 100,
            maximum: 100,
            state: kIOPSACPowerValue,
            charging: false,
            charged: false
        )
        let bothFlags = powerSource(
            current: 80,
            maximum: 100,
            state: kIOPSACPowerValue,
            charging: true,
            charged: true
        )

        #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: chargingAtFull) == .charging)
        #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: chargedAtPartial) == .charged)
        #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: pausedAtFull) == .idle)
        #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: bothFlags) == .charging)
    }

    @Test func missingOrUnknownPowerSignalsStayIdle() {
        #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: [:]) == .idle)

        let missingState = powerSource(
            state: nil,
            charging: true,
            charged: true
        )
        let missingFlags = powerSource(
            state: kIOPSACPowerValue,
            charging: nil,
            charged: nil
        )
        let missingChargingFlag = powerSource(
            state: kIOPSACPowerValue,
            charging: nil,
            charged: true
        )
        let nonBooleanFlags: [String: Any] = [
            kIOPSTypeKey: kIOPSInternalBatteryType,
            kIOPSPowerSourceStateKey: kIOPSACPowerValue,
            kIOPSIsChargingKey: "unknown",
            kIOPSIsChargedKey: "unknown"
        ]

        #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: missingState) == .idle)
        #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: missingFlags) == .idle)
        #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: missingChargingFlag) == .idle)
        #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: nonBooleanFlags) == .idle)
    }

    @Test func activeChargeLimitMarksOnlyStoppedACBatteryAtItsLimit() {
        let cases: [(description: [String: Any], limit: Int?, expected: MenuBarCoffeeTelemetry.ChargeState)] = [
            (powerSource(current: 80, state: kIOPSACPowerValue, charging: false), 80, .charged),
            (powerSource(current: 79, state: kIOPSACPowerValue, charging: false), 80, .idle),
            (powerSource(current: 90, state: kIOPSACPowerValue, charging: false), 90, .charged),
            (powerSource(current: 80, state: kIOPSACPowerValue, charging: true), 80, .charging),
            (powerSource(current: 80, state: kIOPSBatteryPowerValue, charging: false), 80, .idle),
            (powerSource(current: 80, state: kIOPSACPowerValue, charging: nil), 80, .idle),
            (powerSource(current: 80, state: kIOPSACPowerValue, charging: false), nil, .idle)
        ]
        for test in cases {
            #expect(MenuBarCoffeeTelemetry.chargeState(fromPowerSource: test.description, chargeLimit: { test.limit }) == test.expected)
        }
    }

    @Test func chargeLimitRequiresAnActiveCompletedValidManualPolicy() throws {
        func archive(_ policy: [String: Any], name: String = "manualChargeLimit") throws -> Data {
            try PropertyListSerialization.data(
                fromPropertyList: ["$objects": ["$null", policy, name]], format: .binary, options: 0
            )
        }
        let valid: [String: Any] = ["soclimit": 80, "terminated": false, "isEndOfCharge": true]
        #expect(MenuBarCoffeeTelemetry.chargeLimit(from: try archive(valid)) == 80)
        let invalidPolicies: [[String: Any]] = [
            ["soclimit": 80, "terminated": true, "isEndOfCharge": true],
            ["soclimit": 80, "terminated": false, "isEndOfCharge": false],
            ["soclimit": "invalid", "terminated": false, "isEndOfCharge": true],
            ["soclimit": 0, "terminated": false, "isEndOfCharge": true],
            ["soclimit": 101, "terminated": false, "isEndOfCharge": true]
        ]
        for policy in invalidPolicies {
            #expect(MenuBarCoffeeTelemetry.chargeLimit(from: try archive(policy)) == nil)
        }
        #expect(MenuBarCoffeeTelemetry.chargeLimit(from: try archive(valid, name: "otherPolicy")) == nil)
        #expect(MenuBarCoffeeTelemetry.chargeLimit(from: Data("corrupt".utf8)) == nil)
    }

    @Test func telemetryEqualityIncludesChargeState() {
        let charging = MenuBarCoffeeTelemetry(
            batteryPercent: 72,
            wifiDots: 3,
            chargeState: .charging
        )

        #expect(charging.chargeState == .charging)
        #expect(charging == MenuBarCoffeeTelemetry(
            batteryPercent: 72,
            wifiDots: 3,
            chargeState: .charging
        ))
        #expect(charging != MenuBarCoffeeTelemetry(
            batteryPercent: 72,
            wifiDots: 3,
            chargeState: .charged
        ))
    }

    private func battery(current: Int, maximum: Int) -> Int? {
        let description: [String: Any] = [
            kIOPSTypeKey: kIOPSInternalBatteryType,
            kIOPSCurrentCapacityKey: NSNumber(value: current),
            kIOPSMaxCapacityKey: NSNumber(value: maximum)
        ]
        return MenuBarCoffeeTelemetry.batteryPercent(fromPowerSource: description)
    }

    private func powerSource(
        type: String = kIOPSInternalBatteryType,
        current: Int = 50,
        maximum: Int = 100,
        state: String?,
        charging: Bool?,
        charged: Bool? = false
    ) -> [String: Any] {
        var description: [String: Any] = [
            kIOPSTypeKey: type,
            kIOPSCurrentCapacityKey: NSNumber(value: current),
            kIOPSMaxCapacityKey: NSNumber(value: maximum)
        ]
        if let state {
            description[kIOPSPowerSourceStateKey] = state
        }
        if let charging {
            description[kIOPSIsChargingKey] = NSNumber(value: charging)
        }
        if let charged {
            description[kIOPSIsChargedKey] = NSNumber(value: charged)
        }
        return description
    }
}
