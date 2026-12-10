import AVFoundation
import Foundation
import idevice

// MARK: - Errors

enum EngineError: LocalizedError {
    case portNotConfigured
    case pairingFileMissing
    case invalidIP
    case invalidCoordinate
    case failed(stage: String, detail: String?)

    var errorDescription: String? {
        switch self {
        case .portNotConfigured:
            return "The pairing port is not set in Config.swift yet."
        case .pairingFileMissing:
            return "No pairing file. Import one first."
        case .invalidIP:
            return "The target IP address in Config.swift is not valid."
        case .invalidCoordinate:
            return "That coordinate is out of range."
        case .failed(let stage, let detail):
            if let detail, !detail.isEmpty { return "Could not \(stage): \(detail)" }
            return "Could not \(stage)."
        }
    }
}

/// Reads the message out of an idevice error and frees it.
private func takeMessage(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
    let message = error.pointee.message.flatMap { String(validatingUTF8: $0) } ?? "unknown error"
    idevice_error_free(error)
    return message
}

// MARK: - Pairing file storage

/// The pairing file is a credential for the phone's developer services.
/// It stays inside this app's container, is excluded from backups, and can be deleted from the UI.
enum PairingStore {
    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("pairing.plist")
    }

    static var exists: Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    static func importFile(from source: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: source)
        guard !data.isEmpty, data.count < 1_000_000 else {
            throw EngineError.failed(stage: "import the pairing file", detail: "the file is empty or too large")
        }

        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)

        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }

    static func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Location engine

/// All state is touched only on `queue`.
/// The call chain mirrors `simulate_location` and `clear_simulated_location` in StikDebug's
/// Device/IdeviceFFIBridge.swift. The function names and argument order come from that file.
final class LocationEngine {
    static let shared = LocationEngine()

    private let queue = DispatchQueue(label: "locsim.engine", qos: .userInitiated)
    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?
    private var simulation: OpaquePointer?

    private init() {}

    func setLocation(latitude: Double, longitude: Double) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.setSync(latitude: latitude, longitude: longitude)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func clearLocation() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.clearSync()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func setSync(latitude: Double, longitude: Double) throws {
        guard latitude.isFinite, longitude.isFinite,
              (-90.0...90.0).contains(latitude), (-180.0...180.0).contains(longitude) else {
            throw EngineError.invalidCoordinate
        }

        // Reuse the open session. If the update fails, drop it and reconnect once.
        if let simulation {
            if let error = location_simulation_set(simulation, latitude, longitude) {
                idevice_error_free(error)
                disconnect()
            } else {
                return
            }
        }

        try connect()

        if let error = location_simulation_set(simulation, latitude, longitude) {
            let detail = takeMessage(error)
            disconnect()
            throw EngineError.failed(stage: "set the location", detail: detail)
        }
    }

    private func clearSync() throws {
        guard let simulation else { return }
        let error = location_simulation_clear(simulation)
        disconnect()
        if let error {
            throw EngineError.failed(stage: "clear the location", detail: takeMessage(error))
        }
    }

    private func connect() throws {
        guard let port = DeviceConfig.pairingPort else { throw EngineError.portNotConfigured }
        guard PairingStore.exists else { throw EngineError.pairingFileMissing }

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        let ipResult = DeviceConfig.targetIPAddress.withCString { inet_pton(AF_INET, $0, &address.sin_addr) }
        guard ipResult == 1 else { throw EngineError.invalidIP }

        var pairing: OpaquePointer?
        if let error = PairingStore.url.path.withCString({ rp_pairing_file_read($0, &pairing) }) {
            throw EngineError.failed(stage: "read the pairing file", detail: takeMessage(error))
        }
        guard let pairing else {
            throw EngineError.failed(stage: "read the pairing file", detail: nil)
        }
        defer { rp_pairing_file_free(pairing) }

        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        let tunnelError = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                tunnel_create_rppairing(
                    $0,
                    socklen_t(MemoryLayout<sockaddr_in>.stride),
                    "LocSim",
                    pairing,
                    nil,
                    nil,
                    &newAdapter,
                    &newHandshake
                )
            }
        }
        if let tunnelError {
            let detail = takeMessage(tunnelError)
            if let newHandshake { rsd_handshake_free(newHandshake) }
            if let newAdapter { adapter_free(newAdapter) }
            throw EngineError.failed(stage: "open the tunnel", detail: detail)
        }
        adapter = newAdapter
        handshake = newHandshake

        var server: OpaquePointer?
        if let error = remote_server_connect_rsd(adapter, handshake, &server) {
            let detail = takeMessage(error)
            disconnect()
            throw EngineError.failed(stage: "reach the developer services", detail: detail)
        }

        var newSimulation: OpaquePointer?
        if let error = location_simulation_new(server, &newSimulation) {
            let detail = takeMessage(error)
            if let server { remote_server_free(server) }
            disconnect()
            throw EngineError.failed(stage: "start the location simulator", detail: detail)
        }
        // On success the simulator owns the remote server, so it is not freed here.
        simulation = newSimulation
    }

    private func disconnect() {
        if let simulation {
            location_simulation_free(simulation)
            self.simulation = nil
        }
        if let handshake {
            rsd_handshake_free(handshake)
            self.handshake = nil
        }
        if let adapter {
            adapter_free(adapter)
            self.adapter = nil
        }
    }
}

// MARK: - Keep-alive

/// Plays silence so iOS keeps the app running while Maps is in front.
/// StikDebug also uses background location and a Live Activity for this.
/// UNVERIFIED: silent audio alone may not be enough on every iOS version.
final class KeepAlive {
    static let shared = KeepAlive()

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var configured = false
    private var running = false

    private init() {}

    func start() {
        guard !running else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            let sampleRate = 44_100.0
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100),
                  let samples = buffer.floatChannelData?[0] else { return }
            buffer.frameLength = 44_100
            memset(samples, 0, Int(buffer.frameLength) * MemoryLayout<Float>.size)

            if !configured {
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: format)
                configured = true
            }
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            running = true
        } catch {
            running = false
        }
    }

    func stop() {
        guard running else { return }
        player.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        running = false
    }
}
