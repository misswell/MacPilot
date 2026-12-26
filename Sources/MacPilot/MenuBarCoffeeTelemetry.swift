import CoreWLAN
import Foundation
import IOKit.ps

struct MenuBarCoffeeTelemetry: Equatable, Sendable {
    enum ChargeState: Equatable, Sendable {
        case idle
        case charging
        case charged
    }

    let batteryPercent: Int?
    let wifiDots: Int
    let chargeState: ChargeState

    init(
        batteryPercent: Int?,
        wifiDots: Int,
        chargeState: ChargeState = .idle
    ) {
        self.batteryPercent = batteryPercent
        self.wifiDots = wifiDots
        self.chargeState = chargeState
    }

    static func read() -> Self {
        let battery = readBuiltInBattery()
        return Self(
            batteryPercent: battery.batteryPercent,
            wifiDots: wifiDots(forRSSI: currentWiFiRSSI()),
            chargeState: battery.chargeState
        )
    }

    static func wifiDots(forRSSI rssi: Int?) -> Int {
        guard let rssi, rssi < 0 else { return 0 }
        if rssi >= -60 { return 4 }
        if rssi >= -70 { return 3 }
        if rssi >= -80 { return 2 }
        return 1
    }

    static func batteryPercent(fromPowerSource description: [String: Any]) -> Int? {
        guard description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              let current = (description[kIOPSCurrentCapacityKey] as? NSNumber)?.intValue,
              let maximum = (description[kIOPSMaxCapacityKey] as? NSNumber)?.intValue,
              maximum > 0 else {
            return nil
        }
        let percent = Int((Double(current) / Double(maximum) * 100).rounded())
        return min(max(percent, 0), 100)
    }

    static func chargeState(fromPowerSource description: [String: Any]) -> ChargeState {
        guard description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue else {
            return .idle
        }
        let charging = boolValue(description[kIOPSIsChargingKey])
        if charging == true {
            return .charging
        }
        if charging == false, boolValue(description[kIOPSIsChargedKey]) == true {
            return .charged
        }
        return .idle
    }

    private static func currentWiFiRSSI() -> Int? {
        // CoreWLAN returns zero when unassociated. Do not query SSID/BSSID
        // or infer association from the default route (which may be Ethernet).
        guard let interface = CWWiFiClient.shared().interface() else { return nil }
        let rssi = interface.rssiValue()
        return rssi < 0 ? rssi : nil
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        if let value = value as? Bool {
            return value
        }
        return (value as? NSNumber)?.boolValue
    }

    private static func readBuiltInBattery() -> (batteryPercent: Int?, chargeState: ChargeState) {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as NSArray

        for source in sources {
            let source = source as CFTypeRef
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?
                .takeUnretainedValue() as? [String: Any] else {
                continue
            }
            guard description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else {
                continue
            }
            return (
                batteryPercent(fromPowerSource: description),
                chargeState(fromPowerSource: description)
            )
        }
        return (nil, .idle)
    }
}
