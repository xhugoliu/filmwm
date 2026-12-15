import Foundation
import PaperStripCore

/// Loads `config.toml`, creates a default file if missing, and hot-reloads on atomic editor saves
/// by watching the parent directory and comparing content changes.
@MainActor
final class ConfigWatcher {
    let configPath: String
    private let directoryPath: String
    private var directoryFD: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var debounceWorkItem: DispatchWorkItem?
    private var lastLoadedContent: String?
    private let onReload: @MainActor (PaperStripConfig) -> Void

    init(configPath: String, onReload: @escaping @MainActor (PaperStripConfig) -> Void) {
        self.configPath = configPath
        self.directoryPath = (configPath as NSString).deletingLastPathComponent
        self.onReload = onReload
    }

    deinit {
        source?.cancel()
        if directoryFD >= 0 {
            close(directoryFD)
        }
    }

    func loadInitialOrDefault() -> PaperStripConfig {
        ensureConfigFileExists()
        do {
            let text = try String(contentsOfFile: configPath, encoding: .utf8)
            let config = try PaperStripConfig.parse(toml: text)
            lastLoadedContent = text
            return config
        } catch {
            Log.error("Failed to parse \(configPath): \(error.localizedDescription). Using defaults.")
            return PaperStripConfig()
        }
    }

    func reloadNow() throws -> PaperStripConfig {
        let text = try String(contentsOfFile: configPath, encoding: .utf8)
        let config = try PaperStripConfig.parse(toml: text)
        lastLoadedContent = text
        onReload(config)
        return config
    }

    func startWatching() {
        ensureDirectoryExists()
        stopWatching()

        let fd = open(directoryPath, O_EVTONLY)
        guard fd >= 0 else {
            Log.warn("Unable to watch config directory \(directoryPath) (errno \(errno))")
            return
        }
        directoryFD = fd

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: .main
        )
        src.setEventHandler { [weak self] in
            self?.scheduleReloadCheck()
        }
        src.setCancelHandler { [fd] in
            close(fd)
        }
        source = src
        src.resume()
    }

    func stopWatching() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        if let src = source {
            src.cancel()
            source = nil
            directoryFD = -1
        }
    }

    /// Updates `float_bundle_ids` in `config.toml` atomically while preserving other settings.
    func updateFloatBundleIDs(_ transform: ([String]) -> [String]) throws -> PaperStripConfig {
        ensureConfigFileExists()
        let currentText = try String(contentsOfFile: configPath, encoding: .utf8)
        let currentConfig = try PaperStripConfig.parse(toml: currentText)
        let updatedList = transform(currentConfig.rules.floatBundleIDs)

        let serializedList = updatedList.isEmpty
            ? "[]"
            : "[\n" + updatedList.map { "    \"\($0)\"," }.joined(separator: "\n") + "\n]"

        let newText = replaceFloatBundleIDs(in: currentText, replacementList: serializedList)
        // Validate before writing to disk.
        let validated = try PaperStripConfig.parse(toml: newText)
        try newText.write(toFile: configPath, atomically: true, encoding: .utf8)
        lastLoadedContent = newText
        onReload(validated)
        return validated
    }

    private func scheduleReloadCheck() {
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.checkForChange()
        }
        debounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    private func checkForChange() {
        guard let text = try? String(contentsOfFile: configPath, encoding: .utf8) else { return }
        guard text != lastLoadedContent else { return }
        do {
            let parsed = try PaperStripConfig.parse(toml: text)
            lastLoadedContent = text
            Log.info("Hot-reloaded config from \(configPath)")
            onReload(parsed)
        } catch {
            Log.error("Config hot-reload rejected (keeping previous config): \(error.localizedDescription)")
        }
    }

    private func ensureDirectoryExists() {
        try? FileManager.default.createDirectory(
            atPath: directoryPath,
            withIntermediateDirectories: true
        )
    }

    private func ensureConfigFileExists() {
        ensureDirectoryExists()
        if !FileManager.default.fileExists(atPath: configPath) {
            let content = PaperStripConfig.defaultTOMLTemplate()
            do {
                try content.write(toFile: configPath, atomically: true, encoding: .utf8)
                Log.info("Created default config at \(configPath)")
            } catch {
                Log.warn("Could not write default config to \(configPath): \(error.localizedDescription)")
            }
        }
    }

    private func replaceFloatBundleIDs(in source: String, replacementList: String) -> String {
        let pattern = #"(?ms)^(\s*float_bundle_ids\s*=\s*)\[.*?\]"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
           let fullRange = Range(match.range, in: source),
           let prefixRange = Range(match.range(at: 1), in: source)
        {
            let prefix = String(source[prefixRange])
            var copy = source
            copy.replaceSubrange(fullRange, with: prefix + replacementList)
            return copy
        }

        if source.contains("[rules]") {
            return source + "\nfloat_bundle_ids = \(replacementList)\n"
        }
        return source + "\n[rules]\nfloat_bundle_ids = \(replacementList)\n"
    }
}
