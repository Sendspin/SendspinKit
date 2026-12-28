import Foundation
import Network

struct DiscoveredEndpoint {
    let hostname: String
    let port: UInt16
    let url: URL

    static func resolve(_ endpoints: [NWEndpoint], path: String?) -> Self? {
        guard let path, validPath(path) else { return nil }
        for endpoint in endpoints {
            guard case let .hostPort(host, port) = endpoint, port.rawValue != 0,
                  let hostname = hostname(host),
                  let url = URL(string: "ws://\(hostname):\(port.rawValue)\(path)", encodingInvalidCharacters: false)
            else { continue }
            return Self(hostname: hostname, port: port.rawValue, url: url)
        }
        return nil
    }

    static func validPath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        guard bytes.first == 47, bytes.count == 1 || bytes[1] != 47 else { return false }
        let pchar = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~!$&'()*+,;=:@/".utf8)
        let hex = Set("0123456789abcdefABCDEF".utf8)
        var index = 0
        while index < bytes.count {
            if bytes[index] == 37 {
                guard index + 2 < bytes.count, hex.contains(bytes[index + 1]), hex.contains(bytes[index + 2]) else { return false }
                index += 3
            } else {
                guard pchar.contains(bytes[index]) else { return false }
                index += 1
            }
        }
        return true
    }

    private static func hostname(_ host: NWEndpoint.Host) -> String? {
        switch host {
        case let .ipv4(address):
            let bytes = Array(address.rawValue)
            guard safeIPv4(bytes) else { return nil }
            return bytes.map(String.init).joined(separator: ".")
        case let .ipv6(address):
            let bytes = Array(address.rawValue)
            guard bytes.count == 16, bytes.contains(where: { $0 != 0 }),
                  bytes != Array(repeating: 0, count: 15) + [1]
            else { return nil }
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255,
               !safeIPv4(Array(bytes.suffix(4))) {
                return nil
            }
            let linkLocal = bytes[0] == 254 && bytes[1] & 192 == 128
            guard !linkLocal || address.interface != nil else { return nil }
            var raw = in6_addr()
            _ = withUnsafeMutableBytes(of: &raw) { address.rawValue.copyBytes(to: $0) }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard let formatted = inet_ntop(AF_INET6, &raw, &buffer, socklen_t(buffer.count)) else { return nil }
            let scope = address.interface.map { "%25\($0.name)" } ?? ""
            return "[\(String(cString: formatted))\(scope)]"
        case .name:
            return nil
        @unknown default:
            return nil
        }
    }

    private static func safeIPv4(_ bytes: [UInt8]) -> Bool {
        bytes.count == 4 && bytes[0] != 127 && bytes.contains(where: { $0 != 0 })
    }
}
