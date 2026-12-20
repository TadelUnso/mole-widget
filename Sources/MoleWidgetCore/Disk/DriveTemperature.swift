import Foundation
import IOKit

enum DriveTemperature {
    private struct Report: Decodable {
        struct Sensor: Decodable { let current: Int }
        let temperature: Sensor
    }

    static func parse(_ data: Data) -> Int? {
        guard let value = try? JSONDecoder().decode(Report.self, from: data).temperature.current,
              (-40...150).contains(value) else { return nil }
        return value
    }

    // Resolve the same physical storage driver used by the throughput sampler.
    static func device(_ id: UInt64) -> String? {
        let driver = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
        guard driver != 0 else { return nil }
        defer { IOObjectRelease(driver) }
        var media: io_registry_entry_t = 0
        guard IORegistryEntryGetChildEntry(driver, kIOServicePlane, &media) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(media) }
        guard let name = IORegistryEntryCreateCFProperty(media, "BSD Name" as CFString,
            kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
            name.range(of: "^disk[0-9]+$", options: .regularExpression) != nil else { return nil }
        return "/dev/" + name
    }

    static func read(_ ids: Set<UInt64>) -> [UInt64: Int] {
        guard let tool = ["/opt/homebrew/bin/smartctl", "/usr/local/bin/smartctl", "/opt/local/bin/smartctl"]
            .first(where: FileManager.default.isExecutableFile(atPath:)) else { return [:] }
        var result: [UInt64: Int] = [:]
        for id in ids {
            guard let path = device(id) else { continue }
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = ["-n", "standby", "-j", "-A", path]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { continue }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if process.isRunning { process.terminate() }
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if device(id) == path { result[id] = parse(data) }
        }
        return result
    }
}
