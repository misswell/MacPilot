import CoreWLAN
import Foundation
import IOKit.ps

struct MenuBarCoffeeTelemetry: Equatable, Sendable {
    let batteryPercent: Int?
    let wifiDots: Int

    static func read() -> Self {
        Self(
            batteryPercent: readBuiltInBatteryPercent(),
            wifiDots: wifiDots(forRSSI: currentWiFiRSSI())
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

    private static func currentWiFiRSSI() -> Int? {
        // CoreWLAN returns zero when unassociated. Do not query SSID/BSSID
        // or infer association from the default route (which may be Ethernet).
        guard let interface = CWWiFiClient.shared().interface() else { return nil }
        let rssi = interface.rssiValue()
        return rssi < 0 ? rssi : nil
    }

    private static func readBuiltInBatteryPercent() -> Int? {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as NSArray

        for source in sources {
            let source = source as CFTypeRef
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?
                .takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let percent = batteryPercent(fromPowerSource: description) {
                return percent
            }
        }
        return nil
    }
}
