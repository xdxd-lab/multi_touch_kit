import MultiTouchKit

/// Startup decisions that must not infer a simulated touch device from an empty server hello.
enum ViewerStartupPolicy {
    enum ServerState: Equatable {
        case unavailable
        case connected
        case disconnectedAfterHello
    }

    enum SourceChoice: Equatable {
        case simulated
        case server
        case directHID
        case failExplicitServer
    }

    static func sourceChoice(simulate: Bool, explicitServer: Bool, calibrationRequested: Bool,
                             serverState: ServerState) -> SourceChoice {
        if simulate { return .simulated }
        if explicitServer {
            return serverState == .unavailable ? .failExplicitServer : .server
        }
        if calibrationRequested, serverState != .unavailable {
            // Once the server has answered, stay with it even if it has no device or disconnected.
            return .server
        }
        return .directHID
    }

    static func calibrationDevice(sourceChoice: SourceChoice, serverState: ServerState,
                                  devices: [MultiTouchDeviceInfo]) -> MultiTouchDeviceInfo? {
        switch sourceChoice {
        case .simulated:
            return SimulatedTouchSource.deviceInfo
        case .directHID:
            return devices.first { $0.vendorID != 0 || $0.productID != 0 }
        case .server:
            guard serverState == .connected else { return nil }
            return devices.first { $0.vendorID != 0 || $0.productID != 0 }
        case .failExplicitServer:
            return nil
        }
    }
}
