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

@Suite struct ServerTouchSourceDisconnectTests {
    private func launchFixture() throws -> (Process, Pipe, URL) {
        let fixture = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Tests/MTKViewerTests/websocket_fixture.py")
        let process = Process()
        let stdin = Pipe(), stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", fixture.path]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        let line = stdout.fileHandleForReading.availableData
        guard let portText = String(data: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let port = UInt16(portText), let url = URL(string: "ws://127.0.0.1:\(port)/") else {
            throw POSIXError(.EIO)
        }
        return (process, stdin, url)
    }

    private func frameMessage(phase: String) -> String {
        "{\"type\":\"frame\",\"device\":7,\"seq\":2,\"t\":2,\"touches\":[{\"id\":42,\"cid\":1,\"phase\":\"\(phase)\",\"x\":0.3,\"y\":0.5}]}"
    }

    @Test func orderlyDisconnectCancelsDeliveredTouchesClearsDevicesAndIgnoresLateFrames() throws {
        let (fixture, input, url) = try launchFixture()
        defer { if fixture.isRunning { fixture.terminate() } }
        let source = try #require(ServerTouchSource.connect(to: url, timeout: 2))
        let events = TouchEvents()
        let received = DispatchSemaphore(value: 0)
        source.frameHandler = { frame in events.append(frame); received.signal() }
        #expect(source.connectedDevices.count == 1)
        input.fileHandleForWriting.write(Data("continue\n".utf8))
        #expect(received.wait(timeout: .now() + 2) == .success)
        source.queue.sync {
            source.handle("{\"type\":\"frame\",\"device\":7,\"seq\":2,\"t\":2,\"touches\":[{\"id\":42,\"cid\":1,\"phase\":\"moved\",\"x\":0.3,\"y\":0.5},{\"id\":43,\"cid\":2,\"phase\":\"ended\",\"x\":0.75,\"y\":0.5}]}")
        }
        #expect(received.wait(timeout: .now() + 1) == .success)
        input.fileHandleForWriting.write(Data("close\n".utf8))
        #expect(received.wait(timeout: .now() + 2) == .success)
        #expect(events.all.map { $0.touches.map(\.phase) } == [[.began, .began], [.moved, .ended], [.cancelled]])
        #expect(events.all.map { $0.touches.map(\.id) } == [[42, 43], [42, 43], [42]])
        #expect(events.all.map(\.sequence) == [1, 2, 3])
        #expect(source.connectedDevices.isEmpty)
        source.queue.sync { source.handle(frameMessage(phase: "moved")) }
        #expect(events.all.count == 3)
        source.stop()
        fixture.waitUntilExit()
    }

    @Test func doesNotSynthesizeForFramesNeverDeliveredToHandler() throws {
        let (fixture, _, url) = try launchFixture()
        defer { if fixture.isRunning { fixture.terminate() } }
        let source = try #require(ServerTouchSource.connect(to: url, timeout: 2))
        source.queue.sync { source.handle(frameMessage(phase: "began")) }
        let events = TouchEvents()
        source.frameHandler = { frame in events.append(frame) }
        source.stop()
        #expect(events.all.isEmpty)
        #expect(source.connectedDevices.isEmpty)
    }

    @Test func manualStopRacingTransportFailureCancelsOnlyOnce() throws {
        let (fixture, input, url) = try launchFixture()
        defer { if fixture.isRunning { fixture.terminate() } }
        let source = try #require(ServerTouchSource.connect(to: url, timeout: 2))
        let events = TouchEvents()
        let received = DispatchSemaphore(value: 0)
        source.frameHandler = { frame in events.append(frame); received.signal() }
        input.fileHandleForWriting.write(Data("continue\n".utf8))
        #expect(received.wait(timeout: .now() + 2) == .success)
        source.stop()
        input.fileHandleForWriting.write(Data("close\n".utf8))
        fixture.waitUntilExit()
        Thread.sleep(forTimeInterval: 0.2)
        #expect(events.all.map { $0.touches.map(\.phase) } == [[.began, .began], [.cancelled, .cancelled]])
        #expect(events.all.map { $0.touches.map(\.id) } == [[42, 43], [42, 43]])
        #expect(source.connectedDevices.isEmpty)
        source.stop()
    }
}
