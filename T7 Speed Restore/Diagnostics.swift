import AppKit
import Foundation
import IOKit

/// Builds the support report behind the "Copy Diagnostics" button.
///
/// Detection refusals happen before the fix script runs, so for those the
/// debug log does not even exist and the user has nothing to send. This
/// report collects what every bug thread has ended up asking for anyway:
/// macOS version, the dropped volume, its APFS container, the physical disk
/// with every partition on it, the full `diskutil list`, and the last debug
/// log if there is one.
///
/// "The fix ran but the drive is still slow" reports need more than that,
/// because the log of a fix that worked and one that changed nothing look
/// the same. So the report also carries this session's benchmark results
/// around the fix, and how the drive is attached: USB link speed, hubs in
/// between, firmware revision, and whether macOS can send it TRIM.
enum Diagnostics {
    static let reportPath = "/tmp/t7fixer-diagnostics.txt"

    nonisolated static func gather(for url: URL?, session: String? = nil) async -> String {
        let path = url?.path
        return await Task.detached(priority: .userInitiated) {
            build(forVolumePath: path, session: session)
        }.value
    }

    /// The last fix and the benchmark results still on screen, as text.
    /// Times are local, like the debug log's, so the two line up. Built on
    /// the main actor because that is where the coordinators live.
    static func sessionSummary(fix: FixCoordinator.State, benchmarks: [BenchmarkResult]) -> String {
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"

        var lines: [String] = []
        var fixCompletedAt: Date?
        switch fix {
        case .idle:
            lines.append("Fix: not run since this drive was dropped")
        case .fixing:
            lines.append("Fix: running")
        case .success(_, let completedAt, let duration):
            fixCompletedAt = completedAt
            lines.append("Fix: applied at \(clock.string(from: completedAt)), took \(Int(duration.rounded())) s")
        case .failed(let message):
            lines.append("Fix: failed. \(message)")
        }

        if benchmarks.isEmpty {
            lines.append("Benchmarks: none run since this drive was dropped")
        } else {
            lines.append("Benchmarks (newest first, local time):")
            for result in benchmarks {
                var line = "  \(clock.string(from: result.timestamp))  "
                line += String(format: "%.1f MB/s (%.0f MB in %.1f s)",
                               result.mbPerSecond,
                               Double(result.bytesWritten) / 1_048_576,
                               result.elapsedSeconds)
                if let fixCompletedAt {
                    line += result.timestamp < fixCompletedAt ? "  before the fix" : "  after the fix"
                }
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Writes the report to `reportPath` (best-effort) and puts it on the
    /// clipboard. Returns the user-facing confirmation line.
    static func deliver(_ report: String) -> String {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(report, forType: .string)
        let saved = (try? report.write(toFile: reportPath, atomically: true, encoding: .utf8)) != nil
        return saved
            ? "Diagnostics copied to the clipboard and saved to \(reportPath). Paste them into your bug report."
            : "Diagnostics copied to the clipboard. Paste them into your bug report."
    }

    private nonisolated static func build(forVolumePath path: String?, session: String?) -> String {
        var out = ""
        func section(_ title: String, _ body: String) {
            out += "=== \(title) ===\n\(body.trimmingCharacters(in: .whitespacesAndNewlines))\n\n"
        }

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        section("T7 Speed Restore diagnostics",
                "App version: \(version) (\(build))\nDate: \(ISO8601DateFormatter().string(from: Date()))\nDropped path: \(path ?? "none")")
        section("macOS", run("/usr/bin/sw_vers") + "\nArchitecture: " + run("/usr/bin/uname", ["-m"]))
        if let session {
            section("This session", session)
        }

        if let path {
            section("diskutil info \(path)", run("/usr/sbin/diskutil", ["info", path]))

            let volInfo = (try? T7Detector.runDiskutilPlist(["info", "-plist", path])) ?? [:]
            var wholeDisks: [String] = []

            if let container = volInfo["APFSContainerReference"] as? String, !container.isEmpty {
                section("diskutil info \(container) (APFS container)",
                        run("/usr/sbin/diskutil", ["info", container]))
                let containerInfo = (try? T7Detector.runDiskutilPlist(["info", "-plist", container])) ?? [:]
                let stores = containerInfo["APFSPhysicalStores"] as? [[String: Any]] ?? []
                for store in stores {
                    guard let id = (store["APFSPhysicalStore"] as? String) ?? (store["DeviceIdentifier"] as? String),
                          !id.isEmpty else { continue }
                    let storeInfo = (try? T7Detector.runDiskutilPlist(["info", "-plist", id])) ?? [:]
                    if let whole = storeInfo["ParentWholeDisk"] as? String, !whole.isEmpty {
                        wholeDisks.append(whole)
                    }
                }
            } else if let whole = volInfo["ParentWholeDisk"] as? String, !whole.isEmpty {
                wholeDisks.append(whole)
            }

            for whole in wholeDisks {
                section("diskutil list \(whole) (physical disk)", run("/usr/sbin/diskutil", ["list", whole]))
                section("diskutil info \(whole)", run("/usr/sbin/diskutil", ["info", whole]))
                section("I/O Registry path of \(whole) (drive first, then what it is plugged into)",
                        ioRegistryPath(bsdName: whole))
                for part in partitions(onWholeDisk: whole) {
                    section("diskutil info \(part)", run("/usr/sbin/diskutil", ["info", part]))
                }
            }
        }

        section("diskutil list (all disks)", run("/usr/sbin/diskutil", ["list"]))
        section("launchctl list (t7fixer)",
                run("/bin/launchctl", ["list"]).split(whereSeparator: \.isNewline)
                    .filter { $0.contains("t7fixer") }.joined(separator: "\n"))

        let logPath = "/tmp/t7fixer-debug.log"
        if let log = try? String(contentsOfFile: logPath, encoding: .utf8) {
            section("\(logPath)", log)
        } else {
            section("\(logPath)", "not present (the fix script has not run on this Mac since the last reboot)")
        }
        return out
    }

    // MARK: - I/O Registry

    /// Properties worth reporting, on whichever registry entry carries them.
    /// The USB device entry has the link speed and `bcdDevice` (firmware
    /// revision). The SCSI layers have the model and revision strings, and
    /// `IOStorageFeatures` says whether macOS can send the drive TRIM
    /// ("Unmap"). Not every key exists on every macOS version, hence the
    /// overlapping spellings.
    private nonisolated static let registryKeys = [
        "USB Product Name", "USB Vendor Name", "kUSBProductString", "kUSBVendorString",
        "idVendor", "idProduct", "bcdDevice", "bcdUSB",
        "Device Speed", "USBSpeed", "UsbLinkSpeed",
        "Device Characteristics", "Protocol Characteristics", "IOStorageFeatures",
    ]

    /// One line per registry entry from the disk's IOMedia up to the root:
    /// the entry's class, plus any of `registryKeys` it has. The classes
    /// alone show which storage driver is in use (UAS or the older
    /// bulk-only one) and every hub between the drive and the Mac. Read
    /// in-process rather than through `system_profiler SPUSBDataType`,
    /// which no longer lists devices on macOS 26.
    private nonisolated static func ioRegistryPath(bsdName: String) -> String {
        let media = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsdName))
        guard media != 0 else { return "no I/O Registry entry for \(bsdName)" }
        var entry: io_registry_entry_t = media
        defer { IOObjectRelease(entry) }

        var lines: [String] = []
        for _ in 0..<48 {
            var line = "unknown class"
            if let className = IOObjectCopyClass(entry)?.takeRetainedValue() {
                line = className as String
            }
            for key in registryKeys {
                guard let value = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() else { continue }
                line += "\n    \(key) = \(describe(value, key: key))"
            }
            lines.append(line)

            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
            IOObjectRelease(entry)
            entry = parent
        }
        return lines.joined(separator: "\n")
    }

    /// Renders a registry value on one line. Serial numbers are left out:
    /// the report gets pasted into public bug trackers.
    private nonisolated static func describe(_ value: Any, key: String = "") -> String {
        if let dict = value as? [String: Any] {
            let parts = dict.keys.sorted()
                .filter { !$0.localizedCaseInsensitiveContains("serial") }
                .map { "\($0): \(describe(dict[$0] as Any, key: $0))" }
            return "{" + parts.joined(separator: ", ") + "}"
        }
        if let array = value as? [Any] {
            return "[" + array.map { describe($0) }.joined(separator: ", ") + "]"
        }
        if let string = value as? String { return string }
        if let number = value as? NSNumber {
            if key == "Device Speed" || key == "USBSpeed", let name = usbSpeedName(number.intValue) {
                return "\(number) (\(name))"
            }
            if key == "bcdDevice" || key == "bcdUSB" || key == "idVendor" || key == "idProduct" {
                return String(format: "0x%04x", number.intValue)
            }
            return number.stringValue
        }
        if let data = value as? Data {
            return data.map { String(format: "%02x", $0) }.joined()
        }
        return "\(value)"
    }

    /// IOUSBHostFamily's connection speed codes.
    private nonisolated static func usbSpeedName(_ code: Int) -> String? {
        switch code {
        case 0: return "Low Speed, 1.5 Mb/s"
        case 1: return "Full Speed, 12 Mb/s"
        case 2: return "High Speed, 480 Mb/s, a USB 2 link"
        case 3: return "SuperSpeed, 5 Gb/s"
        case 4: return "SuperSpeed Plus, 10 Gb/s"
        case 5: return "SuperSpeed Plus, 20 Gb/s"
        default: return nil
        }
    }

    private nonisolated static func partitions(onWholeDisk whole: String) -> [String] {
        guard let plist = try? T7Detector.runDiskutilPlist(["list", "-plist", whole]),
              let all = plist["AllDisksAndPartitions"] as? [[String: Any]],
              let disk = all.first(where: { ($0["DeviceIdentifier"] as? String) == whole }),
              let parts = disk["Partitions"] as? [[String: Any]] else { return [] }
        return parts.compactMap { $0["DeviceIdentifier"] as? String }
    }

    private nonisolated static func run(_ executable: String, _ args: [String] = []) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
        } catch {
            return "could not run \(executable): \(error)"
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? "(non-UTF8 output)"
    }
}
