import Foundation
import Testing
import MultiTouchKit
@testable import mtk_viewer

@Suite struct ViewerStartupPolicyTests {
    private func serverDevice(vendorID: Int = 0x222A, productID: Int = 1) -> MultiTouchDeviceInfo {
        MultiTouchDeviceInfo(id: 7, vendorID: vendorID, productID: productID,
                             manufacturer: "fixture", product: "panel", serialNumber: "",
                             locationID: 1, maxContacts: 10, slotsPerReport: 10,
                             physicalWidthMillimeters: nil, physicalHeightMillimeters: nil,
                             hasScanTime: false, exclusive: false, isCalibrated: false)
    }

    @Test func autoCalibrationKeepsServerAfterHelloThenDisconnectInsteadOfOpeningHID() {
        let state = ViewerStartupPolicy.ServerState.disconnectedAfterHello
        #expect(ViewerStartupPolicy.sourceChoice(simulate: false, explicitServer: false,
                                                  calibrationRequested: true, serverState: state) == .server)
        #expect(ViewerStartupPolicy.calibrationDevice(simulate: false, serverState: state, devices: []) == nil)
    }

    @Test func emptyHelloIsNotPromotedToSimulatedDeviceAndResetDoesNoStoreOperation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("calibration.json")
        let sentinel = Data("keep-this-file".utf8)
        try sentinel.write(to: storeURL)

        let state = ViewerStartupPolicy.ServerState.connected
        #expect(ViewerStartupPolicy.sourceChoice(simulate: false, explicitServer: true,
                                                  calibrationRequested: true, serverState: state) == .server)
        let device = ViewerStartupPolicy.calibrationDevice(simulate: false, serverState: state, devices: [])
        #expect(device == nil)
        if let device {
            _ = try TouchCalibrationStore(url: storeURL).remove(for: device)
        }
        #expect(try Data(contentsOf: storeURL) == sentinel)
    }

    @Test func calibrationResetUsesRealServerDeviceAndExplicitSimulationOnly() {
        let device = serverDevice()
        let zeroZero = SimulatedTouchSource.deviceInfo
        #expect(ViewerStartupPolicy.calibrationDevice(simulate: false, serverState: .connected,
                                                       devices: [device]) == device)
        #expect(ViewerStartupPolicy.calibrationDevice(simulate: false, serverState: .connected,
                                                       devices: [zeroZero]) == nil)
        #expect(ViewerStartupPolicy.calibrationDevice(simulate: true, serverState: .unavailable,
                                                       devices: []) == SimulatedTouchSource.deviceInfo)
        #expect(ViewerStartupPolicy.calibrationDevice(simulate: false, serverState: .disconnectedAfterHello,
                                                       devices: []) == nil)
    }

    @Test func explicitServerFailureDoesNotFallBackButAutomaticNoHelloCanStillUseHID() {
        #expect(ViewerStartupPolicy.sourceChoice(simulate: false, explicitServer: true,
                                                  calibrationRequested: false, serverState: .unavailable) == .failExplicitServer)
        #expect(ViewerStartupPolicy.sourceChoice(simulate: false, explicitServer: false,
                                                  calibrationRequested: true, serverState: .unavailable) == .directHID)
    }
}
