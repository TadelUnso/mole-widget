import Foundation
import IOKit

public struct ExternalVolume: Equatable, Identifiable {
    public let id: String // mount path distinguishes duplicate volume names
    public let driverID: UInt64?
    public let name: String
    public let usage: DiskUsageSnapshot

    static func accepts(local: Bool?, isInternal: Bool?) -> Bool {
        local == true && isInternal == false
    }
}

/// Root volume usage + cumulative I/O counters from IOKit.
public struct DiskCollector {
    public init() {}

    public func externalVolumes() -> [ExternalVolume] {
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsInternalKey, .volumeNameKey]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes
        ) ?? []
        return urls.compactMap { url -> ExternalVolume? in
            guard url.path.hasPrefix("/Volumes/"),
                  let info = try? url.resourceValues(forKeys: keys),
                  ExternalVolume.accepts(local: info.volumeIsLocal, isInternal: info.volumeIsInternal),
                  let snapshot = usage(path: url.path), snapshot.total > 0 else { return nil }
            return ExternalVolume(id: url.path, driverID: driverID(path: url.path), name: info.volumeName ?? url.lastPathComponent, usage: snapshot)
        }.sorted { $0.id < $1.id }
    }

    public func usage(path: String = "/") -> DiskUsageSnapshot? {
        let url = URL(fileURLWithPath: path)
        guard
            let values = try? url.resourceValues(forKeys: [
                .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
            ]),
            let total = values.volumeTotalCapacity,
            let available = values.volumeAvailableCapacityForImportantUsage
                ?? values.volumeAvailableCapacity.map({ Int64($0) })
        else { return nil }

        var fs = statfs()
        let fsName: String
        if statfs(path, &fs) == 0 {
            fsName = withUnsafeBytes(of: fs.f_fstypename) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }.uppercased()
        } else {
            fsName = "?"
        }
        // max(0, …): APFS can return a negative available capacity under purgeable pressure,
        // and UInt64(negative) is a runtime trap.
        return DiskUsageSnapshot(
            total: UInt64(max(0, total)),
            free: UInt64(max(0, available)),
            fileSystem: fsName
        )
    }

    // Walk from the mounted APFS volume through its container to the physical driver.
    // The sealed startup snapshot has no matching media on some systems.
    public func driverID(path: String = "/System/Volumes/Data") -> UInt64? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        let device = withUnsafeBytes(of: fs.f_mntfromname) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        guard device.hasPrefix("/dev/"),
              let match = IOBSDNameMatching(kIOMainPortDefault, 0, String(device.dropFirst(5))) else { return nil }
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, match)
        while entry != 0 {
            let current = entry
            defer { IOObjectRelease(current) }
            if IOObjectConformsTo(current, "IOBlockStorageDriver") != 0 {
                var id: UInt64 = 0
                return IORegistryEntryGetRegistryEntryID(current, &id) == KERN_SUCCESS ? id : nil
            }
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &entry) == KERN_SUCCESS else { break }
        }
        return nil
    }

    public func ioCounters() -> DiskIOCounters? {
        driverID().flatMap { countersByDriver()[$0] }
    }

    public func countersByDriver() -> [UInt64: DiskIOCounters] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"),
                                           &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }
        var result: [UInt64: DiskIOCounters] = [:]
        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != 0 else { break }
            defer { IOObjectRelease(entry) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS,
                  let stats = IORegistryEntryCreateCFProperty(entry, "Statistics" as CFString,
                      kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
                  let read = stats["Bytes (Read)"] as? UInt64,
                  let written = stats["Bytes (Write)"] as? UInt64 else { continue }
            result[id] = DiskIOCounters(bytesRead: read, bytesWritten: written)
        }
        return result
    }
}
