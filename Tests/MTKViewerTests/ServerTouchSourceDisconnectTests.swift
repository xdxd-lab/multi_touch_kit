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

private enum FixtureError: Error {
    case startup(String)
    case portTimeout
    case commandTimeout(String)
    case invalidPort
    case closedPipe
}

/// 直接等管線就緒。若把讀寫排到全域佇列，測試本身可能佔住執行緒，
/// 即使子程序已印出埠號，讀取工作仍會排到逾時。
private func waitForPipe(_ handle: FileHandle, event: Int32, until deadline: DispatchTime,
                         timeout: FixtureError) throws {
    var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(event), revents: 0)
    while true {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline.uptimeNanoseconds else { throw timeout }
        let milliseconds = (deadline.uptimeNanoseconds - now + 999_999) / 1_000_000
        let result = poll(&descriptor, 1, Int32(milliseconds))
        if result == 0 { throw timeout }
        if result < 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard descriptor.revents & descriptor.events != 0 else { throw FixtureError.closedPipe }
        return
    }
}

private final class LoopbackFixture: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let log: FileHandle
    private let exit = ExitSignal()
    private var endpoint: URL?
    var url: URL { endpoint! }

    init(closeAfterHello: Bool = false, emptyHello: Bool = false, zeroZeroDevice: Bool = false) throws {
        // 匿名暫存檔不會像管線一樣塞滿而阻塞埠號通知。初始化失敗時也由 FileHandle 回收。
        guard let temporary = tmpfile() else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { fclose(temporary) }
        let fd = dup(fileno(temporary))
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        log = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let script = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Tests/MTKViewerTests/websocket_fixture.py")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        // 只用標準函式庫，不載入本機的 site、.pth 或 sitecustomize。
        process.arguments = ["-S", "-B", script.path]
            + (closeAfterHello ? ["--close-after-hello"] : [])
            + (emptyHello ? ["--empty-hello"] : [])
            + (zeroZeroDevice ? ["--zero-zero-device"] : [])
        process.standardInput = input
        process.standardOutput = output
        process.standardError = log
        process.terminationHandler = { [exit] _ in exit.markExited() }

        let start = DispatchTime.now()
        var elapsedMS: UInt64 { (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000 }
        do {
            try process.run()
        } catch {
            throw FixtureError.startup("launch failed after \(elapsedMS) ms: \(error)")
        }

        // 啟動子程序後只給準備階段 10 秒。收到埠號後才開始計算 hello 的 2 秒。
        do {
            let port = try Self.readPort(from: output.fileHandleForReading, until: .now() + 10)
            guard let url = URL(string: "ws://127.0.0.1:\(port)/") else { throw FixtureError.invalidPort }
            endpoint = url
            if elapsedMS >= 3000 { print("Slow WebSocket fixture: ready in \(elapsedMS) ms, \(diagnostics)") }
        } catch {
            let elapsed = elapsedMS
            let running = process.isRunning
            stop()
            throw FixtureError.startup("\(error) after \(elapsed) ms, runningAtFailure=\(running), after cleanup: \(diagnostics)")
        }
    }

    private var diagnostics: String {
        let status = process.isRunning ? "running" :
            (process.terminationReason == .exit ? "exit" : "signal") + "=\(process.terminationStatus)"
        // 只讀尾端，保留 traceback 最後的原因。pread 不改動子程序仍可能使用的寫入位置。
        var bytes = [UInt8](repeating: 0, count: 4096)
        var info = stat()
        let fd = log.fileDescriptor
        guard fstat(fd, &info) == 0 else { return "\(status), stderr unavailable" }
        let count = pread(fd, &bytes, bytes.count, max(0, info.st_size - off_t(bytes.count)))
        guard count >= 0 else { return "\(status), stderr unreadable" }
        let message = count > 0 ? String(decoding: bytes.prefix(count), as: UTF8.self) : "<empty>"
        return "\(status), stderr=\(message)"
    }

    private static func readPort(from pipe: FileHandle, until deadline: DispatchTime) throws -> UInt16 {
        var digits = [UInt8]()
        // 最多五位數和換行。分段抵達時仍共用同一期限。
        while digits.count <= 5 {
            try waitForPipe(pipe, event: POLLIN, until: deadline, timeout: .portTimeout)
            guard let byte = try pipe.read(upToCount: 1)?.first else { throw FixtureError.closedPipe }
            if byte == 10 {
                guard let port = UInt16(String(decoding: digits, as: UTF8.self)), port != 0 else {
                    throw FixtureError.invalidPort
                }
                return port
            }
            digits.append(byte)
        }
        throw FixtureError.invalidPort
    }

    func send(_ command: String) throws {
        try Self.writeCommand(command, to: input.fileHandleForWriting)
    }

    private static func writeCommand(_ command: String, to pipe: FileHandle) throws {
        let deadline = DispatchTime.now() + 1
        let fd = pipe.fileDescriptor
        // poll 後子程序也可能退出。只設定這個描述符，避免阻塞或收到 SIGPIPE。
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let data = Data("\(command)\n".utf8)
        // 不超過 PIPE_BUF 的非阻塞寫入會整筆成功，或回報空間不足。
        precondition(data.count <= PIPE_BUF)
        while true {
            try waitForPipe(pipe, event: POLLOUT, until: deadline, timeout: .commandTimeout(command))
            let count = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if count == data.count { return }
            guard count < 0 else { throw POSIXError(.EIO) }
            if errno == EINTR || errno == EAGAIN { continue }
            if errno == EPIPE { throw FixtureError.closedPipe }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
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

    deinit {
        stop()
        if endpoint != nil && !process.isRunning && process.terminationStatus != 0 {
            print("WebSocket fixture stopped after announcing port: \(diagnostics)")
        }
    }
}

// 每個案例都會啟動子程序並等待 WebSocket 回呼，避免同時佔用多個測試執行緒。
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
