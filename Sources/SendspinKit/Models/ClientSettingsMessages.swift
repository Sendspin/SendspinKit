import Foundation

struct ClientSettingsState: Codable, Equatable, Sendable {
    let name: String
    let supportedCommands: [String]

    enum CodingKeys: String, CodingKey {
        case name
        case supportedCommands = "supported_commands"
    }
}

struct ClientSettingsCommand: Codable, Equatable, Sendable {
    let command: String
    let name: String
}
