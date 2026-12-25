import Foundation
import ReadBackSkill

private enum ReadBackWorkspaceLauncherError: LocalizedError {
    case applicationNotFound

    var errorDescription: String? {
        "ReadBack is not installed. Install or open ReadBack, then try again."
    }
}

private struct ReadBackWorkspaceLauncher: ReadBackAppLaunching {
    func launch() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g", "-b", "ai.sanrin.readback"]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ReadBackWorkspaceLauncherError.applicationNotFound
        }
    }
}

@main
enum ReadBackSkillCommand {
    static func main() async {
        do {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            let text = try ReadBackSkillCommandInput.parse(
                arguments: Array(CommandLine.arguments.dropFirst()),
                data: data
            )
            let client = ReadBackSkillClient(
                transport: URLSessionReadBackSkillTransport(),
                launcher: ReadBackWorkspaceLauncher()
            )
            try await client.play(text)
        } catch {
            let message = "readback: \(error.localizedDescription)\n"
            FileHandle.standardError.write(Data(message.utf8))
            Foundation.exit(1)
        }
    }
}
