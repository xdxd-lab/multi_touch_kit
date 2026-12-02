import MultiTouchKit

/// Device-bound calibration state independent of AppKit and persistence.
struct CalibrationSession {
    enum SaveResult {
        case saved(errorBefore: Double, errorAfter: Double)
        case notReady
        case invalidFit(String)
        case invalidated(String)
    }

    let device: MultiTouchDeviceInfo
    let displayEDID: String?
    let displayName: String?
    private(set) var collector: TouchCalibrationCollector
    private(set) var fit: TouchCalibration.Fit?
    private(set) var isValid = true
    private(set) var invalidationReason: String?

    init(device: MultiTouchDeviceInfo, display: DisplayInfo?) {
        self.device = device
        displayEDID = display?.edid
        displayName = display?.name
        collector = TouchCalibrationCollector(panelWidthMillimeters: device.physicalWidthMillimeters,
                                              panelHeightMillimeters: device.physicalHeightMillimeters)
    }

    /// Frames from other devices are ignored before they can affect taps, fit, or preview state.
    mutating func process(_ frame: TouchFrame) -> [TouchCalibrationCollector.Tap]? {
        guard isValid, frame.deviceID == device.id else { return nil }
        let taps = collector.process(frame)
        fit = collector.fit
        return taps
    }

    mutating func invalidate(_ reason: String) {
        guard isValid else { return }
        isValid = false
        invalidationReason = reason
    }

    mutating func reconcileDevices(_ devices: [MultiTouchDeviceInfo]) {
        guard isValid,
              devices.contains(where: { Self.sameIdentity($0, device) }) else {
            invalidate("校正裝置已移除或被替換")
            return
        }
    }

    mutating func deviceWasRemoved(_ removed: MultiTouchDeviceInfo) {
        guard isValid, Self.sameIdentity(removed, device) else { return }
        invalidate("校正裝置已移除")
    }

    mutating func reset() {
        guard isValid else { return }
        collector.reset()
        fit = nil
    }

    /// The writer must validate the selected identity and persist on the source queue as one operation.
    mutating func save(writeIfCurrent: (TouchCalibrationStore.Entry) throws -> Bool) throws -> SaveResult {
        guard isValid else { return .invalidated(invalidationReason ?? "校正 session 已失效") }
        guard let fit else { return .notReady }
        if let problem = fit.problem { return .invalidFit(problem) }

        let errors = collector.meanErrors(fit)
        let entry = TouchCalibrationStore.Entry(
            device: .init(device), displayEDID: displayEDID, displayName: displayName,
            calibration: fit.calibration, samples: collector.samples,
            errorBefore: errors.before, errorAfter: errors.after ?? 0)
        guard try writeIfCurrent(entry) else {
            invalidate("校正裝置已移除、連線中斷或身分已變更")
            return .invalidated(invalidationReason ?? "校正 session 已失效")
        }
        return .saved(errorBefore: errors.before, errorAfter: errors.after ?? 0)
    }

    static func sameIdentity(_ lhs: MultiTouchDeviceInfo, _ rhs: MultiTouchDeviceInfo) -> Bool {
        lhs.id == rhs.id && lhs.vendorID == rhs.vendorID && lhs.productID == rhs.productID
            && lhs.serialNumber == rhs.serialNumber && lhs.locationID == rhs.locationID
    }
}
