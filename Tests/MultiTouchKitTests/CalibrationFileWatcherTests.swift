import Foundation
import Testing
@testable import MultiTouchKit

@Suite struct CalibrationFileWatcherTests {
    @Test func detectsChangesOnlyWhileWatching() throws {
        let queue = DispatchQueue(label: "test.calibration-watcher")
        let date = Locked<Date?>(nil)
        let changes = Locked<[Date?]>([])
        let notification = DispatchSemaphore(value: 0)
        let watcher = queue.sync {
            CalibrationFileWatcher(queue: queue, interval: .milliseconds(20), leeway: .milliseconds(5),
                                   modificationDate: { date.wrapped }) {
                changes.withLock { $0.append(date.wrapped) }
                notification.signal()
            }
        }
        defer { queue.sync { watcher.cancel() } }

        let first = Date(timeIntervalSince1970: 10)
        date.wrapped = first
        try #require(notification.wait(timeout: .now() + 2) == .success)
        #expect(notification.wait(timeout: .now() + .milliseconds(80)) == .timedOut)
        date.wrapped = nil
        try #require(notification.wait(timeout: .now() + 2) == .success)
        #expect(changes.wrapped == [first, nil])

        queue.sync { watcher.cancel() }
        let second = Date(timeIntervalSince1970: 20)
        date.wrapped = second
        #expect(notification.wait(timeout: .now() + .milliseconds(80)) == .timedOut)

        // A new device resolves calibration itself; the watcher starts from the current mtime.
        let reopened = queue.sync {
            CalibrationFileWatcher(queue: queue, interval: .milliseconds(20), leeway: .milliseconds(5),
                                   modificationDate: { date.wrapped }) {
                changes.withLock { $0.append(date.wrapped) }
                notification.signal()
            }
        }
        defer { queue.sync { reopened.cancel() } }
        #expect(notification.wait(timeout: .now() + .milliseconds(80)) == .timedOut)
        let third = Date(timeIntervalSince1970: 30)
        date.wrapped = third
        try #require(notification.wait(timeout: .now() + 2) == .success)
        #expect(changes.wrapped == [first, nil, third])
    }

    @Test(.enabled(if: HotPathBenchmarks.enabled)) func idlePollBaseline() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("calibration.json")
        try Data("{}".utf8).write(to: url)
        let store = TouchCalibrationStore(url: url)
        let queue = DispatchQueue(label: "test.calibration-watcher.idle")
        let probes = Locked(0)
        // b6a9df9 starts this timer even with zero opened devices.
        let baseline = queue.sync {
            CalibrationFileWatcher(queue: queue, modificationDate: {
                probes.withLock { $0 += 1 }
                return store.modificationDate
            }, onChange: {})
        }
        defer { queue.sync { baseline.cancel() } }
        // Current manager constructs no watcher for zero devices, so it never calls the probe.
        try await Task.sleep(for: .seconds(9))
        let periodic = queue.sync { baseline.cancel(); return probes.wrapped - 1 }
        print("BENCH 9 s, zero devices: old schedule \(periodic) timer callbacks and mtime reads (+1 initial read), current no schedule")
        #expect(periodic > 0)
    }
}
