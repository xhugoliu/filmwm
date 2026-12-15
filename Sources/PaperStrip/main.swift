import AppKit
import Darwin
import Foundation
import PaperStripCore

@MainActor
final class PaperStripAppDelegate: NSObject, NSApplicationDelegate {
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
        Log.info("PaperStrip \(PaperStripPaths.appVersion) started (config: \(configPath))")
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
    var configPath = PaperStripPaths.configFilePath()
    var checkOnly = false

    var i = 0
    while i < args.count {
        switch args[i] {
        case "-v", "--version":
            print("paperstrip \(PaperStripPaths.appVersion)")
            return (configPath, true, 0)
        case "--print-default-config":
            print(PaperStripConfig.defaultTOMLTemplate())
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
            PaperStrip \(PaperStripPaths.appVersion) — Minimal horizontal scrolling window manager for macOS

            Usage:
              paperstrip [--config <path>] [--check-config] [--print-default-config] [--version]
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
            let parsed = try PaperStripConfig.parse(toml: text)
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
    let delegate = PaperStripAppDelegate(configPath: launch.configPath)
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
