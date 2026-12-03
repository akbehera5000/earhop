import Foundation
import IOBluetooth

/// Exact AirPods battery while the AirPods are connected to this Mac, from macOS's own Bluetooth object (private
/// IOBluetoothDevice properties batteryPercentLeft/Right/Case). Every call checks that macOS has the property.
/// Noise control was tried the same way (listeningMode, setListeningMode:) on 2026-11-30: macOS returns 0 for the
/// mode and a mode sent from EarHop did not change the AirPods, so there are no noise controls on the Mac.
enum AirPodsControl {
    struct State: Equatable {
        var left = -1, right = -1, caseLevel = -1
    }

    private static func get(_ d: IOBluetoothDevice, _ name: String) -> Int? {
        let sel = NSSelectorFromString(name)
        guard d.responds(to: sel) else { return nil }
        typealias F = @convention(c) (AnyObject, Selector) -> UInt32
        // The getters return one byte; the rest of the register is not defined.
        return Int(unsafeBitCast(d.method(for: sel), to: F.self)(d, sel) & 0xFF)
    }

    /// What macOS knows about the AirPods, or nil when they are not connected to this Mac.
    static func read(address: String) -> State? {
        guard !address.isEmpty, let d = IOBluetoothDevice(addressString: address), d.isConnected() else { return nil }
        // 0 to 100; macOS uses 0 for a part it has no level for (a closed case far away).
        func pct(_ n: String) -> Int { get(d, n).flatMap { (1 ... 100).contains($0) ? $0 : nil } ?? -1 }
        return State(left: pct("batteryPercentLeft"), right: pct("batteryPercentRight"), caseLevel: pct("batteryPercentCase"))
    }
}
