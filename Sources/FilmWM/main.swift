import AppKit
import Darwin
import Foundation
import FilmWMCore

@MainActor
final class FilmWMAppDelegate: NSObject, NSApplicationDelegate {
    private let configPath: String
    private var controller: WindowController?
    private var signalSources: [DispatchSourceSignal] = []

    init(configPath: String) {
        self.configPath = configPath
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        let ctrl = WindowController(configPath: configPath)
        controller = ctrl
        ctrl.start()
        Log.info("FilmWM \(FilmWMPaths.appVersion) started (config: \(configPath))")
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdown()
        controller = nil
    }

    private func installSignalHandlers() {
        signal(SIGPIPE, SIG_IGN)
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                NSApplication.shared.terminate(nil)
            }
            src.resume()
            signalSources.append(src)
        }
    }
}

private func parseLaunchArguments() -> (configPath: String, shouldExit: Bool, exitCode: Int32) {
    let args = Array(CommandLine.arguments.dropFirst())
    var configPath = FilmWMPaths.configFilePath()
    var checkOnly = false

    var i = 0
    while i < args.count {
        switch args[i] {
        case "-v", "--version":
            print("filmwm \(FilmWMPaths.appVersion)")
            return (configPath, true, 0)
        case "--print-default-config":
            print(FilmWMConfig.defaultTOMLTemplate())
            return (configPath, true, 0)
        case "--config":
            if i + 1 < args.count {
                configPath = args[i + 1]
                i += 1
            } else {
                fputs("Error: --config requires a file path\n", stderr)
                return (configPath, true, 1)
            }
        case "--check-config":
            checkOnly = true
        case "-h", "--help":
            print("""
            FilmWM \(FilmWMPaths.appVersion) — Minimal horizontal scrolling window manager for macOS

            Usage:
              filmwm [--config <path>] [--check-config] [--print-default-config] [--version]
            """)
            return (configPath, true, 0)
        default:
            break
        }
        i += 1
    }

    if checkOnly {
        do {
            let text = try String(contentsOfFile: configPath, encoding: .utf8)
            let parsed = try FilmWMConfig.parse(toml: text)
            print("OK: \(configPath) (\(parsed.hotkeys.count) hotkeys, gap=\(Int(parsed.layout.gap)))")
            return (configPath, true, 0)
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return (configPath, true, 1)
        }
    }

    return (configPath, false, 0)
}

let launch = parseLaunchArguments()
if launch.shouldExit {
    exit(launch.exitCode)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    // Strictly background accessory: no Dock icon, no menu bar icon, never touches macOS menu bar.
    app.setActivationPolicy(.accessory)
    let delegate = FilmWMAppDelegate(configPath: launch.configPath)
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
