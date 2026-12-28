import Foundation

/// Checks object keys before Foundation parsers can resolve duplicates differently.
enum JSONWireStructure {
    static func validate(_ data: Data) throws {
        var scanner = Scanner(bytes: Array(data))
        try scanner.value(depth: 0)
        scanner.whitespace()
        guard scanner.index == scanner.bytes.count else { throw WireValidation.Failure.invalidField }
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0

        mutating func whitespace() {
            while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) {
                index += 1
            }
        }

        mutating func consume(_ byte: UInt8) -> Bool {
            whitespace()
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        mutating func string() throws -> String {
            whitespace()
            let start = index
            guard consume(34) else { throw WireValidation.Failure.invalidField }
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if byte == 92 {
                    guard index < bytes.count else { throw WireValidation.Failure.invalidField }
                    index += 1
                } else if byte == 34 {
                    return try JSONDecoder().decode(String.self, from: Data(bytes[start ..< index]))
                }
            }
            throw WireValidation.Failure.invalidField
        }

        mutating func value(depth: Int) throws {
            whitespace()
            guard index < bytes.count else { throw WireValidation.Failure.invalidField }
            switch bytes[index] {
            case 123:
                guard depth < WireValidation.helloDepth else { throw WireValidation.Failure.invalidField }
                index += 1
                var keys: Set<Data> = []
                if consume(125) { return }
                repeat {
                    let key = try string()
                    guard keys.insert(Data(key.utf8)).inserted, consume(58) else { throw WireValidation.Failure.invalidField }
                    try value(depth: depth + 1)
                    if consume(125) { return }
                } while consume(44)
                throw WireValidation.Failure.invalidField
            case 91:
                guard depth < WireValidation.helloDepth else { throw WireValidation.Failure.invalidField }
                index += 1
                if consume(93) { return }
                repeat {
                    try value(depth: depth + 1)
                    if consume(93) { return }
                } while consume(44)
                throw WireValidation.Failure.invalidField
            case 34:
                _ = try string()
            default:
                let start = index
                while index < bytes.count, ![9, 10, 13, 32, 44, 93, 125].contains(bytes[index]) {
                    index += 1
                }
                guard index > start else { throw WireValidation.Failure.invalidField }
            }
        }
    }
}
