import Foundation

struct LabFailure: LocalizedError {
    var errorDescription: String? { message }
    let message: String
    init(_ message: String) { self.message = message }
}

enum TunnelHandshake {
    static func validCode(_ code: String) -> Bool {
        code.utf8.count == 8 && code.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func parse(_ data: Data) -> [String]? {
        // CRLF is one Swift Character. Strip the terminator as four wire bytes.
        guard data.count <= 512, data.suffix(4).elementsEqual([13, 10, 13, 10]),
              let line = String(data: data.dropLast(4), encoding: .ascii) else { return nil }
        let parts = line.components(separatedBy: " ")
        guard parts.count == 3, parts[0] == "TWIN1", validCode(parts[1]),
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (33...126).contains($0) } }) else { return nil }
        return parts
    }
}
