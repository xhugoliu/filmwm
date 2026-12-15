import Darwin
import Foundation
import PaperStripCore

private func usage() {
    print("""
    Usage: paperstripctl <command> [args...] [--json]

    Commands:
      ping                 Check daemon IPC responsiveness
      status               Show display invariants, hotkeys, and managed windows
      focused              Show the currently focused managed window (with bundle ID)
      rules                Show configured float bundle IDs and custom rules
      reload               Reload config.toml immediately
      action <name>        Trigger a layout action:
                           focus_left | focus_right | move_left | move_right |
                           cycle_width | toggle_full_width
      float <bundle-id>    Add a bundle ID to float_bundle_ids and persist to config.toml
      unfloat <bundle-id>  Remove a bundle ID from float_bundle_ids
      rescue               Move all parked/offscreen windows cleanly back inside the screen
      quit                 Gracefully stop the running paperstrip daemon (auto-rescues windows)
      config-path          Print active config.toml path
      version              Print CLI version
    """)
}

private func sendRequest(_ request: IPCRequest, socketPath: String) throws -> IPCResponse {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }
    defer { close(fd) }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
    guard pathBytes.count <= maxLen else {
        throw POSIXError(.ENAMETOOLONG)
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
        rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
        for (i, byte) in pathBytes.enumerated() {
            rawBuf[i] = byte
        }
    }

    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else {
        throw NSError(
            domain: "PaperStripCLI",
            code: Int(errno),
            userInfo: [
                NSLocalizedDescriptionKey: "Cannot connect to PaperStrip daemon at \(socketPath). Is paperstrip running?",
            ]
        )
    }

    var payload = try JSONEncoder().encode(request)
    payload.append(0x0A)
    payload.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < payload.count {
            let written = write(fd, base.advanced(by: offset), payload.count - offset)
            if written <= 0 { break }
            offset += written
        }
    }

    var responseData = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = read(fd, &buf, buf.count)
        if count <= 0 { break }
        responseData.append(contentsOf: buf[0..<count])
        if let newline = responseData.firstIndex(of: 0x0A) {
            responseData = responseData[..<newline]
            break
        }
    }

    return try JSONDecoder().decode(IPCResponse.self, from: responseData)
}

private func printPrettyJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

private func pad(_ str: String, to width: Int) -> String {
    if str.count >= width { return str }
    return str + String(repeating: " ", count: width - str.count)
}

private func run() -> Int32 {
    let rawArgs = Array(CommandLine.arguments.dropFirst())
    let jsonOutput = rawArgs.contains("--json")
    let args = rawArgs.filter { $0 != "--json" }

    guard let command = args.first else {
        usage()
        return 1
    }

    switch command {
    case "-h", "--help", "help":
        usage()
        return 0
    case "version", "--version":
        print("paperstripctl \(PaperStripPaths.appVersion)")
        return 0
    case "config-path":
        print(PaperStripPaths.configFilePath())
        return 0
    default:
        break
    }

    let argument = args.count > 1 ? args[1] : nil
    let request = IPCRequest(command: command, argument: argument)
    let socketPath = PaperStripPaths.socketPath()

    do {
        let response = try sendRequest(request, socketPath: socketPath)
        if jsonOutput {
            printPrettyJSON(response)
            return response.ok ? 0 : 1
        }

        guard response.ok else {
            fputs("Error: \(response.message ?? "Unknown error")\n", stderr)
            return 1
        }

        switch command {
        case "status":
            if let s = response.status {
                print("PaperStrip \(s.version) | Accessibility: \(s.accessibilityTrusted ? "trusted" : "NOT GRANTED")")
                print("Config: \(s.configPath)")
                if let d = s.display {
                    print(
                        "Display: \(d.name) (\(Int(d.frame.width))x\(Int(d.frame.height)), usable \(Int(d.usableFrame.width))x\(Int(d.usableFrame.height)) @ y=\(Int(d.usableFrame.y))) gap=\(Int(d.gap)) outer=(\(Int(d.outerTop)),\(Int(d.outerBottom)),\(Int(d.outerLeft)),\(Int(d.outerRight)))"
                    )
                }
                print("--- Windows (\(s.windows.count)) ---")
                for w in s.windows {
                    let mark = w.isFocused ? "*" : " "
                    let col = w.columnIndex.map(String.init) ?? "-"
                    print(
                        "\(mark) col=\(pad(col, to: 2)) mode=\(pad(w.mode, to: 8)) vis=\(pad(w.visibility, to: 11)) \(pad(w.bundleID, to: 30)) x=\(pad(String(Int(w.frame.x)), to: 5)) y=\(pad(String(Int(w.frame.y)), to: 4)) w=\(pad(String(Int(w.frame.width)), to: 4)) h=\(pad(String(Int(w.frame.height)), to: 4)) (\(w.appName))"
                    )
                }
            }
        case "focused":
            if let w = response.focused {
                print("bundle_id: \(w.bundleID)")
                print("app:       \(w.appName) (pid \(w.pid), wid \(w.windowID))")
                print("title:     \(w.title)")
                print("frame:     x=\(Int(w.frame.x)) y=\(Int(w.frame.y)) w=\(Int(w.frame.width)) h=\(Int(w.frame.height))")
            } else {
                print("No focused managed window.")
            }
        case "rules":
            if let r = response.rules {
                print("Float bundle IDs (\(r.floatBundleIDs.count)):")
                if r.floatBundleIDs.isEmpty {
                    print("  (none)")
                } else {
                    for b in r.floatBundleIDs {
                        print("  - \(b)")
                    }
                }
                print("Custom rules (\(r.rules.count)):")
                if r.rules.isEmpty {
                    print("  (none)")
                } else {
                    for (idx, rule) in r.rules.enumerated() {
                        print("  \(idx + 1). layout=\(rule.layout.rawValue) bundle=\(rule.bundleID ?? "*") title=\(rule.titleRegex ?? "*") subrole=\(rule.axSubrole ?? "*")")
                    }
                }
            }
        default:
            if let msg = response.message {
                print(msg)
            }
        }
        return 0
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        return 1
    }
}

exit(run())
