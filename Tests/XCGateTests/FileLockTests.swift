import Foundation
import Testing
@testable import XCGateCore

@Suite("FileLock and FIFOQueue")
struct FileLockTests {
    private func makeTempDir() throws -> String {
        let path = NSTemporaryDirectory() + "xcgate-lock-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @Test("Enforces mutual exclusion and releases immediately on release()")
    func mutualExclusion() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let lockPath = (dir as NSString).appendingPathComponent("slot-0.lock")
        let first = try FileLock.tryAcquire(path: lockPath)
        #expect(first != nil)
        #expect(LockInspector.isLocked(atPath: lockPath))

        let second = try FileLock.tryAcquire(path: lockPath)
        #expect(second == nil)

        first?.release()
        #expect(!LockInspector.isLocked(atPath: lockPath))

        let third = try FileLock.tryAcquire(path: lockPath)
        #expect(third != nil)
        third?.release()
    }

    @Test("Prunes dead-PID tickets and preserves FIFO order")
    func fifoOrderingAndDeadPruning() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let queue = FIFOQueue(directory: dir)
        try queue.ensureDirectory()

        let deadTicket = QueueTicket(timestampMs: 1000, pid: 999_999, sequence: 1)
        let firstAlive = QueueTicket(timestampMs: 2000, pid: 100, sequence: 1)
        let secondAlive = QueueTicket(timestampMs: 2000, pid: 100, sequence: 2)

        for ticket in [secondAlive, deadTicket, firstAlive] {
            FileManager.default.createFile(atPath: queue.ticketPath(for: ticket), contents: Data())
        }

        let live = queue.liveTickets(isAlive: { $0 == 100 })
        #expect(live == [firstAlive, secondAlive])
        #expect(!FileManager.default.fileExists(atPath: queue.ticketPath(for: deadTicket)))
    }

    @Test("Times out cleanly when all slots remain held")
    func slotPoolTimeout() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let pool = SlotPool(rootDirectory: dir, slotCount: 1)
        let held = try pool.acquire(timeout: 1.0, pollInterval: 0.02)
        defer { held.release() }

        #expect(pool.activeSlotIndices() == [0])

        do {
            _ = try pool.acquire(timeout: 0.15, pollInterval: 0.02)
            Issue.record("Expected timeout error")
        } catch let error as FileLockError {
            if case .timedOut = error {
                // Expected.
            } else {
                Issue.record("Unexpected FileLockError: \(error)")
            }
        }
    }
}
