import Darwin
import Foundation
import PaperStripCore

/// Thread-safe, atomic JSON persistence for `PersistedStripSnapshot`.
/// Normal updates are written off `@MainActor` on a utility queue; shutdown flushes synchronously.
final class StateStore: @unchecked Sendable {
    let statePath: String
    private let queue = DispatchQueue(label: "io.github.paperstrip.state", qos: .utility)
    private let lock = NSLock()
    private var lastSavedSnapshot: PersistedStripSnapshot?

    init(statePath: String = PaperStripPaths.stateFilePath()) {
        self.statePath = statePath
    }

    func load() -> PersistedStripSnapshot? {
        guard FileManager.default.fileExists(atPath: statePath) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: statePath))
            let snapshot = try PersistedStripSnapshot.decodeJSON(data)
            lock.lock()
            lastSavedSnapshot = snapshot
            lock.unlock()
            return snapshot
        } catch {
            Log.warn("Ignoring unreadable strip state at \(statePath): \(error.localizedDescription)")
            return nil
        }
    }

    func saveAsync(_ snapshot: PersistedStripSnapshot) {
        queue.async { [weak self] in
            self?.writeIfChanged(snapshot)
        }
    }

    func saveSync(_ snapshot: PersistedStripSnapshot) {
        queue.sync {
            writeIfChanged(snapshot)
        }
    }

    private func writeIfChanged(_ snapshot: PersistedStripSnapshot) {
        lock.lock()
        let isSame = lastSavedSnapshot.map { $0.isContentEqual(to: snapshot) } ?? false
        lock.unlock()
        if isSame {
            return
        }

        do {
            let url = URL(fileURLWithPath: statePath)
            let parentDir = url.deletingLastPathComponent().path
            try FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true
            )
            let data = try snapshot.encodeJSON()
            try data.write(to: url, options: .atomic)
            chmod(statePath, 0o600)

            lock.lock()
            lastSavedSnapshot = snapshot
            lock.unlock()
        } catch {
            Log.error("Failed to persist strip state to \(statePath): \(error.localizedDescription)")
        }
    }
}
