import Darwin
import Foundation

/// Holds a log that other processes append to under a size bound while they
/// write, so one runaway session never fills the disk.
///
/// The writers hold the file open `O_APPEND` (Wine's processes inherit it as
/// stderr) and are not ours to stop, so the bound is kept from outside: a
/// watch on the file wakes when it grows, at most once per ``rest``, and
/// rotates it past ``limit``. An idle log costs no wakeups.
///
/// A place in the log is a ``position(of:)``, which counts every byte rotated
/// away, so a reader that took one before a rotation still finds what came
/// after it (``growth(of:since:atMost:)``).
nonisolated final class LogCap: @unchecked Sendable {
    let url: URL
    let limit: Int
    /// The quiet time after each check; writes in it are seen when it ends.
    let rest: DispatchTimeInterval

    private let queue: DispatchQueue
    /// Confined to `queue`: the watch on the file at ``url``.
    private var current: Watch?
    /// Confined to `queue`: files moved or deleted from ``url`` while Wine
    /// still writes to them. Each is held under the bound by emptying it, and
    /// kept for the life of the process, since nothing tells when the last
    /// writer lets go.
    private var detached: [Watch] = []

    private nonisolated final class Watch: @unchecked Sendable {
        let source: any DispatchSourceFileSystemObject
        /// Read-write, for the truncation; it follows the file wherever it goes.
        let descriptor: Int32
        var resting = false

        init(source: any DispatchSourceFileSystemObject, descriptor: Int32) {
            self.source = source
            self.descriptor = descriptor
        }
    }

    init(url: URL, limit: Int, rest: DispatchTimeInterval = .seconds(1)) {
        self.url = url
        self.limit = limit
        self.rest = rest
        queue = DispatchQueue(label: "sevo.logcap.\(url.lastPathComponent)", qos: .utility)
    }

    /// Starts the watch unless one runs and checks the size at once; returns
    /// without waiting for either. A file that does not exist yet is watched
    /// from the next call after it does.
    func arm() {
        queue.async { [self] in
            guard current == nil else { return }
            let descriptor = open(url.path, O_RDWR | O_CLOEXEC)
            guard descriptor >= 0 else { return }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.extend, .delete, .rename, .revoke], queue: queue,
            )
            let watch = Watch(source: source, descriptor: descriptor)
            source.setEventHandler { [weak self, unowned watch] in
                self?.handle(watch.source.data, on: watch)
            }
            source.setCancelHandler { close(descriptor) }
            current = watch
            source.resume()
            Self.rotateIfLarge(url, over: limit)
        }
    }

    /// Ends every watch; returns once they are ended.
    func disarm() {
        queue.sync {
            for watch in [current].compactMap(\.self) + detached { end(watch) }
            current = nil
            detached = []
        }
    }

    /// Runs once ``arm()`` and every check queued before this call are done.
    func settle() {
        queue.sync {}
    }

    deinit {
        // A suspended source traps when released.
        for watch in [current].compactMap(\.self) + detached { end(watch) }
    }

    private func end(_ watch: Watch) {
        if watch.resting { watch.source.resume() }
        watch.resting = false
        watch.source.cancel()
    }

    /// Runs on `queue`.
    private func handle(_ events: DispatchSource.FileSystemEvent, on watch: Watch) {
        if events.contains(.revoke) {
            end(watch)
            if watch === current { current = nil }
            detached.removeAll { $0 === watch }
            return
        }
        // The file left the path, and Wine writes on into it: it is bounded
        // where it is, and the next arm() watches the one at the path.
        if watch === current, !events.isDisjoint(with: [.delete, .rename]) {
            current = nil
            detached.append(watch)
        }
        if watch === current {
            Self.rotateIfLarge(url, over: limit)
        } else {
            var status = stat()
            if fstat(watch.descriptor, &status) == 0, Int(status.st_size) > limit {
                ftruncate(watch.descriptor, 0)
            }
        }
        watch.source.suspend()
        watch.resting = true
        queue.asyncAfter(deadline: .now() + rest) { [weak watch] in
            guard let watch, watch.resting else { return }
            watch.resting = false
            watch.source.resume()
        }
    }

    // MARK: - Rotation

    /// When the file is over `limit`, keeps its last `limit` bytes, from the
    /// first whole line, as `<name>.old.log` and empties it in place. Answers
    /// whether it rotated.
    ///
    /// Copy and truncate, never rename: the writers would keep appending to
    /// the renamed inode. Only the tail is copied, so a file found far over
    /// the bound never doubles on disk. One process rotates at a time, under
    /// an advisory lock, and reads the size again inside it: the second to
    /// cross the bound finds the file already rotated.
    @discardableResult
    static func rotateIfLarge(_ url: URL, over limit: Int) -> Bool {
        let descriptor = open(url.path, O_RDWR | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return false }
        defer { flock(descriptor, LOCK_UN) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, Int(status.st_size) > limit else { return false }

        let base = attribute(baseAttribute, of: descriptor) ?? 0
        let old = oldURL(of: url)
        let staging = old.appendingPathExtension("partial")
        let copy = copyTail(of: descriptor, from: Int(status.st_size) - limit, upTo: limit * 2, to: staging)
        if let copy {
            setAttribute(startAttribute, to: base + UInt64(copy.start), at: staging)
            rename(staging.path, old.path)
        }
        // Truncated before the base moves: a reader between the two places
        // itself early and reads a stretch twice, never skips one.
        ftruncate(descriptor, 0)
        setAttribute(baseAttribute, to: base + UInt64(copy?.end ?? Int(status.st_size)), of: descriptor)
        return true
    }

    /// Copies from the first line that starts at or after `start` to the end
    /// of the file, at most `cap` bytes; answers the file offsets copied.
    private static func copyTail(
        of descriptor: Int32, from start: Int, upTo cap: Int, to url: URL,
    ) -> (start: Int, end: Int)? {
        let out = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard out >= 0 else { return nil }
        defer { close(out) }
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        // One byte early, so a `start` on a line's first byte keeps that line.
        var offset = max(0, start - 1)
        var copiedFrom: Int? = start == 0 ? 0 : nil
        while offset - start < cap {
            let count = buffer.withUnsafeMutableBytes {
                pread(descriptor, $0.baseAddress, $0.count, off_t(offset))
            }
            guard count > 0 else { break }
            var from = 0
            if copiedFrom == nil {
                guard let newline = buffer[..<count].firstIndex(of: UInt8(ascii: "\n")) else {
                    offset += count
                    continue
                }
                from = newline + 1
                copiedFrom = offset + from
            }
            let written = buffer[from ..< count].withUnsafeBytes { write(out, $0.baseAddress, $0.count) }
            guard written == count - from else { return nil }
            offset += count
        }
        return (copiedFrom ?? offset, offset)
    }

    // MARK: - Positions across rotation

    /// Where the log ends now, counting every byte rotated away before.
    static func position(of url: URL) -> UInt64 {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return 0 }
        defer { close(descriptor) }
        return stableEnd(of: descriptor)?.end ?? 0
    }

    /// What the log gained after `position`: at most `limit` bytes, its last.
    /// Read from `<name>.old.log` first when the log rotated since; a log that
    /// ends before `position` was replaced and is read from its start.
    static func growth(of url: URL, since position: UInt64, atMost limit: Int) -> Growth {
        let live = open(url.path, O_RDONLY | O_CLOEXEC)
        guard live >= 0 else { return Growth(data: Data(), end: position, clipped: false) }
        defer { close(live) }
        guard let stable = stableEnd(of: live) else {
            return Growth(data: Data(), end: position, clipped: false)
        }
        let base = stable.base
        let size = stable.end - stable.base
        var segments: [(descriptor: Int32, from: UInt64, to: UInt64)] = []
        var oldDescriptor: Int32 = -1
        defer { if oldDescriptor >= 0 { close(oldDescriptor) } }
        if position < base {
            oldDescriptor = open(oldURL(of: url).path, O_RDONLY | O_CLOEXEC)
            var status = stat()
            if oldDescriptor >= 0, fstat(oldDescriptor, &status) == 0 {
                let oldSize = UInt64(status.st_size)
                let oldStart = attribute(startAttribute, of: oldDescriptor) ?? base - min(base, oldSize)
                segments.append((oldDescriptor, position > oldStart ? min(position - oldStart, oldSize) : 0, oldSize))
            }
            segments.append((live, 0, size))
        } else {
            let from = position - base
            segments.append((live, from > size ? 0 : from, size))
        }

        var budget = UInt64(max(0, limit))
        var clipped = false
        for index in segments.indices.reversed() {
            let length = segments[index].to - segments[index].from
            if length > budget {
                segments[index].from = segments[index].to - budget
                clipped = true
            }
            budget -= segments[index].to - segments[index].from
        }
        var data = Data()
        for segment in segments where segment.to > segment.from {
            let length = Int(segment.to - segment.from)
            var chunk = Data(count: length)
            let read = chunk.withUnsafeMutableBytes {
                pread(segment.descriptor, $0.baseAddress, length, off_t(segment.from))
            }
            if read > 0 { data.append(chunk.prefix(read)) }
        }
        return Growth(data: data, end: base + size, clipped: clipped)
    }

    /// A log's growth past a position.
    nonisolated struct Growth: Sendable {
        let data: Data
        /// The position the read ends at.
        let end: UInt64
        /// Whether `data` begins after where the growth began, mid-line.
        let clipped: Bool
    }

    /// The base and end of a file read twice the same way: a rotation that
    /// lands between the two reads is read again.
    private static func stableEnd(of descriptor: Int32) -> (base: UInt64, end: UInt64)? {
        for _ in 0 ..< 3 {
            let base = attribute(baseAttribute, of: descriptor) ?? 0
            var status = stat()
            guard fstat(descriptor, &status) == 0 else { return nil }
            if (attribute(baseAttribute, of: descriptor) ?? 0) == base {
                return (base, base + UInt64(status.st_size))
            }
        }
        return nil
    }

    static func oldURL(of url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("old.log")
    }

    /// On the log: the bytes rotated away before its first byte.
    private static let baseAttribute = "glass.kagerou.log.base"
    /// On `<name>.old.log`: the position of its first byte.
    private static let startAttribute = "glass.kagerou.log.start"

    private static func attribute(_ name: String, of descriptor: Int32) -> UInt64? {
        var buffer = [UInt8](repeating: 0, count: 24)
        let count = fgetxattr(descriptor, name, &buffer, buffer.count, 0, 0)
        guard count > 0 else { return nil }
        return UInt64(String(decoding: buffer[..<count], as: UTF8.self))
    }

    private static func setAttribute(_ name: String, to value: UInt64, of descriptor: Int32) {
        let text = Array(String(value).utf8)
        fsetxattr(descriptor, name, text, text.count, 0, 0)
    }

    private static func setAttribute(_ name: String, to value: UInt64, at url: URL) {
        let text = Array(String(value).utf8)
        setxattr(url.path, name, text, text.count, 0, 0)
    }
}
