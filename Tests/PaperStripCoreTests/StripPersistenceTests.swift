import Foundation
import Testing
@testable import PaperStripCore

@Suite("Strip Persistence & Session Memory")
struct StripPersistenceTests {
    let presets = [0.38195, 0.5, 0.61804]

    @Test("Restores exact column order, width specs, learned constraints, and focus after quit and offscreen rescue")
    func restoreAfterDaemonQuitAndRescue() throws {
        var state = StripState(
            columns: [
                StripColumn(id: 101, widthSpec: .proportion(0.5)),
                StripColumn(id: 102, widthSpec: .fullWidth, previousWidthSpec: .proportion(0.61804)),
                StripColumn(id: 103, widthSpec: .proportion(0.5), knownMaxWidth: 740),
                StripColumn(id: 104, widthSpec: .proportion(0.38195), knownMinWidth: 980),
                StripColumn(id: 105, widthSpec: .appInitial(1100)),
            ],
            focusedID: 103
        )
        let metadata: [WindowID: (bundleID: String, title: String)] = [
            101: ("com.apple.Terminal", "zsh"),
            102: ("com.google.Chrome", "Docs"),
            103: ("com.apple.systempreferences", "System Settings"),
            104: ("com.apple.Music", "Music"),
            105: ("com.tinyspeck.slackmacgap", "Slack"),
        ]

        let memory = StripSessionMemory()
        let snapshot = memory.makeSnapshot(state: state, metadataByID: metadata, now: 1_000)

        // Round-trip through JSON encoding/decoding.
        let encoded = try snapshot.encodeJSON()
        let decoded = try PersistedStripSnapshot.decodeJSON(encoded)
        #expect(decoded == snapshot)
        #expect(decoded.isContentEqual(to: PersistedStripSnapshot(
            savedAt: 9_999,
            columns: decoded.columns,
            focusedIndex: decoded.focusedIndex,
            departed: decoded.departed
        )))

        // Simulate rescueAllWindows pulling parked windows to screen center so frameX order is scrambled.
        let rescuedDiscovered: [WindowIdentity] = [
            WindowIdentity(windowID: 105, bundleID: "com.tinyspeck.slackmacgap", title: "Slack", initialWidth: 1100, frameX: 602),
            WindowIdentity(windowID: 102, bundleID: "com.google.Chrome", title: "Docs", initialWidth: 2304, frameX: 0),
            WindowIdentity(windowID: 101, bundleID: "com.apple.Terminal", title: "zsh", initialWidth: 1144, frameX: 580),
            WindowIdentity(windowID: 104, bundleID: "com.apple.Music", title: "Music", initialWidth: 980, frameX: 662),
            WindowIdentity(windowID: 103, bundleID: "com.apple.systempreferences", title: "System Settings", initialWidth: 740, frameX: 782),
        ]

        var restoredMemory = StripSessionMemory()
        state = restoredMemory.restoreOnStartup(
            snapshot: decoded,
            discovered: rescuedDiscovered,
            defaultWidthMode: .app,
            presets: presets,
            now: 1_005
        )

        #expect(state.columns.map(\.id) == [101, 102, 103, 104, 105])
        #expect(state.focusedID == 103)
        #expect(state.columns[1].widthSpec == .fullWidth)
        #expect(state.columns[1].previousWidthSpec == .proportion(0.61804))
        #expect(state.columns[2].knownMaxWidth == 740)
        #expect(state.columns[3].knownMinWidth == 980)
        #expect(state.columns[4].widthSpec == .appInitial(1100))
    }

    @Test("Restores staggered app launches after reboot into exact original strip slots")
    func staggeredRelaunchAfterReboot() {
        let initialState = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .appInitial(900)),
                StripColumn(id: 2, widthSpec: .proportion(0.5)),
                StripColumn(id: 3, widthSpec: .proportion(0.61804)),
                StripColumn(id: 4, widthSpec: .fullWidth, previousWidthSpec: .proportion(0.5)),
                StripColumn(id: 5, widthSpec: .appInitial(1000)),
            ],
            focusedID: 3
        )
        let meta: [WindowID: (bundleID: String, title: String)] = [
            1: ("com.apple.finder", "Home"),
            2: ("com.apple.Terminal", "Terminal"),
            3: ("com.google.Chrome", "Work"),
            4: ("com.microsoft.VSCode", "PaperStrip"),
            5: ("com.tinyspeck.slackmacgap", "Slack"),
        ]

        var memory = StripSessionMemory()
        let snapshot = memory.makeSnapshot(state: initialState, metadataByID: meta, now: 1_000)

        // 8 hours later after reboot, only Terminal and Slack are open initially (new WindowIDs).
        let startupNow: TimeInterval = 1_000 + 8 * 3600
        let initialDiscovered = [
            WindowIdentity(windowID: 50, bundleID: "com.tinyspeck.slackmacgap", title: "Slack", initialWidth: 1000, frameX: 100),
            WindowIdentity(windowID: 20, bundleID: "com.apple.Terminal", title: "Shell", initialWidth: 900, frameX: 500),
        ]

        var state = memory.restoreOnStartup(
            snapshot: snapshot,
            discovered: initialDiscovered,
            defaultWidthMode: .app,
            presets: presets,
            now: startupNow
        )
        #expect(state.columns.map(\.id) == [20, 50])
        #expect(state.focusedID == 20) // Nearest surviving slot to old focused index 2

        var liveMeta: [WindowID: (bundleID: String, title: String)] = [
            20: ("com.apple.Terminal", "Shell"),
            50: ("com.tinyspeck.slackmacgap", "Slack"),
        ]

        // Staggered launches arrive out of order: VSCode -> Chrome -> Finder.
        let vscode = WindowIdentity(windowID: 40, bundleID: "com.microsoft.VSCode", title: "PaperStrip", initialWidth: 1200, frameX: 300)
        memory.reconcileNewWindows([vscode], into: &state, existingMetadataByID: liveMeta, defaultWidthMode: .app, presets: presets, activeFrontWindowID: nil, wasEmpty: false, now: startupNow + 2)
        liveMeta[40] = (vscode.bundleID, vscode.title)
        #expect(state.columns.map(\.id) == [20, 40, 50])
        #expect(state.columns[1].widthSpec == .fullWidth)

        let chrome = WindowIdentity(windowID: 30, bundleID: "com.google.Chrome", title: "New Tab", initialWidth: 1100, frameX: 300)
        memory.reconcileNewWindows([chrome], into: &state, existingMetadataByID: liveMeta, defaultWidthMode: .app, presets: presets, activeFrontWindowID: nil, wasEmpty: false, now: startupNow + 3)
        liveMeta[30] = (chrome.bundleID, chrome.title)
        #expect(state.columns.map(\.id) == [20, 30, 40, 50])
        #expect(state.columns[1].widthSpec == .proportion(0.61804))

        let finder = WindowIdentity(windowID: 10, bundleID: "com.apple.finder", title: "Desktop", initialWidth: 800, frameX: 300)
        memory.reconcileNewWindows([finder], into: &state, existingMetadataByID: liveMeta, defaultWidthMode: .app, presets: presets, activeFrontWindowID: nil, wasEmpty: false, now: startupNow + 4)
        #expect(state.columns.map(\.id) == [10, 20, 30, 40, 50])
    }

    @Test("Restores a restarted single-window app back into its original slot instead of after focused")
    func singleAppQuitAndReopenRestoresOriginalSlot() {
        var state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .proportion(0.5)),
                StripColumn(id: 2, widthSpec: .proportion(0.61804)),
                StripColumn(id: 3, widthSpec: .proportion(0.5)),
                StripColumn(id: 4, widthSpec: .proportion(0.5)),
            ],
            focusedID: 2
        )
        let meta: [WindowID: (bundleID: String, title: String)] = [
            1: ("com.apple.Terminal", "Terminal"),
            2: ("com.google.Chrome", "GitHub"),
            3: ("com.microsoft.VSCode", "Code"),
            4: ("com.tinyspeck.slackmacgap", "Slack"),
        ]

        var memory = StripSessionMemory()
        memory.recordRemovals(removedIDs: [2], from: state.columns, metadataByID: meta, now: 100)
        state.removeWindow(id: 2)
        state.focus(id: 4)
        #expect(state.columns.map(\.id) == [1, 3, 4])

        // 5 minutes later Chrome restarts with a brand-new WindowID and different title.
        let reopenedChrome = WindowIdentity(
            windowID: 200,
            bundleID: "com.google.Chrome",
            title: "Start Page",
            initialWidth: 1000,
            frameX: 500
        )
        memory.reconcileNewWindows(
            [reopenedChrome],
            into: &state,
            existingMetadataByID: meta,
            defaultWidthMode: .app,
            presets: presets,
            activeFrontWindowID: 200,
            wasEmpty: false,
            now: 400
        )

        #expect(state.columns.map(\.id) == [1, 200, 3, 4])
        #expect(state.columns[1].widthSpec == .proportion(0.61804))
        #expect(state.focusedID == 200)
    }

    @Test("Restores multi-window app restart in both non-adjacent and adjacent slots regardless of reopen order")
    func multiWindowAppRestartPreservesOrder() {
        // Case A: non-adjacent windows matched by title across a batch.
        var state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .proportion(0.5)),
                StripColumn(id: 2, widthSpec: .proportion(0.38195)),
                StripColumn(id: 3, widthSpec: .proportion(0.5)),
                StripColumn(id: 4, widthSpec: .proportion(0.61804)),
                StripColumn(id: 5, widthSpec: .proportion(0.5)),
            ],
            focusedID: 5
        )
        let meta: [WindowID: (bundleID: String, title: String)] = [
            1: ("com.apple.Terminal", "Terminal"),
            2: ("com.google.Chrome", "Docs"),
            3: ("com.microsoft.VSCode", "Code"),
            4: ("com.google.Chrome", "Mail"),
            5: ("com.tinyspeck.slackmacgap", "Slack"),
        ]

        var memory = StripSessionMemory()
        memory.recordRemovals(removedIDs: [2, 4], from: state.columns, metadataByID: meta, now: 100)
        state.removeWindow(id: 2)
        state.removeWindow(id: 4)
        #expect(state.columns.map(\.id) == [1, 3, 5])

        let reopenedBatch = [
            WindowIdentity(windowID: 40, bundleID: "com.google.Chrome", title: "Mail", initialWidth: 1000, frameX: 100),
            WindowIdentity(windowID: 20, bundleID: "com.google.Chrome", title: "Docs", initialWidth: 1000, frameX: 200),
        ]
        memory.reconcileNewWindows(
            reopenedBatch,
            into: &state,
            existingMetadataByID: meta,
            defaultWidthMode: .app,
            presets: presets,
            activeFrontWindowID: nil,
            wasEmpty: false,
            now: 500
        )
        #expect(state.columns.map(\.id) == [1, 20, 3, 40, 5])
        #expect(state.columns[1].widthSpec == .proportion(0.38195))
        #expect(state.columns[3].widthSpec == .proportion(0.61804))

        // Case B: adjacent windows sequentially departed and reopened out of order.
        var adjState = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .proportion(0.5)),
                StripColumn(id: 2, widthSpec: .proportion(0.5)),
                StripColumn(id: 3, widthSpec: .proportion(0.5)),
                StripColumn(id: 4, widthSpec: .proportion(0.5)),
            ],
            focusedID: 1
        )
        let adjMeta: [WindowID: (bundleID: String, title: String)] = [
            1: ("com.apple.Terminal", "T"),
            2: ("com.google.Chrome", "First"),
            3: ("com.microsoft.VSCode", "Second"),
            4: ("com.tinyspeck.slackmacgap", "S"),
        ]

        var adjMemory = StripSessionMemory()
        adjMemory.recordRemovals(removedIDs: [2], from: adjState.columns, metadataByID: adjMeta, now: 100)
        adjState.removeWindow(id: 2)
        adjMemory.recordRemovals(removedIDs: [3], from: adjState.columns, metadataByID: adjMeta, now: 110)
        adjState.removeWindow(id: 3)
        #expect(adjState.columns.map(\.id) == [1, 4])

        // Reopen window 2 first (before 3), then 3.
        let win2 = WindowIdentity(windowID: 20, bundleID: "com.google.Chrome", title: "First", initialWidth: 900, frameX: 0)
        adjMemory.reconcileNewWindows([win2], into: &adjState, existingMetadataByID: adjMeta, defaultWidthMode: .app, presets: presets, activeFrontWindowID: nil, wasEmpty: false, now: 200)
        var adjLiveMeta = adjMeta
        adjLiveMeta[20] = (win2.bundleID, win2.title)

        let win3 = WindowIdentity(windowID: 30, bundleID: "com.microsoft.VSCode", title: "Second", initialWidth: 900, frameX: 0)
        adjMemory.reconcileNewWindows([win3], into: &adjState, existingMetadataByID: adjLiveMeta, defaultWidthMode: .app, presets: presets, activeFrontWindowID: nil, wasEmpty: false, now: 205)

        #expect(adjState.columns.map(\.id) == [1, 20, 30, 4])
    }

    @Test("Restores hidden or minimized window by exact WindowID back to original slot")
    func hiddenWindowUnhideRestoresSlot() {
        var state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .proportion(0.5)),
                StripColumn(id: 2, widthSpec: .proportion(0.61804)),
                StripColumn(id: 3, widthSpec: .proportion(0.5)),
            ],
            focusedID: 2
        )
        let meta: [WindowID: (bundleID: String, title: String)] = [
            1: ("com.apple.Terminal", "Terminal"),
            2: ("com.apple.Notes", "Notes"),
            3: ("com.tinyspeck.slackmacgap", "Slack"),
        ]

        var memory = StripSessionMemory()
        memory.recordRemovals(removedIDs: [2], from: state.columns, metadataByID: meta, now: 100)
        state.removeWindow(id: 2)
        state.focus(id: 3)

        let unhidden = WindowIdentity(windowID: 2, bundleID: "com.apple.Notes", title: "Updated Note", initialWidth: 900, frameX: 100)
        memory.reconcileNewWindows(
            [unhidden],
            into: &state,
            existingMetadataByID: meta,
            defaultWidthMode: .app,
            presets: presets,
            activeFrontWindowID: 2,
            wasEmpty: false,
            now: 100 + 3600
        )

        #expect(state.columns.map(\.id) == [1, 2, 3])
        #expect(state.columns[1].widthSpec == .proportion(0.61804))
    }

    @Test("Does not let an old closed generic window hijack a brand-new Cmd+N window when the app is already open")
    func freshCmdNWindowInsertsAfterFocusedWhenAppAlreadyLive() {
        var state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .proportion(0.5)),
                StripColumn(id: 2, widthSpec: .proportion(0.5)),
                StripColumn(id: 3, widthSpec: .proportion(0.5)),
                StripColumn(id: 4, widthSpec: .proportion(0.5)),
                StripColumn(id: 5, widthSpec: .proportion(0.5)),
            ],
            focusedID: 4
        )
        let meta: [WindowID: (bundleID: String, title: String)] = [
            1: ("com.apple.Terminal", "T"),
            2: ("com.google.Chrome", "New Tab"),
            3: ("com.microsoft.VSCode", "Code"),
            4: ("com.google.Chrome", "New Tab"),
            5: ("com.tinyspeck.slackmacgap", "Slack"),
        ]

        var memory = StripSessionMemory()
        memory.recordRemovals(removedIDs: [4], from: state.columns, metadataByID: meta, now: 100)
        state.removeWindow(id: 4)
        state.focus(id: 5)

        // 10 minutes later (> recentReopenWindow), user opens a fresh generic Chrome window while focused on Slack.
        let freshChrome = WindowIdentity(
            windowID: 60,
            bundleID: "com.google.Chrome",
            title: "New Tab",
            initialWidth: 1000,
            frameX: 200
        )
        memory.reconcileNewWindows(
            [freshChrome],
            into: &state,
            existingMetadataByID: meta,
            defaultWidthMode: .app,
            presets: presets,
            activeFrontWindowID: 60,
            wasEmpty: false,
            now: 700
        )

        // Inserted right after focused Slack (5), not hijacked back between 3 and 5.
        #expect(state.columns.map(\.id) == [1, 2, 3, 5, 60])
    }

    @Test("Appends brand-new windows opened while daemon was stopped and falls back cleanly on unknown schema")
    func startupAppendsNewWindowsAndHandlesUnknownSchema() {
        let saved = PersistedStripSnapshot(
            savedAt: 1_000,
            columns: [
                PersistedColumn(column: StripColumn(id: 10, widthSpec: .proportion(0.5)), bundleID: "com.a", title: "A"),
                PersistedColumn(column: StripColumn(id: 20, widthSpec: .proportion(0.5)), bundleID: "com.b", title: "B"),
            ],
            focusedIndex: 1
        )

        var memory = StripSessionMemory()
        let restored = memory.restoreOnStartup(
            snapshot: saved,
            discovered: [
                WindowIdentity(windowID: 99, bundleID: "com.new", title: "New", initialWidth: 800, frameX: 0),
                WindowIdentity(windowID: 20, bundleID: "com.b", title: "B", initialWidth: 1144, frameX: 500),
                WindowIdentity(windowID: 10, bundleID: "com.a", title: "A", initialWidth: 1144, frameX: 900),
            ],
            defaultWidthMode: .app,
            presets: presets,
            now: 1_010
        )
        #expect(restored.columns.map(\.id) == [10, 20, 99])
        #expect(restored.focusedID == 20)

        // Future schema version falls back to screen-X order without crashing.
        var future = saved
        future.schemaVersion = 999
        let fallback = memory.restoreOnStartup(
            snapshot: future,
            discovered: [
                WindowIdentity(windowID: 20, bundleID: "com.b", title: "B", initialWidth: 1000, frameX: 500),
                WindowIdentity(windowID: 10, bundleID: "com.a", title: "A", initialWidth: 1000, frameX: 100),
            ],
            defaultWidthMode: .app,
            presets: presets,
            now: 1_010
        )
        #expect(fallback.columns.map(\.id) == [10, 20])
    }

    @Test("Resolves stateFilePath with PAPERSTRIP_STATE, XDG_STATE_HOME, and macOS Application Support defaults")
    func stateFilePathResolution() {
        #expect(
            PaperStripPaths.stateFilePath(environment: [:], homeDirectory: "/Users/alice")
                == "/Users/alice/Library/Application Support/paperstrip/state.json"
        )
        #expect(
            PaperStripPaths.stateFilePath(environment: ["XDG_STATE_HOME": "/tmp/xdg"], homeDirectory: "/Users/alice")
                == "/tmp/xdg/paperstrip/state.json"
        )
        #expect(
            PaperStripPaths.stateFilePath(
                environment: ["PAPERSTRIP_STATE": "/custom/state.json", "XDG_STATE_HOME": "/tmp/xdg"],
                homeDirectory: "/Users/alice"
            ) == "/custom/state.json"
        )
    }
}
