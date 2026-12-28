import Darwin
import Foundation

public enum FileLockError: Error, Sendable, Equatable, CustomStringConvertible {
    case openFailed(path: String, errno: Int32)
    case lockFailed(path: String, errno: Int32)
    case timedOut(seconds: TimeInterval)

    public var description: String {
        switch self {
        case .openFailed(let path, let err):
            return "Failed to open lock file \(path): errno \(err)"
        case .lockFailed(let path, let err):
            return "Failed to acquire lock on \(path): errno \(err)"
        case .timedOut(let seconds):
            return "Timed out waiting for lock after \(Int(seconds))s"
        }
    }
}

/// Kernel advisory file lock backed by `Darwin.flock`.
///
/// Opens with `O_CLOEXEC` so child processes (or daemons they spawn) never inherit the lock
/// descriptor. If the owning process exits normally or receives `SIGKILL`, the kernel closes
/// the descriptor and releases the lock immediately.
public final class FileLock: @unchecked Sendable {
    public let path: String
    private let stateLock = NSLock()
    private var fd: Int32

    private init(path: String, fd: Int32) {
        self.path = path
        self.fd = fd
    }

    deinit {
        release()
    }

    /// Attempts a non-blocking exclusive lock. Returns `nil` if another open file description
    /// currently holds the lock.
    public static func tryAcquire(path: String) throws -> FileLock? {
        try ensureParentDirectory(for: path)
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw FileLockError.openFailed(path: path, errno: errno)
        }

        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            return FileLock(path: path, fd: fd)
        }

        let err = errno
        close(fd)
        if err == EWOULDBLOCK || err == EAGAIN {
            return nil
        }
        throw FileLockError.lockFailed(path: path, errno: err)
    }

    /// Waits up to `timeout` seconds to acquire an exclusive lock.
    public static func acquire(
        path: String,
        timeout: TimeInterval,
        pollInterval: TimeInterval = 0.05
    ) throws -> FileLock {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let lock = try tryAcquire(path: path) {
                return lock
            }
            if Date() >= deadline {
                throw FileLockError.timedOut(seconds: timeout)
            }
            Thread.sleep(forTimeInterval: min(pollInterval, max(0.005, deadline.timeIntervalSinceNow)))
        }
    }

    public func release() {
        stateLock.lock()
        let currentFD = fd
        fd = -1
        stateLock.unlock()

        if currentFD >= 0 {
            _ = flock(currentFD, LOCK_UN)
            close(currentFD)
        }
    }

    public static func ensureParentDirectory(for filePath: String) throws {
        let parent = (filePath as NSString).deletingLastPathComponent
        guard !parent.isEmpty else { return }
        try FileManager.default.createDirectory(
            atPath: parent,
            withIntermediateDirectories: true,
            attributes: nil
        )
    }
}

public enum LockInspector {
    /// Non-destructively probes whether an exclusive `flock` is currently held on `path`.
    public static func isLocked(atPath path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path) else {
            return false
        }
        let fd = open(path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }

    public static func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }
}

public struct QueueTicket: Sendable, Equatable, Comparable {
    public let timestampMs: UInt64
    public let pid: pid_t
    public let sequence: UInt64
    public let filename: String

    public init(timestampMs: UInt64, pid: pid_t, sequence: UInt64) {
        self.timestampMs = timestampMs
        self.pid = pid
        self.sequence = sequence
        self.filename = "\(timestampMs).\(pid).\(sequence)"
    }

    public static func parse(_ filename: String) -> QueueTicket? {
        let parts = filename.split(separator: ".")
        guard parts.count == 3,
              let ts = UInt64(parts[0]),
              let pid = Int32(parts[1]),
              let seq = UInt64(parts[2])
        else {
            return nil
        }
        return QueueTicket(timestampMs: ts, pid: pid, sequence: seq)
    }

    public static func < (lhs: QueueTicket, rhs: QueueTicket) -> Bool {
        if lhs.timestampMs != rhs.timestampMs { return lhs.timestampMs < rhs.timestampMs }
        if lhs.pid != rhs.pid { return lhs.pid < rhs.pid }
        return lhs.sequence < rhs.sequence
    }
}

private final class TicketSequenceGenerator: @unchecked Sendable {
    static let shared = TicketSequenceGenerator()
    private let lock = NSLock()
    private var counter: UInt64 = 0

    func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        counter &+= 1
        return counter
    }
}

/// Directory-backed FIFO queue that automatically prunes tickets left behind by dead PIDs.
public struct FIFOQueue: Sendable {
    public let directory: String

    public init(directory: String) {
        self.directory = directory
    }

    public func ensureDirectory() throws {
        try FileManager.default.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true,
            attributes: nil
        )
    }

    public func enqueue(pid: pid_t = getpid()) throws -> QueueTicket {
        try ensureDirectory()
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000.0)
        let ticket = QueueTicket(
            timestampMs: nowMs,
            pid: pid,
            sequence: TicketSequenceGenerator.shared.next()
        )
        let path = ticketPath(for: ticket)
        FileManager.default.createFile(atPath: path, contents: Data())
        return ticket
    }

    public func remove(_ ticket: QueueTicket) {
        try? FileManager.default.removeItem(atPath: ticketPath(for: ticket))
    }

    public func ticketPath(for ticket: QueueTicket) -> String {
        (directory as NSString).appendingPathComponent(ticket.filename)
    }

    /// Lists live tickets in strict FIFO order, deleting any entries whose PID is no longer alive.
    public func liveTickets(
        isAlive: (pid_t) -> Bool = LockInspector.isProcessAlive
    ) -> [QueueTicket] {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            return []
        }
        var live: [QueueTicket] = []
        for entry in entries {
            guard let ticket = QueueTicket.parse(entry) else { continue }
            if isAlive(ticket.pid) {
                live.append(ticket)
            } else {
                remove(ticket)
            }
        }
        return live.sorted()
    }

    public func headTicket(
        isAlive: (pid_t) -> Bool = LockInspector.isProcessAlive
    ) -> QueueTicket? {
        liveTickets(isAlive: isAlive).first
    }
}

public struct SlotLease: Sendable {
    public let slotIndex: Int
    public let lock: FileLock

    public init(slotIndex: Int, lock: FileLock) {
        self.slotIndex = slotIndex
        self.lock = lock
    }

    public func release() {
        lock.release()
    }
}

/// Manages `N` numbered exclusive `FileLock` slots behind a fair `FIFOQueue`.
public struct SlotPool: Sendable {
    public let rootDirectory: String
    public let slotCount: Int
    public let queue: FIFOQueue

    public init(rootDirectory: String, slotCount: Int) {
        self.rootDirectory = rootDirectory
        self.slotCount = max(1, slotCount)
        self.queue = FIFOQueue(directory: (rootDirectory as NSString).appendingPathComponent("queue"))
    }

    public func slotLockPath(_ index: Int) -> String {
        (rootDirectory as NSString).appendingPathComponent("slot-\(index).lock")
    }

    public func activeSlotIndices() -> [Int] {
        (0..<slotCount).filter { LockInspector.isLocked(atPath: slotLockPath($0)) }
    }

    public func acquire(
        timeout: TimeInterval,
        pollInterval: TimeInterval = 0.1,
        allowedSlotCount: (@Sendable () -> Int)? = nil,
        onWait: (@Sendable () -> Void)? = nil
    ) throws -> SlotLease {
        try FileManager.default.createDirectory(
            atPath: rootDirectory,
            withIntermediateDirectories: true,
            attributes: nil
        )
        let ticket = try queue.enqueue()
        defer { queue.remove(ticket) }

        let deadline = Date().addingTimeInterval(timeout)
        var announcedWait = false

        while true {
            if queue.headTicket() == ticket {
                let effectiveSlots = max(1, min(slotCount, allowedSlotCount?() ?? slotCount))
                for index in 0..<effectiveSlots {
                    if let lock = try FileLock.tryAcquire(path: slotLockPath(index)) {
                        return SlotLease(slotIndex: index, lock: lock)
                    }
                }
            }

            if !announcedWait {
                announcedWait = true
                onWait?()
            }

            if Date() >= deadline {
                throw FileLockError.timedOut(seconds: timeout)
            }

            Thread.sleep(forTimeInterval: min(pollInterval, max(0.01, deadline.timeIntervalSinceNow)))
        }
    }
}
