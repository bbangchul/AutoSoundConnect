import Foundation
import Network
import SystemConfiguration

/// A paired Shortcut can request one of two actions. No player name or shell command crosses the network.
final class HandoffReceiver {
    typealias Handler = (ControlMode, @escaping (Bool, String) -> Void) -> Void
    private let listener: NWListener
    private let key: String
    private let handle: Handler
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    let pairingURL: String

    init(handle: @escaping Handler, status: @escaping (Bool, String) -> Void) throws {
        self.handle = handle
        let defaults = UserDefaults.standard
        key = defaults.string(forKey: "handoffPairingKey") ?? UUID().uuidString
        defaults.set(key, forKey: "handoffPairingKey")
        guard let hostname = SCDynamicStoreCopyLocalHostName(nil) as String? else {
            throw ProbeError("Mac 로컬 이름을 확인할 수 없습니다.")
        }
        let port: NWEndpoint.Port = 48328
        pairingURL = "http://\(hostname).local:\(port.rawValue)/\(key)"
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        listener = try NWListener(using: parameters, on: port)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.clients.count < 8 else { connection.cancel(); return }
            let id = ObjectIdentifier(connection)
            self.clients[id] = connection
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled: self?.clients.removeValue(forKey: id)
                default: break
                }
            }
            connection.start(queue: .main)
            self.receive(connection, header: Data())
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak connection] in connection?.cancel() }
        }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: status(true, "")
            case .failed(let error), .waiting(let error): status(false, error.localizedDescription)
            default: break
            }
        }
        listener.start(queue: .main)
    }

    private func receive(_ connection: NWConnection, header: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, error in
            guard let self, error == nil, let data, !data.isEmpty else { connection.cancel(); return }
            let bytes = header + data
            guard bytes.count <= 8192 else { connection.cancel(); return }
            guard let boundary = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                if done { connection.cancel() } else { self.receive(connection, header: bytes) }
                return
            }
            let line = String(decoding: bytes[..<boundary.lowerBound], as: UTF8.self)
                .components(separatedBy: "\r\n")[0].components(separatedBy: " ")
            guard line.count == 3, line[0] == "POST",
                  let mode = [ControlMode.mac, .iphone].first(where: { line[1] == "/\(self.key)/\($0.rawValue)" }) else {
                self.reply(connection, status: "404 Not Found", text: "Unknown request")
                return
            }
            self.handle(mode) { ok, message in
                self.reply(connection, status: ok ? "200 OK" : "409 Conflict", text: ok ? "OK" : message)
            }
        }
    }

    private func reply(_ connection: NWConnection, status: String, text: String) {
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: \(text.utf8.count)\r\n\r\n\(text)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    deinit {
        listener.cancel()
        for connection in clients.values { connection.cancel() }
    }
}
