import Foundation
import SQLite3

enum ScopeBoundaryTests {
    static func run(in base: URL, eventsAvailable: Bool, check: (String, Bool) -> Void) throws {
        let files = FileManager.default
        let selected = base.appendingPathComponent("selected")
        let state = base.appendingPathComponent("state")
        let internalState = selected.appendingPathComponent("private-state")
        let external = base.appendingPathComponent("outside")
        let sample = base.appendingPathComponent("SampleFiles")
        let nested = selected.appendingPathComponent("plain/deep")
        let package = selected.appendingPathComponent("Example.app")
        let link = selected.appendingPathComponent("link")

        func write(_ file: URL) throws {
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: file)
        }
        try write(nested.appendingPathComponent("ordinary.txt"))
        try write(package.appendingPathComponent("Contents/deep/package-only.txt"))
        try write(external.appendingPathComponent("deep/outside-only.txt"))
        try write(internalState.appendingPathComponent("deep/state-only.txt"))
        try write(sample.appendingPathComponent("sample.txt"))
        try files.createSymbolicLink(at: link, withDestinationURL: external)
        let approved = try approvedSelection(selected, excluding: internalState)
        let root = RootScope(id: 1, path: approved.path, sample: false, volume: "fixture", identity: approved.identity)
        func scan(_ path: String) -> ScanResult {
            scanDirectory(path, root: root, excluded: [internalState.path])
        }
        let complete = scan(selected.path)
        check("scope-full-keeps-ordinary-dir-and-leaves", Set(complete.entries.map(\.name)) ==
              ["plain", "deep", "ordinary.txt", "Example.app", "link"])
        let packageScan = scan(package.appendingPathComponent("Contents/deep").path)
        check("scope-incremental-package-is-leaf", packageScan.scope == package.path &&
              packageScan.entries.count == 1 && packageScan.entries.first?.kind == 2)
        let linkScan = scan(link.appendingPathComponent("deep").path)
        check("scope-incremental-ancestor-symlink-is-leaf", linkScan.scope == link.path &&
              linkScan.entries.count == 1 && linkScan.entries.first?.kind == 3)
        let excluded = scan(internalState.appendingPathComponent("deep").path)
        check("scope-incremental-state-excluded", excluded.scope == internalState.path && excluded.entries.isEmpty)
        check("scope-incremental-ordinary-sibling-visible", scan(nested.path).entries.contains { $0.name == "ordinary.txt" })
        check("scope-reject-outside-and-dot-dot", scan(external.path).entries.isEmpty &&
              scan(selected.path + "/../outside/deep").entries.isEmpty && scan(selected.path + "-sibling").entries.isEmpty)
        check("scope-picker-rejects-symlink-and-state", (try? approvedSelection(link, excluding: internalState)) == nil &&
              (try? approvedSelection(internalState.appendingPathComponent("deep"), excluding: internalState)) == nil)

        // Replace an ancestor after its descendant has already been opened. A pinned directory
        // must be checked on the way back up before any collected entries leave the scanner.
        let swapping = selected.appendingPathComponent("swapping")
        let moved = base.appendingPathComponent("moved")
        try write(swapping.appendingPathComponent("deep/was-inside.txt"))
        var visits = 0
        var didSwap = false
        let swapped = scanDirectory(swapping.appendingPathComponent("deep").path, root: root, cancel: {
            visits += 1
            if visits == 3 {
                do {
                    try files.moveItem(at: swapping, to: moved)
                    try files.createSymbolicLink(at: swapping, withDestinationURL: external)
                    try write(moved.appendingPathComponent("deep/added-after-move.txt"))
                    didSwap = true
                } catch { return true }
            }
            return false
        })
        check("scope-mid-scan-ancestor-replacement-discards-results", didSwap && swapped.scope == swapping.path && swapped.entries.isEmpty)

        // Build the on-disk state an older version would leave, including a forbidden name
        // in both SQLite and the valid, matching-generation snapshot.
        let forbidden = "legacy-leaked.txt"
        var personalID: UInt32 = 0
        do {
            let store = try IndexStore(directory: state)
            try store.addRoot(sample.path, sample: true)
            try store.addRoot(selected.path, sample: false)
            let personal = try store.roots().first { !$0.sample }!
            personalID = personal.id
            let name = FileEntry(root: personal.id, path: package.path + "/Contents/" + forbidden, name: forbidden,
                                 norm: forbidden, kind: 0, modified: 0, dev: 1, ino: 1)
            try store.reconcile(selected.path, root: personal, result: ScanResult(entries: [name], failures: []), event: 0)
            try store.run("DELETE FROM meta WHERE key GLOB 'scope_identity_*'")
            try store.setMeta("initialized", "1")
            try store.setMeta("baseline_complete", "1")
            try store.setMeta("sample_revision", "general-v1")
            _ = try store.writeSnapshot()
        }

        var snapshot: SearchSnapshot?
        var scopes = [RootScope]()
        var status = ""
        var everExposed = false
        func contains(_ name: String) -> Bool {
            let ids = Set(scopes.map(\.id)) // check the raw snapshot, even for disabled roots
            return (snapshot?.search(SearchOptions(text: name, roots: ids))?.total ?? 0) > 0
        }
        // Read-only checkpoint peek: no PRAGMA/CREATE, so it cannot take the
        // writer lock away from the running IndexService.
        func checkpoint() -> String {
            var db: OpaquePointer?
            let path = state.appendingPathComponent("index.sqlite").path
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return "" }
            defer { sqlite3_close(db) }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key='event_id'", -1, &stmt, nil) == SQLITE_OK else { return "" }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return "" }
            return String(cString: text)
        }
        func wait(_ label: String, until predicate: () -> Bool) {
            let deadline = Date().addingTimeInterval(8)
            while !predicate() && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            check(label, predicate())
        }
        func start() -> IndexService {
            snapshot = nil; scopes = []; status = ""
            let service = IndexService(directory: state, sampleRoot: sample.path, sampleRevision: "general-v1")
            service.onUpdate = { roots, current, phase, _ in
                scopes = roots; snapshot = current; status = phase
                if contains(forbidden) || contains("outside-only") || contains("live-package-only") || contains("leak-old.txt") {
                    everExposed = true
                }
            }
            service.start()
            return service
        }
        func stop(_ service: IndexService) {
            var stopped = false
            service.shutdown { stopped = true }
            wait("scope-service-stop", until: { stopped })
        }
        var service = start()
        wait("scope-upgrade-keeps-sample-and-user-location", until: {
            contains("sample.txt") && scopes.contains { $0.id == personalID && $0.needsSelection }
        })
        check("scope-upgrade-never-exposes-legacy-cache", !everExposed && !contains("ordinary.txt"))
        let persisted = try SearchSnapshot(url: state.appendingPathComponent("snapshot.bin"))
        check("scope-upgrade-removes-legacy-cache-on-disk", persisted.search(SearchOptions(text: forbidden, roots: [personalID]))?.total == 0)
        service.addRoot(external, confirming: personalID)
        wait("scope-confirm-wrong-folder-refused", until: { status.contains("请选择提示中的原目录") })
        service.addRoot(selected, confirming: personalID)
        wait("scope-confirm-original-location-resumes-indexing", until: {
            contains("ordinary.txt") && !scopes.contains { $0.needsSelection }
        })
        if eventsAvailable {
            // New contract: a change inside a package leaves the published index
            // unchanged (the package is a leaf), so generation intentionally does
            // not advance. The event_id checkpoint moving proves the event was
            // still consumed and reconciled.
            let before = snapshot!.generation
            let checkpointBefore = checkpoint()
            check("scope-event-checkpoint-readable", !checkpointBefore.isEmpty)
            try write(package.appendingPathComponent("Contents/deep/live-package-only.txt"))
            wait("scope-live-package-event-processed", until: { checkpoint() != checkpointBefore })
            check("scope-live-package-no-generation-bump", snapshot?.generation == before)
            check("scope-live-package-stays-leaf", contains("Example.app") && !contains("live-package-only"))
            try write(nested.appendingPathComponent("live-ordinary.txt"))
            wait("scope-live-sibling-still-updates", until: { contains("live-ordinary.txt") })
            check("scope-live-sibling-bumps-generation", (snapshot?.generation ?? 0) > before)
        }
        stop(service)
        // An older running copy can rewrite a cache with the same generation. Its
        // format must not be trusted, even after this database has been migrated.
        let cacheURL = state.appendingPathComponent("snapshot.bin")
        var legacyCache = try Data(contentsOf: cacheURL)
        legacyCache.replaceSubrange(0..<8, with: "MACIDX02".utf8)
        let oldName = Data("ordinary.txt".utf8)
        while let range = legacyCache.range(of: oldName) {
            legacyCache.replaceSubrange(range, with: "leak-old.txt".utf8)
        }
        try legacyCache.write(to: cacheURL, options: .atomic)
        let legacyReader = try SearchSnapshot(url: cacheURL)
        check("scope-stale-cache-fixture-matches-generation", legacyReader.generation == snapshot?.generation &&
              (legacyReader.search(SearchOptions(text: "leak-old.txt", roots: [personalID]))?.total ?? 0) > 0)
        service = start()
        wait("scope-confirmation-survives-restart", until: { contains("ordinary.txt") && !scopes.contains { $0.needsSelection } })
        check("scope-rejects-old-format-even-with-current-generation", !contains("leak-old.txt") && !everExposed)
        stop(service)

        // Replacing the approved root itself must also invalidate an otherwise current warm cache.
        try files.moveItem(at: selected, to: base.appendingPathComponent("old-selected"))
        try files.createSymbolicLink(at: selected, withDestinationURL: external)
        let badRoot = scan(selected.appendingPathComponent("deep").path)
        check("scope-replaced-symlink-root-refused", badRoot.rootUnavailable && badRoot.entries.isEmpty)
        try files.removeItem(at: selected)
        try write(selected.appendingPathComponent("replacement-root.txt"))
        let changed = scan(selected.path)
        check("scope-replaced-real-root-refused", changed.rootUnavailable && changed.entries.isEmpty)
        service = start()
        wait("scope-restart-quarantines-replaced-root", until: { snapshot != nil && scopes.contains { $0.id == personalID && $0.needsSelection } })
        check("scope-replaced-root-no-old-or-new-results", !contains("ordinary.txt") && !contains("replacement-root.txt"))
        service.addRoot(selected, confirming: personalID)
        wait("scope-explicit-approval-of-replacement", until: { contains("replacement-root.txt") && !contains("ordinary.txt") })
        stop(service)
        check("scope-no-outside-names-in-any-published-snapshot", !everExposed)
    }
}
