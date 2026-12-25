import Darwin
import Foundation
import VoicePipeKit

@main
enum VoicePipeCommand {
    static func main() async {
        do {
            let arguments = try VoicePipeArguments.parse(Array(CommandLine.arguments.dropFirst()))
            let client = VoicePipeClient(endpoint: arguments.endpoint)
            try await client.connect()

            try await streamInput(to: client)
            try await client.finish()
        } catch {
            FileHandle.standardError.write(Data("voicepipe: \(error.localizedDescription)\n".utf8))
            Foundation.exit(1)
        }
    }

    private static func streamInput(to client: VoicePipeClient) async throws {
        // Read a page at a time, reserving room for one split UTF-8 scalar.
        let readSize = 4096
        var buffer = [UInt8](repeating: 0, count: readSize + 3)
        var retained = 0
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(STDIN_FILENO, bytes.baseAddress!.advanced(by: retained), readSize)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if count == 0 {
                if retained > 0 {
                    try await client.append(String(decoding: buffer.prefix(retained), as: UTF8.self))
                }
                return
            }

            let end = retained + count
            let complete = completePrefixLength(buffer[..<end])
            var start = 0
            // Limit frame overhead on long lines while sending sentences promptly.
            let frameSize = 256
            for index in 0..<complete {
                let next = index + 1
                switch buffer[index] {
                case UInt8(ascii: "."), UInt8(ascii: "!"), UInt8(ascii: "?"), UInt8(ascii: "\n"):
                    break
                default:
                    if next < complete && (next - start < frameSize || buffer[next] & 0xC0 == 0x80) {
                        continue
                    }
                }
                try await client.append(String(decoding: buffer[start..<next], as: UTF8.self))
                start = next
            }
            retained = end - complete
            for offset in 0..<retained {
                buffer[offset] = buffer[complete + offset]
            }
        }
    }

    private static func completePrefixLength(_ bytes: ArraySlice<UInt8>) -> Int {
        // Only the last three bytes can start an incomplete four-byte scalar.
        for index in bytes.suffix(3).indices.reversed() {
            let width: Int
            switch bytes[index] {
            case 0x80...0xBF: continue
            case 0xC2...0xDF: width = 2
            case 0xE0...0xEF: width = 3
            case 0xF0...0xF4: width = 4
            default: return bytes.count
            }
            return bytes.endIndex - index < width ? index : bytes.count
        }
        return bytes.count
    }
}
