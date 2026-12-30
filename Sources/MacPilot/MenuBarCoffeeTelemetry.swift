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

    static func chargeState(
        fromPowerSource description: [String: Any],
        chargeLimit: () -> Int? = { nil }
    ) -> ChargeState {
        guard description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue else {
            return .idle
        }
        let charging = boolValue(description[kIOPSIsChargingKey])
        if charging == true {
            return .charging
        }
        guard charging == false, let charged = boolValue(description[kIOPSIsChargedKey]) else { return .idle }
        if charged { return .charged }
        // At a user-set limit IOPS reports both flags false, just like a pause.
        guard let percent = batteryPercent(fromPowerSource: description), percent == chargeLimit() else { return .idle }
        return .charged
    }

    // Best-effort, read-only fallback. Inspect the plist as data without
    // instantiating powerd's archived classes. Unknown layouts stay neutral.
    private static func currentChargeLimit() -> Int? {
        let url = URL(fileURLWithPath: "/Library/Preferences/com.apple.powerd.charging.plist")
        guard let data = try? Data(contentsOf: url),
              let settings = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let archive = settings["policies"] as? Data else { return nil }
        return chargeLimit(from: archive)
    }

    static func chargeLimit(from archive: Data) -> Int? {
        guard let plist = try? PropertyListSerialization.propertyList(from: archive, format: nil) as? [String: Any],
              let objects = plist["$objects"] as? [Any],
              objects.contains(where: { $0 as? String == "manualChargeLimit" }) else { return nil }
        let policies = objects.compactMap { $0 as? [String: Any] }.filter { $0["soclimit"] != nil }
        guard policies.count == 1, let policy = policies.first,
              policy["terminated"] as? Bool == false, policy["isEndOfCharge"] as? Bool == true,
              let limit = policy["soclimit"] as? Int, (1..<100).contains(limit) else { return nil }
        return limit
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
                chargeState(fromPowerSource: description, chargeLimit: currentChargeLimit)
            )
        }
        return (nil, .idle)
    }
}
