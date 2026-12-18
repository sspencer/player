import Darwin
import Foundation
import PlayerCore

nonisolated(unsafe) private var stopRequested: sig_atomic_t = 0

private func handleTerminationSignal(_: Int32) {
    stopRequested = 1
}

@main
struct PlayerApp {
    static func main() {
        let home = ProcessInfo.processInfo.environment["HOME"] ?? ""
        let configPath = home.isEmpty ? nil : home + configRelativePath

        let resolution: ConfigResolution
        do {
            resolution = try resolveSettings(
                arguments: CommandLine.arguments,
                environment: ProcessInfo.processInfo.environment,
                configPath: configPath
            )
        } catch let error as ConfigError {
            fputs("\(error.message)\n", stderr)
            if error.showUsage {
                fputs("\(formatUsage(program: CommandLine.arguments.first ?? "player"))\n", stderr)
            }
            exit(1)
        } catch {
            fputs("error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        let config: ServerConfig
        switch resolution {
        case .printVersion(let text):
            print(text)
            exit(0)
        case .printHelp(let text):
            fputs("\(text)\n", stderr)
            exit(0)
        case .resolved(let resolved):
            config = resolved
        }

        // Keep the shared secret out of the environment inherited by child processes.
        unsetenv("PLAYER_TOKEN")

        signal(SIGPIPE, SIG_IGN)
        var sa = sigaction()
        sa.__sigaction_u.__sa_handler = handleTerminationSignal
        sigemptyset(&sa.sa_mask)
        sa.sa_flags = 0
        sigaction(SIGINT, &sa, nil)
        sigaction(SIGTERM, &sa, nil)

        let runtimeInfo = ServerRuntimeInfo(config: config)
        let router = PlayerRouter(info: runtimeInfo, backend: MacOSMusicBackend())

        do {
            let server = try HTTPServer(router: router)
            let authMode = config.token == nil ? "off" : "bearer"
            print("Listening on \(config.bindAddress):\(config.port) auth=\(authMode)")
            fflush(stdout)
            server.run(shouldStop: { stopRequested != 0 })
        } catch {
            fputs("\(error)\n", stderr)
            exit(1)
        }
    }
}
