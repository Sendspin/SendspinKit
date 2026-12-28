import Foundation
import Network

final class Probe: @unchecked Sendable {
    let lock = NSLock()
    var handlerCount = 0
    var connections: [NWConnection] = []
    let clients = DispatchGroup()
    var listener: NWListener!

    init() throws {
        let options = NWProtocolWebSocket.Options()
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        options.setClientRequestHandler(.global()) { [self] _, headers in
            let rejected = headers.contains { $0.name.lowercased() == "origin" }
            lock.withLock { handlerCount += 1 }
            print("HANDLER decision=\(rejected ? "reject" : "accept")")
            return NWProtocolWebSocket.Response(
                status: rejected ? .reject : .accept, subprotocol: nil,
                additionalHeaders: rejected ? nil : [(name: "X-Sendspin-Upgrade", value: "accepted")]
            )
        }
        listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [self] connection in
            let id = lock.withLock { connections.append(connection); return connections.count }
            connection.stateUpdateHandler = { [self] state in
                if case .ready = state {
                    let count = lock.withLock { handlerCount }
                    let metadata = connection.metadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                    let headers = metadata?.additionalServerHeaders
                    let marker = headers?.contains { $0.0.lowercased() == "x-sendspin-upgrade" && $0.1 == "accepted" } ?? false
                    print("READY id=\(id) handlersSoFar=\(count) metadata=\(metadata != nil) headersPresent=\(headers != nil) marker=\(marker)")
                }
            }
            connection.start(queue: .global())
        }
    }

    func run() {
        listener.stateUpdateHandler = { [self] state in
            if case .ready = state, let port = listener.port {
                for index in 0 ..< 8 {
                    clients.enter()
                    let client = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
                    lock.withLock { connections.append(client) }
                    client.start(queue: .global())
                    let origin = index.isMultiple(of: 2) ? "" : "Origin: null\r\n"
                    let request = [
                        "GET /sendspin HTTP/1.1", "Host: 127.0.0.1", "Upgrade: websocket",
                        "Connection: Upgrade", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
                        "Sec-WebSocket-Version: 13", "\(origin)\r\n"
                    ].joined(separator: "\r\n")
                    client.send(content: Data(request.utf8), completion: .contentProcessed { error in
                        if error != nil {
                            print("SEND_FAILED index=\(index)")
                        }
                    })
                    client.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [self] data, _, _, error in
                        let response = String(bytes: data ?? Data(), encoding: .utf8) ?? ""
                        let status = response.hasPrefix("HTTP/1.1 101") ? "101" : response.hasPrefix("HTTP/1.1 400") ? "400" : "other"
                        print(
                            "RESPONSE index=\(index) expected=\(index.isMultiple(of: 2) ? "accept" : "reject") status=\(status) error=\(error != nil)"
                        )
                        clients.leave()
                    }
                }
                clients.notify(queue: .global()) { [self] in
                    listener.cancel()
                    lock.withLock { connections.forEach { $0.cancel() } }
                    exit(0)
                }
            }
        }
        listener.start(queue: .global())
    }
}

let probe = try Probe()
probe.run()
dispatchMain()
