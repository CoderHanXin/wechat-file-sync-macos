import CoreServices
import Foundation

struct ArchiveChanges {
    var full = false
    var files = Set<String>()
    var months = Set<String>()
    var archives = Set<String>()
    var empty: Bool { !full && files.isEmpty && months.isEmpty && archives.isEmpty }
}

// Notifications are hints only. The serial worker always revalidates the paths and identities.
final class ArchiveEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = ArchiveChanges()
    let source: String
    let archive: String

    init(source: String, archive: String) {
        self.source = source
        self.archive = archive
    }

    func add(_ relative: String) { lock.withLock { _ = pending.files.insert(relative) } }
    func rescan() { lock.withLock { pending.full = true } }
    var ready: Bool { lock.withLock { !pending.empty } }
    func drain() -> ArchiveChanges {
        lock.withLock {
            defer { pending = ArchiveChanges() }
            return pending
        }
    }

    func receive(_ path: String, flags: UInt32) {
        let lost = UInt32(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
                | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
        lock.withLock {
            if flags & lost != 0 || pending.files.count + pending.archives.count >= 4096 {
                pending = ArchiveChanges(full: true)
            } else if path.hasPrefix(source + "/") {
                let relative = String(path.dropFirst(source.count + 1))
                if ReceiptIntake.isMonthlyFile(relative) {
                    pending.files.insert(relative)
                } else if ReceiptIntake.isMonthlyFile(relative + "/x") {
                    pending.months.insert(relative)
                }
            } else if path.hasPrefix(archive + "/") {
                let name = String(path.dropFirst(archive.count + 1))
                if !name.contains("/") { pending.archives.insert(name) }
            } else {
                pending.full = true
            }
        }
    }
}

final class ArchiveWatch {
    private let stream: FSEventStreamRef
    init?(_ events: ArchiveEvents) {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(events).toOpaque(),
            retain: { UnsafeRawPointer(Unmanaged<ArchiveEvents>.fromOpaque($0!).retain().toOpaque()) },
            release: { Unmanaged<ArchiveEvents>.fromOpaque($0!).release() }, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
        guard
            let value = FSEventStreamCreate(
                nil,
                { _, context, count, paths, flags, _ in
                    guard let context else { return }
                    let events = Unmanaged<ArchiveEvents>.fromOpaque(context).takeUnretainedValue()
                    let list = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
                    for i in 0..<count { events.receive(String(cString: list[i]), flags: flags[i]) }
                }, &context, [events.source, events.archive] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.6, flags)
        else { return nil }
        FSEventStreamSetDispatchQueue(value, DispatchQueue.global(qos: .utility))
        guard FSEventStreamStart(value) else {
            FSEventStreamInvalidate(value)
            FSEventStreamRelease(value)
            return nil
        }
        stream = value
    }
    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
