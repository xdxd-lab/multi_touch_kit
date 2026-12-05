import Darwin
import Foundation
import Testing
@testable import MultiTouchKit
@testable import mtk_server

private final class LoopbackReceiver {
    private let fd: Int32
    let port: UInt16

    private static func withAddress<T>(_ address: inout sockaddr_in, _ body: (UnsafeMutablePointer<sockaddr>) -> T) -> T {
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
        }
    }

    init() throws {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var ready = false
        defer { if !ready { close(fd) } }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var address = sockaddr_in(sin_len: UInt8(length), sin_family: sa_family_t(AF_INET), sin_port: 0,
                                  sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        guard Self.withAddress(&address, { bind(fd, $0, length) }) == 0,
              Self.withAddress(&address, { getsockname(fd, $0, &length) }) == 0 else { throw POSIXError(.EIO) }
        self.fd = fd
        port = UInt16(bigEndian: address.sin_port)
        ready = true
    }

    deinit { close(fd) }

    func receive(timeoutMS: Int32 = 1_000) throws -> Data? {
        var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let result = poll(&pollFD, 1, timeoutMS)
        if result == 0 { return nil }
        guard result > 0, pollFD.revents & Int16(POLLIN) != 0 else { throw POSIXError(.EIO) }
        var bytes = [UInt8](repeating: 0, count: 4096)
        let n = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        guard n > 0 else { throw POSIXError(.EIO) }
        return Data(bytes.prefix(n))
    }
}

@Suite struct TUIOSnapshotTests {
    @Test func serverSourceNameUsesHostAndFallsBackSafely() {
        #expect(serverTUIOSource(hostname: "studio.local") == "MultiTouchKit@studio.local")
        #expect(serverTUIOSource(hostname: nil) == "MultiTouchKit@localhost")
        #expect(serverTUIOSource(hostname: "  ") == "MultiTouchKit@localhost")
    }

    private let address = "/tuio/2Dcur"
    private let interval: DispatchTimeInterval = .milliseconds(100)

    private func touch(_ id: UInt64, _ phase: TouchPhase, x: Double, y: Double) -> Touch {
        Touch(id: id, contactID: 1, phase: phase, x: x, y: y, rawX: 0, rawY: 0)
    }

    private func frame(_ touches: [Touch], deviceID: Int = 1, time: UInt64 = MultiTouchClock.now()) -> TouchFrame {
        TouchFrame(deviceID: deviceID, sequence: 1, timestamp: time, scanTime: nil, touches: touches)
    }

    private func set(_ touch: Touch, vx: Float = 0, vy: Float = 0) -> Data {
        OSC.message(address, [.string("set"), .int(Int32(touch.id)), .float(Float(touch.x)), .float(Float(touch.y)),
                              .float(vx), .float(vy), .float(0)])
    }

    private func packet(_ sequence: Int32, alive: [Int32], sets: [Data] = []) -> Data {
        OSC.bundle([
            OSC.message(address, [.string("source"), .string("test@loopback")]),
            OSC.message(address, [.string("alive")] + alive.map(OSC.Argument.int)),
        ] + sets + [OSC.message(address, [.string("fseq"), .int(sequence)])])
    }

    @Test func recoversLostBeganWithoutAnotherFrame() throws {
        let receiver = try LoopbackReceiver()
        let queue = DispatchQueue(label: "test.tuio.snapshot")
        let fanout = OutputFanout(tuioSource: "test@loopback")
        let sender = try #require(UDPSender(host: "127.0.0.1", port: receiver.port))
        let first = touch(7, .began, x: 0.25, y: 0.5)
        queue.sync {
            fanout.tuioSender = sender
            fanout.send(frame([first]))
            fanout.startTUIOSnapshots(on: queue, interval: interval)
        }
        defer { queue.sync { fanout.stopTUIOSnapshots() } }

        // Consume and discard the initial datagram as a receiver that missed it would.
        let firstPacket = try receiver.receive()
        try #require(firstPacket == packet(1, alive: [7], sets: [set(first)]))
        let next = try receiver.receive()
        try #require(next != nil, "Expected a snapshot without another touch frame")
        #expect(next == packet(2, alive: [7], sets: [set(first)]))
    }

    @Test func includesAllFingersAcrossDevices() throws {
        let receiver = try LoopbackReceiver()
        let queue = DispatchQueue(label: "test.tuio.devices")
        let fanout = OutputFanout(tuioSource: "test@loopback")
        let sender = try #require(UDPSender(host: "127.0.0.1", port: receiver.port))
        let a = touch(1, .began, x: 0.125, y: 0.25)
        let b = touch(2, .began, x: 0.25, y: 0.5)
        let c = touch(3, .began, x: 0.5, y: 0.75)
        var stationary = a
        stationary.phase = .stationary

        queue.sync {
            fanout.tuioSender = sender
            fanout.send(frame([b, a]))
            fanout.send(frame([c], deviceID: 2))
            fanout.send(frame([stationary]))
            fanout.startTUIOSnapshots(on: queue, interval: interval)
        }
        defer { queue.sync { fanout.stopTUIOSnapshots() } }

        for i in 1...3 {
            let datagram = try receiver.receive()
            try #require(datagram != nil, "Missing source datagram \(i)")
        }
        let snapshot = try receiver.receive()
        #expect(snapshot == packet(4, alive: [1, 2, 3], sets: [set(a), set(b), set(c)]))
    }

    @Test func repeatsEmptyAliveAndStopsTimer() throws {
        let receiver = try LoopbackReceiver()
        let queue = DispatchQueue(label: "test.tuio.stop")
        let fanout = OutputFanout(tuioSource: "test@loopback")
        let sender = try #require(UDPSender(host: "127.0.0.1", port: receiver.port))
        let began = touch(1, .began, x: 0.25, y: 0.5)
        let ended = touch(1, .ended, x: 0.25, y: 0.5)
        queue.sync {
            fanout.tuioSender = sender
            fanout.send(frame([began]))
            fanout.send(frame([ended]))
            fanout.startTUIOSnapshots(on: queue, interval: interval)
        }
        defer { queue.sync { fanout.stopTUIOSnapshots() } }

        let initial = try receiver.receive()
        try #require(initial == packet(1, alive: [1], sets: [set(began)]))
        // Ignore the release datagram and require periodic empty snapshots to convey the release.
        let release = try receiver.receive()
        try #require(release == packet(2, alive: []))
        let first = try receiver.receive()
        let second = try receiver.receive()
        #expect(first == packet(3, alive: []))
        #expect(second == packet(4, alive: []))

        queue.sync { fanout.stopTUIOSnapshots() }
        while try receiver.receive(timeoutMS: 0) != nil {}
        let afterStop = try receiver.receive(timeoutMS: 350)
        #expect(afterStop == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MTK_BENCH_IDLE_TUIO"] == "1"))
    func idleOutputBaseline() throws {
        // No input source, devices, permission watcher or frames. Observe the production fanout only.
        func cpuMicros() throws -> Int64 {
            var usage = rusage()
            guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw POSIXError(.EIO) }
            return (Int64(usage.ru_utime.tv_sec) + Int64(usage.ru_stime.tv_sec)) * 1_000_000
                + Int64(usage.ru_utime.tv_usec) + Int64(usage.ru_stime.tv_usec)
        }

        for enabled in [false, true, true, false, false, true] {
            let receiver = try LoopbackReceiver()
            let queue = DispatchQueue(label: "bench.tuio.idle")
            let fanout = OutputFanout(tuioSource: "test@loopback")
            let options = enabled ? ServerOptions.parse(["--tuio", "127.0.0.1:\(receiver.port)"])
                                  : ServerOptions.parse(["--no-tuio"])
            if let target = options.tuioTarget {
                let address = try #require(UDPSender.parse(target))
                let sender = try #require(UDPSender(host: address.host, port: address.port))
                fanout.tuioSender = sender
            }
            queue.sync { fanout.startTUIOSnapshots(on: queue) }
            defer { queue.sync { fanout.stopTUIOSnapshots() } }
            let start = MultiTouchClock.now()
            let cpuStart = try cpuMicros()
            Thread.sleep(forTimeInterval: 4.25)
            let elapsed = Double(MultiTouchClock.now() - start) / 1e9
            let cpu = try cpuMicros() - cpuStart
            queue.sync { fanout.stopTUIOSnapshots() }

            var count: Int32 = 0
            var payloadBytes = 0
            while let datagram = try receiver.receive(timeoutMS: 0) {
                count += 1
                try #require(count <= 8, "Unexpected idle packet frequency")
                #expect(datagram == packet(count, alive: []))
                payloadBytes += datagram.count
            }
            #expect(enabled ? count >= 3 : count == 0)
            print("IDLE_TUIO enabled=\(enabled) seconds=\(elapsed) process_cpu_us=\(cpu) packets=\(count) udp_payload_bytes=\(payloadBytes)")
        }
    }

    @Test func snapshotVelocityDoesNotChangeFrameSamples() {
        var encoder = TUIOEncoder(source: "test@loopback")
        var bytes: [UInt8] = []
        let began = touch(1, .began, x: 0.25, y: 0.5)
        let moved = touch(1, .moved, x: 0.375, y: 0.5)
        let stationary = touch(1, .stationary, x: 0.375, y: 0.5)
        let movedAgain = touch(1, .moved, x: 0.625, y: 0.375)

        encoder.encode(alive: [began], updated: [began], onlyChanged: true, timestamp: 1_000_000_000, into: &bytes)
        encoder.encode(alive: [moved], updated: [moved], onlyChanged: true, timestamp: 1_125_000_000, into: &bytes)
        #expect(Data(bytes) == packet(2, alive: [1], sets: [set(moved, vx: 1)]))
        encoder.encodeSnapshot(alive: [moved], timestamp: 1_150_000_000, into: &bytes)
        #expect(Data(bytes) == packet(3, alive: [1], sets: [set(moved, vx: 1)]))
        encoder.encodeSnapshot(alive: [moved], timestamp: 1_230_000_000, into: &bytes)
        #expect(Data(bytes) == packet(4, alive: [1], sets: [set(moved)]))
        encoder.encode(alive: [stationary], updated: [stationary], onlyChanged: true, timestamp: 1_250_000_000, into: &bytes)
        #expect(Data(bytes) == packet(5, alive: [1]))
        encoder.encodeSnapshot(alive: [stationary], timestamp: 1_260_000_000, into: &bytes)
        #expect(Data(bytes) == packet(6, alive: [1], sets: [set(stationary)]))
        encoder.encode(alive: [movedAgain], updated: [movedAgain], onlyChanged: true, timestamp: 1_375_000_000, into: &bytes)
        #expect(Data(bytes) == packet(7, alive: [1], sets: [set(movedAgain, vx: 2, vy: -1)]))
    }

    @Test func recentlyStoppedFingerHasZeroSnapshotVelocity() {
        var encoder = TUIOEncoder(source: "test@loopback")
        var bytes: [UInt8] = []
        let began = touch(1, .began, x: 0.25, y: 0.5)
        let moved = touch(1, .moved, x: 0.375, y: 0.5)
        let stationary = touch(1, .stationary, x: 0.375, y: 0.5)
        encoder.encode(alive: [began], updated: [began], onlyChanged: true, timestamp: 1_000_000_000, into: &bytes)
        encoder.encode(alive: [moved], updated: [moved], onlyChanged: true, timestamp: 1_125_000_000, into: &bytes)
        encoder.encode(alive: [stationary], updated: [stationary], onlyChanged: true, timestamp: 1_150_000_000, into: &bytes)
        encoder.encodeSnapshot(alive: [stationary], timestamp: 1_175_000_000, into: &bytes)
        #expect(Data(bytes) == packet(4, alive: [1], sets: [set(stationary)]))
    }

    @Test func stationaryFrameRefreshesVelocityBaselineWithoutSet() {
        var encoder = TUIOEncoder(source: "test@loopback")
        var bytes: [UInt8] = []
        let began = touch(1, .began, x: 0.2, y: 0.3)
        let moved = touch(1, .moved, x: 0.3, y: 0.5)
        let stationary = touch(1, .stationary, x: 0.3, y: 0.5)
        let movedAgain = touch(1, .moved, x: 0.4, y: 0.4)

        encoder.encode(alive: [began], updated: [began], onlyChanged: true, timestamp: 1_000_000_000, into: &bytes)
        encoder.encode(alive: [moved], updated: [moved], onlyChanged: true, timestamp: 1_100_000_000, into: &bytes)
        encoder.encode(alive: [stationary], updated: [stationary], onlyChanged: true, timestamp: 3_000_000_000, into: &bytes)
        #expect(Data(bytes) == packet(3, alive: [1]))
        encoder.encode(alive: [movedAgain], updated: [movedAgain], onlyChanged: true, timestamp: 3_100_000_000, into: &bytes)
        #expect(Data(bytes) == packet(4, alive: [1], sets: [set(movedAgain, vx: 1, vy: -1)]))
    }

    @Test func nonmonotonicStationaryTimestampDoesNotReplaceVelocityBaseline() {
        var encoder = TUIOEncoder(source: "test@loopback")
        var bytes: [UInt8] = []
        let began = touch(1, .began, x: 0.2, y: 0.3)
        let staleStationary = touch(1, .stationary, x: 0.2, y: 0.3)
        let moved = touch(1, .moved, x: 0.3, y: 0.4)
        let outOfOrderMove = touch(1, .moved, x: 0.9, y: 0.9)
        let laterMove = touch(1, .moved, x: 0.4, y: 0.5)

        encoder.encode(alive: [began], updated: [began], onlyChanged: true, timestamp: 1_000_000_000, into: &bytes)
        encoder.encode(alive: [staleStationary], updated: [staleStationary], onlyChanged: true, timestamp: 900_000_000, into: &bytes)
        #expect(Data(bytes) == packet(2, alive: [1]))
        encoder.encode(alive: [moved], updated: [moved], onlyChanged: true, timestamp: 1_100_000_000, into: &bytes)
        #expect(Data(bytes) == packet(3, alive: [1], sets: [set(moved, vx: 1, vy: 1)]))
        encoder.encode(alive: [outOfOrderMove], updated: [outOfOrderMove], onlyChanged: true, timestamp: 1_050_000_000, into: &bytes)
        #expect(Data(bytes) == packet(4, alive: [1], sets: [set(outOfOrderMove)]))
        encoder.encode(alive: [laterMove], updated: [laterMove], onlyChanged: true, timestamp: 1_200_000_000, into: &bytes)
        #expect(Data(bytes) == packet(5, alive: [1], sets: [set(laterMove, vx: 1, vy: 1)]))
    }

    @Test func stationaryVelocityBaselinesArePerTouchAndEndedIDsAreRemoved() {
        var encoder = TUIOEncoder(source: "test@loopback")
        var bytes: [UInt8] = []
        let first = touch(1, .began, x: 0.1, y: 0.2)
        let second = touch(2, .began, x: 0.6, y: 0.7)
        let firstMoved = touch(1, .moved, x: 0.2, y: 0.2)
        let secondMoved = touch(2, .moved, x: 0.6, y: 0.8)
        let firstStationary = touch(1, .stationary, x: 0.2, y: 0.2)
        let secondStationary = touch(2, .stationary, x: 0.6, y: 0.8)
        let firstAgain = touch(1, .moved, x: 0.3, y: 0.1)
        let secondEnded = touch(2, .ended, x: 0.6, y: 0.8)
        let secondReused = touch(2, .began, x: 0.1, y: 0.1)

        encoder.encode(alive: [first, second], updated: [first, second], onlyChanged: true, timestamp: 1_000_000_000, into: &bytes)
        encoder.encode(alive: [firstMoved, secondMoved], updated: [firstMoved, secondMoved], onlyChanged: true, timestamp: 1_100_000_000, into: &bytes)
        encoder.encode(alive: [firstStationary, secondStationary], updated: [firstStationary, secondStationary], onlyChanged: true, timestamp: 3_000_000_000, into: &bytes)
        #expect(Data(bytes) == packet(3, alive: [1, 2]))
        encoder.encode(alive: [firstAgain], updated: [firstAgain, secondEnded], onlyChanged: true, timestamp: 3_100_000_000, into: &bytes)
        #expect(Data(bytes) == packet(4, alive: [1], sets: [set(firstAgain, vx: 1, vy: -1)]))
        encoder.encode(alive: [firstAgain, secondReused], updated: [touch(1, .stationary, x: 0.3, y: 0.1), secondReused], onlyChanged: true, timestamp: 3_200_000_000, into: &bytes)
        #expect(Data(bytes) == packet(5, alive: [1, 2], sets: [set(secondReused)]))
    }
}
