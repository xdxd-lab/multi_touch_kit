import Foundation
import Testing
import MultiTouchKit
@testable import mtk_viewer

@Suite struct CalibrationSessionTests {
    private func device(id: Int, vendorID: Int, productID: Int, serial: String = "") -> MultiTouchDeviceInfo {
        MultiTouchDeviceInfo(id: id, vendorID: vendorID, productID: productID,
                             manufacturer: "fixture", product: "panel-\(id)", serialNumber: serial,
                             locationID: id, maxContacts: 10, slotsPerReport: 10,
                             physicalWidthMillimeters: nil, physicalHeightMillimeters: nil,
                             hasScanTime: false, exclusive: false)
    }

    private func tap(_ session: inout CalibrationSession, deviceID: Int, touchID: UInt64,
                     x: Double, y: Double, timestamp: UInt64) {
        let began = Touch(id: touchID, contactID: 1, phase: .began, x: x, y: y, rawX: 0, rawY: 0)
        _ = session.process(TouchFrame(deviceID: deviceID, sequence: 1, timestamp: timestamp,
                                       scanTime: nil, touches: [began]))
        let ended = Touch(id: touchID, contactID: 1, phase: .ended, x: x, y: y, rawX: 0, rawY: 0)
        _ = session.process(TouchFrame(deviceID: deviceID, sequence: 2,
                                       timestamp: timestamp + 100_000_000, scanTime: nil, touches: [ended]))
    }

    private func temporaryStore() throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appendingPathComponent("calibration.json"))
    }

    @Test func ignoresOtherDeviceFramesAndSavesSelectedDeviceFit() throws {
        let deviceA = device(id: 11, vendorID: 0x222A, productID: 1, serial: "A")
        let deviceB = device(id: 22, vendorID: 0x1234, productID: 2, serial: "B")
        var session = CalibrationSession(device: deviceA, display: nil)

        let targets = TouchCalibrationCollector.standardTargets
        for (index, targetIndex) in [0, 1, 3].enumerated() {
            let target = targets[targetIndex]
            tap(&session, deviceID: deviceB.id, touchID: UInt64(index + 1),
                x: target.x, y: target.y, timestamp: UInt64(index) * 200_000_000)
        }
        #expect(session.collector.samples.isEmpty)
        #expect(session.fit == nil)

        for (index, targetIndex) in [0, 1, 3].enumerated() {
            let target = targets[targetIndex]
            tap(&session, deviceID: deviceA.id, touchID: UInt64(index + 10),
                x: target.x, y: target.y, timestamp: UInt64(index + 10) * 200_000_000)
        }
        let savedFit = try #require(session.fit)
        #expect(savedFit.problem == nil)
        #expect(session.collector.samples.count == 3)
        let samplesBeforeB = session.collector.samples
        tap(&session, deviceID: deviceB.id, touchID: 99, x: 0.9, y: 0.9, timestamp: 9_000_000_000)
        #expect(session.collector.samples == samplesBeforeB)
        #expect(session.fit == savedFit)

        let (directory, storeURL) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TouchCalibrationStore(url: storeURL)
        let result = try session.save(writeIfCurrent: { entry in
            try store.save(entry)
            return true
        })
        guard case .saved = result else {
            Issue.record("Expected a valid A calibration to save, got \(result)")
            return
        }
        let entry = try #require(store.entries().first)
        #expect(entry.device.vendorID == deviceA.vendorID)
        #expect(entry.device.productID == deviceA.productID)
        #expect(entry.device.serialNumber == deviceA.serialNumber)
        #expect(entry.samples.count == 3)
    }

    @Test func invalidatedSessionAndFailedLiveRecheckNeverCallWriter() throws {
        let deviceA = device(id: 11, vendorID: 0x222A, productID: 1, serial: "A")
        var removedSession = CalibrationSession(device: deviceA, display: nil)
        let targets = TouchCalibrationCollector.standardTargets
        for (index, targetIndex) in [0, 1, 3].enumerated() {
            let target = targets[targetIndex]
            tap(&removedSession, deviceID: deviceA.id, touchID: UInt64(index + 1),
                x: target.x, y: target.y, timestamp: UInt64(index) * 200_000_000)
        }
        #expect(removedSession.fit?.problem == nil)
        removedSession.deviceWasRemoved(deviceA)

        let (directory, storeURL) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TouchCalibrationStore(url: storeURL)
        var writes = 0
        let writeIfCurrent: (TouchCalibrationStore.Entry) throws -> Bool = { entry in
            writes += 1
            try store.save(entry)
            return true
        }
        let removedResult = try removedSession.save(writeIfCurrent: writeIfCurrent)
        guard case .invalidated = removedResult else {
            Issue.record("Removed session unexpectedly permitted a save")
            return
        }
        #expect(writes == 0)

        var serverFailedSession = CalibrationSession(device: deviceA, display: nil)
        for (index, targetIndex) in [0, 1, 3].enumerated() {
            let target = targets[targetIndex]
            tap(&serverFailedSession, deviceID: deviceA.id, touchID: UInt64(index + 10),
                x: target.x, y: target.y, timestamp: UInt64(index + 10) * 200_000_000)
        }
        #expect(serverFailedSession.fit?.problem == nil)
        serverFailedSession.invalidate("server connection failed")
        let serverFailureResult = try serverFailedSession.save(writeIfCurrent: writeIfCurrent)
        guard case .invalidated = serverFailureResult else {
            Issue.record("Server-failed session unexpectedly permitted a save")
            return
        }
        #expect(writes == 0)

        var staleSession = CalibrationSession(device: deviceA, display: nil)
        for (index, targetIndex) in [0, 1, 3].enumerated() {
            let target = targets[targetIndex]
            tap(&staleSession, deviceID: deviceA.id, touchID: UInt64(index + 20),
                x: target.x, y: target.y, timestamp: UInt64(index + 20) * 200_000_000)
        }
        #expect(staleSession.fit?.problem == nil)
        let staleResult = try staleSession.save(writeIfCurrent: { _ in false })
        guard case .invalidated = staleResult else {
            Issue.record("A failed live-device check unexpectedly permitted a save")
            return
        }
        #expect(!staleSession.isValid)
        #expect(store.entries().isEmpty)
    }

    @Test func deviceListReplacementInvalidatesSessionAndPreventsAStoreWrite() throws {
        let deviceA = device(id: 11, vendorID: 0x222A, productID: 1, serial: "A")
        let deviceB = device(id: 22, vendorID: 0x1234, productID: 2, serial: "B")
        var session = CalibrationSession(device: deviceA, display: nil)
        for (index, targetIndex) in [0, 1, 3].enumerated() {
            let target = TouchCalibrationCollector.standardTargets[targetIndex]
            tap(&session, deviceID: deviceA.id, touchID: UInt64(index + 1),
                x: target.x, y: target.y, timestamp: UInt64(index) * 200_000_000)
        }
        #expect(session.fit?.problem == nil)
        session.reconcileDevices([deviceB])
        #expect(!session.isValid)
        #expect(session.invalidationReason != nil)

        let (directory, storeURL) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TouchCalibrationStore(url: storeURL)
        let result = try session.save(writeIfCurrent: { try store.save($0); return true })
        guard case .invalidated = result else {
            Issue.record("A-to-B device replacement unexpectedly permitted a save")
            return
        }
        #expect(store.entries().isEmpty)
    }
}
