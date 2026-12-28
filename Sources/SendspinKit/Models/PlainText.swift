import Foundation

enum PlainText {
    static func received(_ value: String) -> String {
        String(value.unicodeScalars.filter {
            !($0.value <= 0x1F || (0x7F ... 0x9F).contains($0.value))
        })
    }
}
