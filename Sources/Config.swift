import Foundation

/// Every device-specific value lives here. `nil` means "not known yet", which is different from 0.
enum DeviceConfig {
    /// Source: StikDebug/Device/DeviceConnectionContext.swift, `defaultTargetIPAddress`.
    /// Runtime address on the phone, reached through the loopback VPN (LocalDevVPN).
    static let targetIPAddress = "10.7.0.1"

    /// UNSET. StikDebug gets this from `RemotePairingPortResolver.resolve(targetIPAddress:)`.
    /// That source has not been seen yet, so no value is guessed here.
    /// Until this is set, the engine refuses to connect.
    static let pairingPort: UInt16? = nil

    /// Seconds between re-sending the same coordinate.
    /// Source: StikDebug LocationSimulationSession.repeatLocationUpdate uses 4.
    static let resendInterval: TimeInterval = 4
}
