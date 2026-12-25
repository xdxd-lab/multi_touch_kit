import Darwin
import Foundation
import Testing
import MultiTouchKit
@testable import mtk_viewer

private final class QueueMarker: @unchecked Sendable {
    private let key = DispatchSpecificKey<Bool>()
    func install(on queue: DispatchQueue) { queue.setSpecific(key: key, value: true) }
    var isCurrent: Bool { DispatchQueue.getSpecific(key: key) == true }
}

private final class OrderedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ value: String) { lock.lock(); storage.append(value); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

private final class DisconnectObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var onSourceQueue = false
    private var devicesEmpty = false
    func record(onQueue: Bool, empty: Bool) {
        lock.lock(); calls += 1; onSourceQueue = onQueue; devicesEmpty = empty; lock.unlock()
    }
    var snapshot: (Int, Bool, Bool) {
        lock.lock(); defer { lock.unlock() }; return (calls, onSourceQueue, devicesEmpty)
    }
}

private final class TouchEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TouchFrame] = []
    func append(_ frame: TouchFrame) { lock.lock(); storage.append(frame); lock.unlock() }
    var all: [TouchFrame] { lock.lock(); defer { lock.unlock() }; return storage }
}

private final class ExitSignal: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var exited = false

    func markExited() {
        lock.lock()
        let signal = !exited
        exited = true
        lock.unlock()
        if signal { semaphore.signal() }
    }

    func wait(timeout: TimeInterval) -> Bool {
        lock.lock()
        let alreadyExited = exited
        lock.unlock()
        return alreadyExited || semaphore.wait(timeout: .now() + timeout) == .success
    }
}

private final class PortRead: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    func set(_ data: Data) { lock.lock(); value = data; lock.unlock() }
    var data: Data? { lock.lock(); defer { lock.unlock() }; return value }
}

private final class WriteResult: @unchecked Sendable {
    private let lock = NSLock()
    private var failure: Error?
    func set(_ error: Error?) { lock.lock(); failure = error; lock.unlock() }
    func throwIfFailed() throws { lock.lock(); let error = failure; lock.unlock(); if let error { throw error } }
}

/// Subprocess and pipe operations have fixed deadlines; timeout cleanup escalates terminate → SIGKILL and waits.
private final class LoopbackFixture: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let exit = ExitSignal()
    private var endpoint: URL?
    var url: URL { endpoint! }

    init(closeAfterHello: Bool = false, emptyHello: Bool = false, zeroZeroDevice: Bool = false) throws {
        let script = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Tests/MTKViewerTests/websocket_fixture.py")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", script.path]
            + (closeAfterHello ? ["--close-after-hello"] : [])
            + (emptyHello ? ["--empty-hello"] : [])
            + (zeroZeroDevice ? ["--zero-zero-device"] : [])
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [exit] _ in exit.markExited() }
        try process.run()

        let read = DispatchSemaphore(value: 0)
        let portData = PortRead()
        DispatchQueue.global().async { [output, portData] in
            portData.set(output.fileHandleForReading.availableData)
            read.signal()
        }
        guard read.wait(timeout: .now() + 3) == .success,
              let text = portData.data.flatMap({ String(data: $0, encoding: .utf8) }),
              let port = UInt16(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let url = URL(string: "ws://127.0.0.1:\(port)/") else {
            stop()
            throw POSIXError(.ETIMEDOUT)
        }
        self.endpoint = url
    }

    func send(_ command: String) throws {
        let completed = DispatchSemaphore(value: 0)
        let result = WriteResult()
        let data = Data("\(command)\n".utf8)
        DispatchQueue.global().async { [input] in
            do { try input.fileHandleForWriting.write(contentsOf: data); result.set(nil) }
            catch { result.set(error) }
            completed.signal()
        }
        guard completed.wait(timeout: .now() + 1) == .success else {
            stop()
            _ = completed.wait(timeout: .now() + 1)
            throw POSIXError(.ETIMEDOUT)
        }
        try result.throwIfFailed()
    }

    @discardableResult
    func waitForExit(timeout: TimeInterval) -> Bool {
        guard exit.wait(timeout: timeout) else { stop(); return false }
        return process.terminationStatus == 0
    }

    func stop() {
        guard process.isRunning else { return }
        try? input.fileHandleForWriting.close()
        if exit.wait(timeout: 0.5) { return }
        process.terminate()
        if exit.wait(timeout: 0.5) { return }
        _ = kill(process.processIdentifier, SIGKILL)
        _ = exit.wait(timeout: 1)
    }

    deinit { stop() }
}

// 每個案例會同步等待子程序的管線讀寫。避免多個等待者佔滿工作執行緒，
// 讓讀取已就緒埠號的工作也排到逾時。只限制這組測試，保留原有期限。
@Suite(.serialized) struct ServerTouchSourceDisconnectTests {
    private func frameMessage(phase: String) -> String {
        "{\"type\":\"frame\",\"device\":7,\"seq\":2,\"t\":2,\"touches\":[{\"id\":42,\"cid\":1,\"phase\":\"\(phase)\",\"x\":0.3,\"y\":0.5}]}"
    }

    @Test func orderlyDisconnectCancelsDeliveredTouchesClearsDevicesAndIgnoresLateFrames() throws {
        let fixture = try LoopbackFixture()
        defer { fixture.stop() }
        let source = try #require(ServerTouchSource.connect(to: fixture.url, timeout: 2))
        #expect(source.hasConnectionResources)
        let events = TouchEvents()
        let order = OrderedEvents()
        let observation = DisconnectObservation()
        let queueMarker = QueueMarker()
        queueMarker.install(on: source.queue)
        let received = DispatchSemaphore(value: 0)
        let notified = DispatchSemaphore(value: 0)
        source.frameHandler = { frame in
            events.append(frame)
            order.append("frame:" + frame.touches.map(\.phase.description).joined(separator: ","))
            received.signal()
        }
        source.disconnectHandler = {
            observation.record(onQueue: queueMarker.isCurrent, empty: source.connectedDevices.isEmpty)
            order.append("disconnect")
            notified.signal()
        }
        #expect(source.connectedDevices.count == 1)
        #expect(try source.withCurrentDevice(matching: source.connectedDevices[0]) { $0.id } == 7)
        try fixture.send("continue")
        #expect(received.wait(timeout: .now() + 2) == .success)
        source.queue.sync {
            source.handle("{\"type\":\"frame\",\"device\":7,\"seq\":2,\"t\":2,\"touches\":[{\"id\":42,\"cid\":1,\"phase\":\"moved\",\"x\":0.3,\"y\":0.5},{\"id\":43,\"cid\":2,\"phase\":\"ended\",\"x\":0.75,\"y\":0.5}]}")
        }
        #expect(received.wait(timeout: .now() + 1) == .success)
        try fixture.send("close")
        #expect(received.wait(timeout: .now() + 2) == .success)
        #expect(notified.wait(timeout: .now() + 1) == .success)
        source.queue.sync {} // 等 finishConnection 呼叫 handler 後清空 devices。
        #expect(order.all == ["frame:began,began", "frame:moved,ended", "frame:cancelled", "disconnect"])
        #expect(observation.snapshot.0 == 1)
        #expect(observation.snapshot.1)
        #expect(observation.snapshot.2)
        #expect(events.all.map { $0.touches.map(\.phase) } == [[.began, .began], [.moved, .ended], [.cancelled]])
        #expect(events.all.map { $0.touches.map(\.id) } == [[42, 43], [42, 43], [42]])
        #expect(events.all.map(\.sequence) == [1, 2, 3])
        #expect(source.connectedDevices.isEmpty)
        #expect(!source.hasConnectionResources)
        source.queue.sync { source.handle(frameMessage(phase: "moved")) }
        #expect(events.all.count == 3)
        source.stop()
        source.queue.sync {}
        #expect(observation.snapshot.0 == 1)
        #expect(fixture.waitForExit(timeout: 3))
    }

    @Test func observesDisconnectIfHelloWasReceivedBeforeObserverRegistration() throws {
        let fixture = try LoopbackFixture(closeAfterHello: true)
        defer { fixture.stop() }
        let source = try #require(ServerTouchSource.connect(to: fixture.url, timeout: 2))
        let deadline = DispatchTime.now() + .seconds(2)
        while source.hasConnectionResources && DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        #expect(!source.hasConnectionResources)
        #expect(source.startupState == .disconnectedAfterHello)
        source.queue.sync {}
        #expect(source.connectedDevices.isEmpty)

        let observation = DisconnectObservation()
        let marker = QueueMarker()
        marker.install(on: source.queue)
        let notified = DispatchSemaphore(value: 0)
        source.disconnectHandler = {
            observation.record(onQueue: marker.isCurrent, empty: source.connectedDevices.isEmpty)
            notified.signal()
        }
        #expect(notified.wait(timeout: .now() + 1) == .success)
        source.queue.sync {}
        #expect(observation.snapshot.0 == 1)
        #expect(observation.snapshot.1)
        #expect(observation.snapshot.2)
        source.disconnectHandler = { observation.record(onQueue: marker.isCurrent, empty: source.connectedDevices.isEmpty) }
        source.queue.sync {}
        #expect(observation.snapshot.0 == 1)
        source.stop()
        #expect(fixture.waitForExit(timeout: 3))
    }

    @Test func emptyHelloThenDisconnectStaysServerSelectedAndCannotResetCalibration() throws {
        let fixture = try LoopbackFixture(closeAfterHello: true, emptyHello: true)
        defer { fixture.stop() }
        let source = try #require(ServerTouchSource.connect(to: fixture.url, timeout: 2))
        let deadline = DispatchTime.now() + .seconds(2)
        while source.hasConnectionResources && DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        source.queue.sync {}

        #expect(source.startupState == .disconnectedAfterHello)
        #expect(source.connectedDevices.isEmpty)
        #expect(ViewerStartupPolicy.sourceChoice(simulate: false, explicitServer: false,
                                                  calibrationRequested: true,
                                                  serverState: source.startupState) == .server)
        #expect(ViewerStartupPolicy.calibrationDevice(sourceChoice: .server,
                                                       serverState: source.startupState,
                                                       devices: source.connectedDevices) == nil)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("calibration.json")
        let sentinel = Data("must-not-change".utf8)
        try sentinel.write(to: storeURL)
        let result = try source.withCurrentDevice(matching: SimulatedTouchSource.deviceInfo) { device in
            try TouchCalibrationStore(url: storeURL).remove(for: device)
        }
        #expect(result == nil)
        #expect(try Data(contentsOf: storeURL) == sentinel)
        #expect(fixture.waitForExit(timeout: 3))
    }

    @Test func connectedZeroZeroServerDeviceCannotTriggerCalibrationStoreReset() throws {
        let fixture = try LoopbackFixture(zeroZeroDevice: true)
        defer { fixture.stop() }
        let source = try #require(ServerTouchSource.connect(to: fixture.url, timeout: 2))
        #expect(source.startupState == .connected)
        #expect(source.connectedDevices.count == 1)
        #expect(source.connectedDevices[0].vendorID == 0 && source.connectedDevices[0].productID == 0)
        #expect(ViewerStartupPolicy.calibrationDevice(sourceChoice: .server, serverState: source.startupState,
                                                       devices: source.connectedDevices) == nil)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("calibration.json")
        let sentinel = Data("must-survive-zero-zero".utf8)
        try sentinel.write(to: storeURL)
        let result = try source.withCurrentDevice(matching: source.connectedDevices[0]) { device in
            try TouchCalibrationStore(url: storeURL).remove(for: device)
        }
        #expect(result == nil)
        #expect(try Data(contentsOf: storeURL) == sentinel)
        source.stop()
        fixture.stop()
        #expect(fixture.waitForExit(timeout: 3))
    }

    @Test func resetRejectsDeviceIdentityChangeBetweenSelectionAndStoreOperation() throws {
        let fixture = try LoopbackFixture()
        defer { fixture.stop() }
        let source = try #require(ServerTouchSource.connect(to: fixture.url, timeout: 2))
        let selectedA = try #require(source.connectedDevices.first)
        let deviceB = MultiTouchDeviceInfo(id: 8, vendorID: 0x1234, productID: 0x5678,
                                           manufacturer: "fixture", product: "panel B", serialNumber: "B",
                                           locationID: 2, maxContacts: 10, slotsPerReport: 10,
                                           physicalWidthMillimeters: nil, physicalHeightMillimeters: nil,
                                           hasScanTime: false, exclusive: false)
        source.queue.sync {
            source.handle("""
            {"type":"device","event":"removed","device":{"id":7,"vendorId":8746,"productId":1,"product":"panel A"}}
            """)
            source.handle("""
            {"type":"device","event":"added","device":{"id":8,"vendorId":4660,"productId":22136,"serial":"B","locationId":2,"product":"panel B"}}
            """)
        }
        #expect(source.connectedDevices.map(\.id) == [deviceB.id])
        #expect(source.connectedDevices.first?.serialNumber == deviceB.serialNumber)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TouchCalibrationStore(url: directory.appendingPathComponent("calibration.json"))
        func entry(_ info: MultiTouchDeviceInfo) -> TouchCalibrationStore.Entry {
            TouchCalibrationStore.Entry(device: .init(info), displayEDID: nil, displayName: nil,
                                        calibration: .identity, samples: [], errorBefore: 1, errorAfter: 0)
        }
        try store.save(entry(selectedA))
        try store.save(entry(deviceB))
        #expect(store.entries().count == 2)

        let result = try source.withCurrentDevice(matching: selectedA) { current in
            try store.remove(for: current)
        }
        #expect(result == nil)
        #expect(store.entries().count == 2)
        source.stop()
        fixture.stop()
        #expect(fixture.waitForExit(timeout: 3))
    }

    @Test func disconnectedStatusMessageIsExplicit() {
        #expect(ViewerStatusMessage.serverDisconnected == "連線中斷，請重新啟動 viewer")
    }

    @Test func doesNotSynthesizeForFramesNeverDeliveredToHandler() throws {
        let fixture = try LoopbackFixture()
        defer { fixture.stop() }
        let source = try #require(ServerTouchSource.connect(to: fixture.url, timeout: 2))
        source.queue.sync { source.handle(frameMessage(phase: "began")) }
        let events = TouchEvents()
        source.frameHandler = { frame in events.append(frame) }
        source.stop()
        #expect(events.all.isEmpty)
        #expect(source.connectedDevices.isEmpty)
        #expect(!source.hasConnectionResources)
        fixture.stop()
        #expect(fixture.waitForExit(timeout: 3))
    }

    @Test func explicitStopReleasesResourcesAndCancelsTouches() throws {
        let fixture = try LoopbackFixture()
        defer { fixture.stop() }
        let source = try #require(ServerTouchSource.connect(to: fixture.url, timeout: 2))
        let events = TouchEvents()
        let observation = DisconnectObservation()
        let marker = QueueMarker()
        marker.install(on: source.queue)
        let received = DispatchSemaphore(value: 0)
        source.frameHandler = { frame in events.append(frame); received.signal() }
        source.disconnectHandler = { observation.record(onQueue: marker.isCurrent, empty: source.connectedDevices.isEmpty) }
        try fixture.send("continue")
        #expect(received.wait(timeout: .now() + 2) == .success)
        source.stop()
        #expect(!source.hasConnectionResources)
        fixture.stop()
        #expect(fixture.waitForExit(timeout: 3))
        #expect(events.all.map { $0.touches.map(\.phase) } == [[.began, .began], [.cancelled, .cancelled]])
        #expect(events.all.map { $0.touches.map(\.id) } == [[42, 43], [42, 43]])
        #expect(source.connectedDevices.isEmpty)
        source.disconnectHandler = { observation.record(onQueue: marker.isCurrent, empty: source.connectedDevices.isEmpty) }
        source.queue.sync {}
        #expect(observation.snapshot.0 == 0)
        source.stop()
    }
}
