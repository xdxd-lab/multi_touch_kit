import Darwin
import Foundation
import Testing
import MultiTouchKit
@testable import mtk_viewer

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

    init() throws {
        let script = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Tests/MTKViewerTests/websocket_fixture.py")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", script.path]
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

@Suite struct ServerTouchSourceDisconnectTests {
    private func frameMessage(phase: String) -> String {
        "{\"type\":\"frame\",\"device\":7,\"seq\":2,\"t\":2,\"touches\":[{\"id\":42,\"cid\":1,\"phase\":\"\(phase)\",\"x\":0.3,\"y\":0.5}]}"
    }

    @Test func orderlyDisconnectCancelsDeliveredTouchesClearsDevicesAndIgnoresLateFrames() throws {
        let fixture = try LoopbackFixture()
        defer { fixture.stop() }
        let source = try #require(ServerTouchSource.connect(to: fixture.url, timeout: 2))
        #expect(source.hasConnectionResources)
        let events = TouchEvents()
        let received = DispatchSemaphore(value: 0)
        source.frameHandler = { frame in events.append(frame); received.signal() }
        #expect(source.connectedDevices.count == 1)
        try fixture.send("continue")
        #expect(received.wait(timeout: .now() + 2) == .success)
        source.queue.sync {
            source.handle("{\"type\":\"frame\",\"device\":7,\"seq\":2,\"t\":2,\"touches\":[{\"id\":42,\"cid\":1,\"phase\":\"moved\",\"x\":0.3,\"y\":0.5},{\"id\":43,\"cid\":2,\"phase\":\"ended\",\"x\":0.75,\"y\":0.5}]}")
        }
        #expect(received.wait(timeout: .now() + 1) == .success)
        try fixture.send("close")
        #expect(received.wait(timeout: .now() + 2) == .success)
        source.queue.sync {} // 等 finishConnection 呼叫 handler 後清空 devices。
        #expect(events.all.map { $0.touches.map(\.phase) } == [[.began, .began], [.moved, .ended], [.cancelled]])
        #expect(events.all.map { $0.touches.map(\.id) } == [[42, 43], [42, 43], [42]])
        #expect(events.all.map(\.sequence) == [1, 2, 3])
        #expect(source.connectedDevices.isEmpty)
        #expect(!source.hasConnectionResources)
        source.queue.sync { source.handle(frameMessage(phase: "moved")) }
        #expect(events.all.count == 3)
        source.stop()
        #expect(fixture.waitForExit(timeout: 3))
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
        let received = DispatchSemaphore(value: 0)
        source.frameHandler = { frame in events.append(frame); received.signal() }
        try fixture.send("continue")
        #expect(received.wait(timeout: .now() + 2) == .success)
        source.stop()
        #expect(!source.hasConnectionResources)
        fixture.stop()
        #expect(fixture.waitForExit(timeout: 3))
        #expect(events.all.map { $0.touches.map(\.phase) } == [[.began, .began], [.cancelled, .cancelled]])
        #expect(events.all.map { $0.touches.map(\.id) } == [[42, 43], [42, 43]])
        #expect(source.connectedDevices.isEmpty)
        source.stop()
    }
}
