import Foundation
import Network

enum MountProtocolType: String, Codable, CaseIterable, Identifiable {
    case dryRun = "Dry-Run (Sim)"
    case lx200Pulse = "LX200 Timed (:Mg)"
    case lx200Classic = "LX200 Classic (:M/:Q)"
    case indi = "INDI (:7624)"
    case alpaca = "ASCOM Alpaca"

    var id: String { rawValue }

    var defaultPort: Int {
        switch self {
        case .dryRun: return 0
        case .lx200Pulse, .lx200Classic: return 4030
        case .indi: return 7624
        case .alpaca: return 11111
        }
    }
}

struct MountConnectionConfig: Codable, Equatable {
    var proto: MountProtocolType = .dryRun
    var host: String = "192.168.4.1"
    var port: Int = 4030
    var indiDeviceName: String = "Telescope Simulator"
    var alpacaDeviceNumber: Int = 0
}

/// Asynchronous telescope mount pulse-guiding client supporting LX200 TCP (`:Mg` and `:M`/`:Q`),
/// INDI XML TCP (`TELESCOPE_TIMED_GUIDE_WE/NS`), ASCOM Alpaca REST (`pulseguide`), and Dry-Run mode.
final class MountClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.starstack.mount.io", qos: .userInitiated)
    private var connection: NWConnection?
    private var connectedHost: String = ""
    private var connectedPort: Int = 0
    private var isTcpReady: Bool = false

    var onStatusChange: ((Bool, String) -> Void)?

    func connect(config: MountConnectionConfig) {
        queue.async { [weak self] in
            guard let self else { return }
            self.disconnectOnQueue()
            switch config.proto {
            case .dryRun:
                self.notify(true, "Dry-Run ready (pulses logged, no mount)")
            case .alpaca:
                self.notify(true, "Alpaca HTTP ready (\(config.host):\(config.port))")
            case .lx200Pulse, .lx200Classic, .indi:
                guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: config.port)) else {
                    self.notify(false, "Invalid port \(config.port)")
                    return
                }
                let nwHost = NWEndpoint.Host(config.host.trimmingCharacters(in: .whitespacesAndNewlines))
                let conn = NWConnection(host: nwHost, port: nwPort, using: .tcp)
                self.connection = conn
                self.connectedHost = config.host
                self.connectedPort = config.port
                self.notify(false, "Connecting \(config.host):\(config.port)...")

                conn.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isTcpReady = true
                        self.notify(true, "Connected \(config.host):\(config.port)")
                        if config.proto == .lx200Classic {
                            // Select slowest guide slew rate on classic LX200 mounts
                            self.sendTcpString(":RG#")
                        }
                    case .waiting(let err):
                        self.isTcpReady = false
                        self.notify(false, "Waiting: \(err.localizedDescription)")
                    case .failed(let err):
                        self.isTcpReady = false
                        self.notify(false, "Failed: \(err.localizedDescription)")
                    case .cancelled:
                        self.isTcpReady = false
                        self.notify(false, "Disconnected")
                    default:
                        break
                    }
                }
                conn.start(queue: self.queue)
            }
        }
    }

    func disconnect() {
        queue.async {
            self.disconnectOnQueue()
            self.notify(false, "Disconnected")
        }
    }

    /// Dispatch a signed RA (East > 0, West < 0) and Dec (North > 0, South < 0) guide pulse.
    func sendPulse(
        raMs: Int,
        decMs: Int,
        config: MountConnectionConfig,
        completion: ((String) -> Void)? = nil
    ) {
        guard raMs != 0 || decMs != 0 else {
            completion?("0ms")
            return
        }

        switch config.proto {
        case .dryRun:
            let msg = formatPulseSummary(raMs: raMs, decMs: decMs, prefix: "SIM")
            completion?(msg)

        case .lx200Pulse:
            queue.async {
                if !self.isTcpReady {
                    completion?("LX200 not connected")
                    return
                }
                if raMs != 0 {
                    let dir = raMs > 0 ? "e" : "w"
                    let dur = min(9999, abs(raMs))
                    self.sendTcpString(String(format: ":Mg%@%04d#", dir, dur))
                }
                if decMs != 0 {
                    let dir = decMs > 0 ? "n" : "s"
                    let dur = min(9999, abs(decMs))
                    self.sendTcpString(String(format: ":Mg%@%04d#", dir, dur))
                }
                completion?(self.formatPulseSummary(raMs: raMs, decMs: decMs, prefix: "LX200"))
            }

        case .lx200Classic:
            queue.async {
                if !self.isTcpReady {
                    completion?("LX200 not connected")
                    return
                }
                self.sendTcpString(":RG#")
                if raMs != 0 {
                    let dir = raMs > 0 ? "e" : "w"
                    let dur = Double(min(5000, abs(raMs))) / 1000.0
                    self.sendTcpString(":M\(dir)#")
                    self.queue.asyncAfter(deadline: .now() + dur) {
                        self.sendTcpString(":Q\(dir)#")
                    }
                }
                if decMs != 0 {
                    let dir = decMs > 0 ? "n" : "s"
                    let dur = Double(min(5000, abs(decMs))) / 1000.0
                    self.sendTcpString(":M\(dir)#")
                    self.queue.asyncAfter(deadline: .now() + dur) {
                        self.sendTcpString(":Q\(dir)#")
                    }
                }
                completion?(self.formatPulseSummary(raMs: raMs, decMs: decMs, prefix: "LX200"))
            }

        case .indi:
            queue.async {
                if !self.isTcpReady {
                    completion?("INDI not connected")
                    return
                }
                let dev = config.indiDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
                let devName = dev.isEmpty ? "Telescope Simulator" : dev
                if raMs != 0 {
                    let elem = raMs > 0 ? "TIMED_GUIDE_E" : "TIMED_GUIDE_W"
                    let xml = """
                    <newNumberVector device="\(devName)" name="TELESCOPE_TIMED_GUIDE_WE">
                      <oneNumber name="\(elem)">\(min(9999, abs(raMs)))</oneNumber>
                    </newNumberVector>\n
                    """
                    self.sendTcpString(xml)
                }
                if decMs != 0 {
                    let elem = decMs > 0 ? "TIMED_GUIDE_N" : "TIMED_GUIDE_S"
                    let xml = """
                    <newNumberVector device="\(devName)" name="TELESCOPE_TIMED_GUIDE_NS">
                      <oneNumber name="\(elem)">\(min(9999, abs(decMs)))</oneNumber>
                    </newNumberVector>\n
                    """
                    self.sendTcpString(xml)
                }
                completion?(self.formatPulseSummary(raMs: raMs, decMs: decMs, prefix: "INDI"))
            }

        case .alpaca:
            Task.detached(priority: .userInitiated) {
                let host = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
                let base = "http://\(host):\(config.port)/api/v1/telescope/\(config.alpacaDeviceNumber)/pulseguide"
                guard let url = URL(string: base) else {
                    completion?("Invalid Alpaca URL")
                    return
                }
                // ASCOM Alpaca Directions: 0=North, 1=South, 2=East, 3=West
                var ok = true
                if raMs != 0 {
                    let dir = raMs > 0 ? 2 : 3
                    let sent = await self.sendAlpacaPulse(url: url, direction: dir, durationMs: min(9999, abs(raMs)))
                    ok = ok && sent
                }
                if decMs != 0 {
                    let dir = decMs > 0 ? 0 : 1
                    let sent = await self.sendAlpacaPulse(url: url, direction: dir, durationMs: min(9999, abs(decMs)))
                    ok = ok && sent
                }
                completion?(ok ? self.formatPulseSummary(raMs: raMs, decMs: decMs, prefix: "Alpaca") : "Alpaca pulse failed")
            }
        }
    }

    private func sendAlpacaPulse(url: URL, direction: Int, durationMs: Int) async -> Bool {
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.timeoutInterval = 3.0
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = "Direction=\(direction)&Duration=\(durationMs)".data(using: .utf8)
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse {
                return (200...299).contains(http.statusCode)
            }
            return false
        } catch {
            return false
        }
    }

    private func sendTcpString(_ str: String) {
        guard let conn = connection, let data = str.data(using: .utf8) else { return }
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    private func disconnectOnQueue() {
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        isTcpReady = false
    }

    private func notify(_ connected: Bool, _ msg: String) {
        let cb = onStatusChange
        DispatchQueue.main.async {
            cb?(connected, msg)
        }
    }

    private func formatPulseSummary(raMs: Int, decMs: Int, prefix: String) -> String {
        var parts: [String] = []
        if raMs > 0 { parts.append("E \(raMs)ms") }
        else if raMs < 0 { parts.append("W \(-raMs)ms") }
        if decMs > 0 { parts.append("N \(decMs)ms") }
        else if decMs < 0 { parts.append("S \(-decMs)ms") }
        return "\(prefix): \(parts.joined(separator: " · "))"
    }
}
