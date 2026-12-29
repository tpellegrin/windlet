import Darwin
import Foundation
import IOKit
import IOKit.ps
import SystemConfiguration
import WindletCore

/// The real clock: monotonic, and it keeps counting while the Mac sleeps.
///
/// It counts from the start of the Mac, so all processes agree on it. That is how the service can tell
/// whether a command was given before or after something else.
public struct SystemMonotonicClock: MonotonicClock {
    public init() {}

    public func now() -> MonotonicInstant {
        MonotonicInstant(.nanoseconds(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)))
    }
}

/// Stands still while the Mac sleeps. Counts from its own creation, so only for use within one process.
public struct SystemAwakeClock: MonotonicClock {
    private let origin = SuspendingClock.now

    public init() {}

    public func now() -> MonotonicInstant {
        MonotonicInstant(origin.duration(to: .now))
    }
}

/// Reads facts about this Mac through public APIs. Changes nothing and needs no privileges.
public struct SystemHost: HostMonitoring {
    public init() {}

    public static func identity() -> HostIdentity {
        HostIdentity(
            model: systemString("hw.model") ?? "unknown",
            systemVersion: systemString("kern.osproductversion") ?? "unknown",
            systemBuild: systemString("kern.osversion") ?? "unknown",
            firmware: firmwareVersion()
        )
    }

    /// Identifies the current boot, so ownership records from an earlier one are recognizable.
    public static func bootSession() -> String? {
        systemString("kern.bootsessionuuid")
    }

    public func conditions() -> HostConditions {
        var user: uid_t = 0
        let name = SCDynamicStoreCopyConsoleUser(nil, &user, nil)
        let isAtLoginWindow = name == nil || (name as String?) == "loginwindow"
        return HostConditions(
            power: Self.powerSource(),
            pressure: Self.thermalPressure(ProcessInfo.processInfo.thermalState),
            activeUser: isAtLoginWindow ? nil : user
        )
    }

    public func isLegacyControllerRunning() -> Bool {
        Self.executablePaths().contains { $0.hasSuffix("/macfan") }
    }

    /// Running programs whose name suggests they can control fans.
    ///
    /// Only a hint for people. A name cannot prove anything, and this list cannot be complete, so
    /// takeover decisions rely on what the fans report instead.
    public static func possibleFanTools() -> [String] {
        let systemPrefixes = ["/System/", "/usr/", "/sbin/", "/bin/", "/Library/Apple/"]
        let names = executablePaths()
            .filter { path in !systemPrefixes.contains { path.hasPrefix($0) } }
            .compactMap { $0.split(separator: "/").last.map(String.init) }
            .filter { name in
                let lowercased = name.lowercased()
                return (lowercased.contains("fan") || lowercased.contains("smc")) && !lowercased.contains("windlet")
            }
        return Set(names).sorted()
    }

    static func thermalPressure(_ state: ProcessInfo.ThermalState) -> ThermalPressure {
        switch state {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        // A level Apple adds later is more likely worse than better.
        @unknown default: .critical
        }
    }

    private static func powerSource() -> PowerSource {
        guard
            let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String?
        else { return .unknown }
        return switch type {
        case kIOPMACPowerKey: .adapter
        case kIOPMBatteryPowerKey, kIOPMUPSPowerKey: .battery
        default: .unknown
        }
    }

    private static func systemString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1, size < 1024 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func firmwareVersion() -> String? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/chosen")
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        let value = IORegistryEntryCreateCFProperty(entry, "system-firmware-version" as CFString, nil, 0)
        guard let data = value?.takeRetainedValue() as? Data else { return nil }
        return String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func executablePaths() -> [String] {
        var processes = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listallpids(&processes, Int32(processes.count * MemoryLayout<pid_t>.stride)))
        guard count > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return processes.prefix(count).compactMap { process in
            let length = Int(proc_pidpath(process, &buffer, UInt32(buffer.count)))
            return length > 0 ? String(decoding: buffer.prefix(length), as: UTF8.self) : nil
        }
    }
}
