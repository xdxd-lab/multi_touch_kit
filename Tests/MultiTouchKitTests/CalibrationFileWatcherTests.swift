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

    /// 可以卡住讀取的測試環境：`hold` 之後的輪詢會停在讀取中，直到 `release`
    private final class Fixture: @unchecked Sendable {
        let queue = DispatchQueue(label: "test.calibration-watcher.device", qos: .userInteractive)
        let pollQueue = DispatchQueue(label: "test.calibration-watcher.poll")
        let onDeviceQueue = DispatchSpecificKey<Bool>()
        let date = Locked<Date?>(Date(timeIntervalSince1970: 1))
        let holding = Locked(false)
        let readStarted = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let notified = DispatchSemaphore(value: 0)
        /// 每次通知是否在裝置佇列上
        let notifications = Locked<[Bool]>([])
        let readsOnDeviceQueue = Locked(0)

        init() { queue.setSpecific(key: onDeviceQueue, value: true) }

        /// 在裝置佇列上呼叫
        func makeWatcher(onChange: @escaping @Sendable () -> Void = {}) -> CalibrationFileWatcher {
            CalibrationFileWatcher(queue: queue, pollQueue: pollQueue, interval: .milliseconds(5), leeway: .milliseconds(1),
                                   modificationDate: { [self] in
                if DispatchQueue.getSpecific(key: onDeviceQueue) == true { readsOnDeviceQueue.withLock { $0 += 1 } }
                if holding.withLock({ value in defer { value = false }; return value }) {
                    readStarted.signal()
                    _ = release.wait(timeout: .now() + 10)
                }
                return date.wrapped
            }) { [self] in
                notifications.withLock { $0.append(DispatchQueue.getSpecific(key: onDeviceQueue) == true) }
                onChange()
                notified.signal()
            }
        }

        /// 執行到 `body` 完成；`queue` 被卡住時回傳 false，不會讓測試停住
        func finishes(on queue: DispatchQueue, _ body: @escaping @Sendable () -> Void = {}) -> Bool {
            let done = DispatchSemaphore(value: 0)
            queue.async { body(); done.signal() }
            return done.wait(timeout: .now() + 2) == .success
        }

        /// 等待途中的輪詢結束，以及它可能送出的通知執行完
        func drain() -> Bool { finishes(on: pollQueue) && finishes(on: queue) }
    }

    @Test("讀取卡住時，裝置佇列照常執行；通知仍在裝置佇列上")
    func slowReadDoesNotBlockDeviceQueue() throws {
        let f = Fixture()
        let watcher = f.queue.sync { f.makeWatcher() }
        f.holding.wrapped = true
        try #require(f.readStarted.wait(timeout: .now() + 2) == .success)
        #expect(f.finishes(on: f.queue))
        f.date.wrapped = Date(timeIntervalSince1970: 2)
        f.release.signal()
        #expect(f.notified.wait(timeout: .now() + 2) == .success)
        f.queue.sync { watcher.cancel() }
        #expect(f.notifications.wrapped == [true])
        #expect(f.readsOnDeviceQueue.wrapped == 1, "只有建立時的基準在裝置佇列上讀取")
    }

    @Test("讀取途中取消：不等待讀取，結果丟棄")
    func cancelDuringReadDiscardsResult() throws {
        let f = Fixture()
        let watcher = f.queue.sync { f.makeWatcher() }
        f.holding.wrapped = true
        try #require(f.readStarted.wait(timeout: .now() + 2) == .success)
        #expect(f.finishes(on: f.queue) { watcher.cancel() })
        f.date.wrapped = Date(timeIntervalSince1970: 2)
        f.release.signal()
        #expect(f.drain())
        #expect(f.notifications.wrapped.isEmpty)
    }

    @Test("通知已排入佇列後取消並立刻重開：舊結果不通知，新監看照常運作")
    func cancelAfterReadThenRestart() throws {
        let f = Fixture()
        let old = Locked(0), new = Locked(0)
        let first = f.queue.sync { f.makeWatcher { old.withLock { $0 += 1 } } }
        let second: CalibrationFileWatcher = f.queue.sync {
            // 裝置佇列正忙，變更的通知只能排隊
            f.holding.wrapped = true
            #expect(f.readStarted.wait(timeout: .now() + 2) == .success)
            f.date.wrapped = Date(timeIntervalSince1970: 2)
            f.release.signal()
            #expect(f.finishes(on: f.pollQueue))
            first.cancel()
            return f.makeWatcher { new.withLock { $0 += 1 } }
        }
        #expect(f.drain())
        #expect(old.wrapped == 0 && new.wrapped == 0)
        f.date.wrapped = Date(timeIntervalSince1970: 3)
        #expect(f.notified.wait(timeout: .now() + 2) == .success)
        f.queue.sync { second.cancel() }
        #expect(f.drain())
        #expect(old.wrapped == 0 && new.wrapped == 1)
    }

    @Test("建立監看後、第一次輪詢前的更新不會漏掉")
    func updateBeforeFirstPollIsDetected() {
        let f = Fixture()
        let watcher = f.queue.sync {
            let watcher = f.makeWatcher()
            // manager 在這裡讀取校正；讀完後檔案才更新
            f.date.wrapped = Date(timeIntervalSince1970: 2)
            return watcher
        }
        #expect(f.notified.wait(timeout: .now() + 2) == .success)
        f.queue.sync { watcher.cancel() }
        #expect(f.drain())
        #expect(f.notifications.wrapped.count == 1)
    }

    @Test("在通知中取消不會死結，之後不再通知")
    func cancelInsideNotification() {
        let f = Fixture()
        let box = Locked<CalibrationFileWatcher?>(nil)
        f.queue.sync { box.wrapped = f.makeWatcher { box.wrapped?.cancel() } }
        f.date.wrapped = Date(timeIntervalSince1970: 2)
        #expect(f.notified.wait(timeout: .now() + 2) == .success)
        f.date.wrapped = Date(timeIntervalSince1970: 3)
        #expect(f.notified.wait(timeout: .now() + .milliseconds(50)) == .timedOut)
        #expect(f.finishes(on: f.queue))
        #expect(f.notifications.wrapped.count == 1)
    }

    @Test("實際檔案的建立、原子替換與刪除，每次變化各通知一次")
    func fileChangesNotifyExactlyOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TouchCalibrationStore(url: dir.appendingPathComponent("calibration.json"))
        let queue = DispatchQueue(label: "test.calibration-watcher.file")
        let count = Locked(0)
        let notified = DispatchSemaphore(value: 0)
        let watcher = queue.sync {
            CalibrationFileWatcher(queue: queue, interval: .milliseconds(5), leeway: .milliseconds(1),
                                   modificationDate: { store.modificationDate }) {
                count.withLock { $0 += 1 }
                notified.signal()
            }
        }
        defer { queue.sync { watcher.cancel() } }
        for _ in 0..<5 {
            try Data("{}".utf8).write(to: store.url, options: .atomic)
            #expect(notified.wait(timeout: .now() + 2) == .success)
            try Data("{ }".utf8).write(to: store.url, options: .atomic)
            #expect(notified.wait(timeout: .now() + 2) == .success)
            try FileManager.default.removeItem(at: store.url)
            #expect(notified.wait(timeout: .now() + 2) == .success)
        }
        #expect(notified.wait(timeout: .now() + .milliseconds(50)) == .timedOut)
        #expect(count.wrapped == 15)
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
