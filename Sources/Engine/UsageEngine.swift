import CoreServices
import Foundation
import os

/// Serialized background engine coordinating initial backfill, SQLite rollup queries,
/// and kernel `FSEvents` targeted single-file delta updates (`0.0%` idle CPU, `< 2 ms` live deltas).
public actor UsageEngine {
    private let logger = Logger(subsystem: "io.github.stankela16.milkit", category: "UsageEngine")
    private let home: URL
    private let store: RollupStore
    private var projectMap: [String: String] = [:]
    private var lastSummaryFingerprint: UInt64 = 0
    private var watcher: FSEventsWatcher?
    private var onSnapshot: (@Sendable (_ dashboard: UsageSnapshot, _ widget: UsageSnapshot, _ spendDelta: SpendDeltaEvent?) -> Void)?
    private var providerFilter: ProviderFilter = .all
    private var rangeDays: Int = 30
    private var lastStatus: IngestionStatus = .idle

    // Coalesced dirty paths from kernel FSEvents (eliminates storm scans without starving streaming writes)
    private var pendingPaths = Set<String>()
    private var pendingQuotaRefresh = false
    private var pendingProjectMapReload = false
    private var firstPendingTimestamp: CFAbsoluteTime?
    private var debounceTask: Task<Void, Never>?
    private var scanGeneration: UInt64 = 0
    private var isFullScanInProgress = false

    public init() throws {
        self.home = RealHomeResolver.homeDirectory
        let dbURL = home
            .appendingPathComponent("Library/Application Support/Milkit", isDirectory: true)
            .appendingPathComponent("usage_rollup.sqlite")
        self.store = try RollupStore(dbURL: dbURL)
    }

    public func start(
        onSnapshot: @escaping @Sendable (_ dashboard: UsageSnapshot, _ widget: UsageSnapshot, _ spendDelta: SpendDeltaEvent?) -> Void
    ) async {
        self.onSnapshot = onSnapshot

        // 1. Immediately emit cached snapshots (< 1 ms) so UI paints instantaneously on launch
        emitCurrentSnapshots(spendDelta: nil)

        // 2. Run initial incremental scan (no-op < 10 ms if already indexed; never emits live spend chimes)
        await runFullIncrementalScan(fullProgressEmit: true)

        // 3. Start targeted kernel FSEvents watcher ONLY on token/quota paths
        startWatcher()
    }

    private func emitCurrentSnapshots(spendDelta: SpendDeltaEvent? = nil) {
        let quotas = QuotaReader.readAll(home: home)
        let dash = store.buildSnapshot(
            providerFilter: providerFilter,
            rangeDays: rangeDays,
            quotas: quotas,
            ingestion: lastStatus
        )
        let widget: UsageSnapshot
        if providerFilter == .all && rangeDays == 30 {
            widget = dash
        } else {
            widget = store.buildSnapshot(
                providerFilter: .all,
                rangeDays: 30,
                quotas: quotas,
                ingestion: lastStatus
            )
        }
        onSnapshot?(dash, widget, spendDelta)
    }

    public func updateQuery(provider: ProviderFilter, rangeDays: Int) -> UsageSnapshot {
        self.providerFilter = provider
        self.rangeDays = rangeDays
        let quotas = QuotaReader.readAll(home: home)
        return store.buildSnapshot(
            providerFilter: providerFilter,
            rangeDays: rangeDays,
            quotas: quotas,
            ingestion: lastStatus
        )
    }

    public func dayBreakdown(for day: DayActivity) -> DayDetailBreakdown {
        store.dayBreakdown(for: day, providerFilter: providerFilter)
    }

    public func fetchProjectDetail(
        project: String,
        rangeDays: Int,
        provider: ProviderFilter
    ) -> ProjectDetailBreakdown {
        store.fetchProjectDetail(project: project, rangeDays: rangeDays, provider: provider)
    }

    public func reloadForMidnightRollover() {
        emitCurrentSnapshots(spendDelta: nil)
    }

    public func refreshNow() async {
        await runFullIncrementalScan(fullProgressEmit: false)
    }

    public func rebuildIndex() async {
        scanGeneration &+= 1
        debounceTask?.cancel()
        debounceTask = nil
        firstPendingTimestamp = nil
        pendingPaths.removeAll()
        pendingQuotaRefresh = false
        pendingProjectMapReload = false
        do {
            try store.resetAll()
            await runFullIncrementalScan(fullProgressEmit: true)
        } catch {
            logger.error("Failed to reset rollup index: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Project Map & Live Re-Attribution

    @discardableResult
    private func reloadProjectMapAndReattributeIfNeeded(force: Bool) -> Bool {
        let fp = Self.computeSummaryFingerprint(home: home)
        guard force || projectMap.isEmpty || fp != lastSummaryFingerprint else {
            return false
        }
        let newMap = AntigravityProjectMapLoader.loadMap(home: home)
        let mapChanged = (newMap != projectMap)
        projectMap = newMap
        lastSummaryFingerprint = fp

        guard mapChanged || force else { return false }
        do {
            let reattributed = try store.reattributeGeneralSessions(newMap)
            return reattributed > 0
        } catch {
            logger.error("Failed re-attributing general sessions: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - Targeted FSEvents Watcher

    private func startWatcher() {
        let watchPaths = Self.discoverWatchPaths(home: home)
        guard !watchPaths.isEmpty else { return }

        watcher = FSEventsWatcher(paths: watchPaths, latency: 0.55) { [weak self] changedPaths in
            guard let self else { return }
            let relevant = changedPaths.filter { Self.isRelevantEventPath($0) }
            guard !relevant.isEmpty else { return }
            Task { await self.enqueueChangedPaths(relevant) }
        }
        watcher?.start()
    }

    private func enqueueChangedPaths(_ paths: [String]) {
        var accepted = false
        for raw in paths {
            if raw.hasSuffix(".claude.json") || raw.contains(".quota_cache") {
                pendingQuotaRefresh = true
                accepted = true
            } else if raw.hasSuffix("conversation_summaries.db") || raw.hasSuffix("conversation_summaries.db-wal") {
                pendingProjectMapReload = true
                accepted = true
            } else if raw.hasSuffix(".jsonl") {
                pendingPaths.insert(raw)
                accepted = true
            } else if raw.hasSuffix(".db-wal") {
                pendingPaths.insert(String(raw.dropLast(4))) // map .db-wal -> .db
                accepted = true
            } else if raw.hasSuffix(".db") {
                pendingPaths.insert(raw)
                accepted = true
            }
        }
        guard accepted else { return }

        // Debounce rapid bursts by 650ms idle, but cap total wait at 1.8s so continuous streaming
        // never starves live spend animations.
        let now = CFAbsoluteTimeGetCurrent()
        if firstPendingTimestamp == nil {
            firstPendingTimestamp = now
        }
        let age = now - (firstPendingTimestamp ?? now)
        if debounceTask != nil && age >= 1.8 {
            return
        }

        debounceTask?.cancel()
        let delayMs = age >= 1.8 ? 50 : Int(min(650.0, max(50.0, (1.8 - age) * 1000.0)))
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled else { return }
            await self?.processPendingDeltas()
        }
    }

    private func processPendingDeltas() async {
        let paths = pendingPaths
        let refreshQuotas = pendingQuotaRefresh
        let reloadMap = pendingProjectMapReload
        pendingPaths.removeAll()
        pendingQuotaRefresh = false
        pendingProjectMapReload = false
        firstPendingTimestamp = nil
        debounceTask = nil

        guard !paths.isEmpty || refreshQuotas || reloadMap else { return }
        let t0 = CFAbsoluteTimeGetCurrent()

        var anyChanged = false
        var mergedDelta = BatchSpendDelta()

        let hasUnknownAgyConv = paths.contains { rawPath in
            guard rawPath.hasSuffix(".db"), rawPath.contains("/conversations/") else { return false }
            let convId = URL(fileURLWithPath: rawPath).deletingPathExtension().lastPathComponent
            return projectMap[convId] == nil
        }

        if reloadProjectMapAndReattributeIfNeeded(force: reloadMap || hasUnknownAgyConv) {
            anyChanged = true
        }

        let claudeRoot = RealHomeResolver.claudeConfigDirectory
            .appendingPathComponent("projects")
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        let codexRoot = RealHomeResolver.codexHomeDirectory
            .appendingPathComponent("sessions")
            .resolvingSymlinksInPath()
            .standardizedFileURL.path

        for rawPath in paths {
            autoreleasepool {
                let url = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL
                let path = url.path

                if path.hasSuffix(".jsonl") && (path.hasPrefix(claudeRoot + "/") || path == claudeRoot) {
                    let existing = store.cursor(for: path)
                    if let res = ClaudeJSONLParser.parseIncremental(fileURL: url, existingCursor: existing) {
                        do {
                            let delta = try store.saveBatch(records: res.records, cursor: res.cursor)
                            mergedDelta.merge(delta)
                            if !delta.isEmpty || !res.records.isEmpty { anyChanged = true }
                        } catch {
                            let fileName = url.lastPathComponent
                            logger.error("Failed saving Claude delta for \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        }
                    }
                } else if path.hasSuffix(".jsonl") && (path.hasPrefix(codexRoot + "/") || path == codexRoot) {
                    let existing = store.cursor(for: path)
                    if let res = CodexJSONLParser.parseIncremental(fileURL: url, existingCursor: existing) {
                        do {
                            let delta = try store.saveBatch(records: res.records, cursor: res.cursor)
                            mergedDelta.merge(delta)
                            if !delta.isEmpty || !res.records.isEmpty { anyChanged = true }
                        } catch {
                            let fileName = url.lastPathComponent
                            logger.error("Failed saving Codex delta for \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        }
                    }
                } else if path.hasSuffix(".db") && path.contains("/conversations/") {
                    let source = Self.sourceName(forAntigravityPath: path)
                    let existing = store.cursor(for: path)
                    if let res = AntigravityDBParser.parseIncremental(
                        dbURL: url,
                        sourceName: source,
                        projectMap: projectMap,
                        existingCursor: existing
                    ) {
                        do {
                            let delta = try store.saveBatch(records: res.records, cursor: res.cursor)
                            mergedDelta.merge(delta)
                            if !delta.isEmpty || !res.records.isEmpty { anyChanged = true }
                        } catch {
                            let fileName = url.lastPathComponent
                            logger.error("Failed saving Antigravity delta for \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        }
                    }
                }
            }
        }

        guard anyChanged || refreshQuotas else { return }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        lastStatus = IngestionStatus(
            isBackfilling: isFullScanInProgress ? lastStatus.isBackfilling : false,
            filesProcessed: isFullScanInProgress ? lastStatus.filesProcessed : lastStatus.filesTotal,
            filesTotal: lastStatus.filesTotal,
            claudeFileCount: lastStatus.claudeFileCount,
            codexFileCount: lastStatus.codexFileCount,
            agyDBCount: lastStatus.agyDBCount,
            lastDeltaMs: elapsedMs,
            lastUpdated: Date()
        )
        let spendEvent = mergedDelta.toSpendDeltaEvent()
        emitCurrentSnapshots(spendDelta: spendEvent)
    }

    // MARK: - Full Incremental Scan (Cold Start & Manual Refresh)

    private func runFullIncrementalScan(fullProgressEmit: Bool) async {
        scanGeneration &+= 1
        let myGeneration = scanGeneration
        isFullScanInProgress = true
        defer {
            if myGeneration == scanGeneration {
                isFullScanInProgress = false
            }
        }
        let t0 = CFAbsoluteTimeGetCurrent()

        var anyChanged = reloadProjectMapAndReattributeIfNeeded(force: true)

        let (merged, claudeCount, codexCount, agyCount) = Self.discoverSourcesSorted(home: home)
        let totalCount = merged.count
        var processed = 0

        func emitIfNeeded(force: Bool = false) {
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            lastStatus = IngestionStatus(
                isBackfilling: fullProgressEmit && processed < totalCount,
                filesProcessed: processed,
                filesTotal: totalCount,
                claudeFileCount: claudeCount,
                codexFileCount: codexCount,
                agyDBCount: agyCount,
                lastDeltaMs: force ? elapsedMs : lastStatus.lastDeltaMs,
                lastUpdated: Date()
            )
            guard force || (fullProgressEmit && (processed == 12 || processed % 60 == 0)) else { return }
            // Never emit live SpendDeltaEvent during cold backfill or manual full scan
            emitCurrentSnapshots(spendDelta: nil)
        }

        for item in merged {
            guard myGeneration == scanGeneration else { return }
            autoreleasepool {
                switch item {
                case .claude(let url, _):
                    let existing = store.cursor(for: url.path)
                    if let result = ClaudeJSONLParser.parseIncremental(fileURL: url, existingCursor: existing) {
                        do {
                            try store.saveBatch(records: result.records, cursor: result.cursor)
                            if !result.records.isEmpty { anyChanged = true }
                        } catch {
                            logger.error("Failed saving Claude batch: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                case .codex(let url, _):
                    let existing = store.cursor(for: url.path)
                    if let result = CodexJSONLParser.parseIncremental(fileURL: url, existingCursor: existing) {
                        do {
                            try store.saveBatch(records: result.records, cursor: result.cursor)
                            if !result.records.isEmpty { anyChanged = true }
                        } catch {
                            logger.error("Failed saving Codex batch: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                case .agy(let url, let source, _):
                    let existing = store.cursor(for: url.path)
                    if let result = AntigravityDBParser.parseIncremental(
                        dbURL: url,
                        sourceName: source,
                        projectMap: projectMap,
                        existingCursor: existing
                    ) {
                        do {
                            try store.saveBatch(records: result.records, cursor: result.cursor)
                            if !result.records.isEmpty { anyChanged = true }
                        } catch {
                            logger.error("Failed saving Antigravity batch: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                }
            }
            processed += 1
            emitIfNeeded()
            if processed % 20 == 0 {
                await Task.yield()
                guard myGeneration == scanGeneration else { return }
            }
        }

        guard myGeneration == scanGeneration else { return }
        _ = anyChanged
        emitIfNeeded(force: true)
    }

    // MARK: - Discovery Helpers (Nonisolated, Single C stat() Per File)

    private enum DiscoveredSource: Sendable {
        case claude(url: URL, mtimeSec: Int64)
        case codex(url: URL, mtimeSec: Int64)
        case agy(url: URL, source: String, mtimeSec: Int64)

        var mtimeSec: Int64 {
            switch self {
            case .claude(_, let t), .codex(_, let t), .agy(_, _, let t): t
            }
        }
    }

    private static nonisolated func discoverSourcesSorted(home: URL) -> ([DiscoveredSource], Int, Int, Int) {
        let fm = FileManager.default
        var items: [DiscoveredSource] = []
        var claudeCount = 0
        var codexCount = 0
        var agyCount = 0

        let canonicalHome = home.resolvingSymlinksInPath().standardizedFileURL

        let claudeRoot = RealHomeResolver.claudeConfigDirectory
            .appendingPathComponent("projects")
            .resolvingSymlinksInPath()
            .standardizedFileURL
        if let enumerator = fm.enumerator(
            at: claudeRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            while let obj = enumerator.nextObject() {
                if let rawURL = obj as? URL, rawURL.pathExtension == "jsonl" {
                    let url = rawURL.standardizedFileURL
                    items.append(.claude(url: url, mtimeSec: fastMtimeSec(url.path)))
                    claudeCount += 1
                }
            }
        }

        let codexRoot = RealHomeResolver.codexHomeDirectory
            .appendingPathComponent("sessions")
            .resolvingSymlinksInPath()
            .standardizedFileURL
        if let enumerator = fm.enumerator(
            at: codexRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            while let obj = enumerator.nextObject() {
                if let rawURL = obj as? URL, rawURL.pathExtension == "jsonl" {
                    let url = rawURL.standardizedFileURL
                    items.append(.codex(url: url, mtimeSec: fastMtimeSec(url.path)))
                    codexCount += 1
                }
            }
        }

        let profilesRoot = canonicalHome
            .appendingPathComponent("AntigravityProfiles")
            .resolvingSymlinksInPath()
            .standardizedFileURL
        if let profiles = try? fm.contentsOfDirectory(at: profilesRoot, includingPropertiesForKeys: nil) {
            for prof in profiles where prof.lastPathComponent.hasPrefix("Profile") {
                let pname = prof.lastPathComponent.lowercased()
                for sub in ["home/.gemini/antigravity", "home/.gemini/antigravity-ide", "home/.gemini/antigravity-cli"] {
                    let convDir = prof
                        .appendingPathComponent(sub)
                        .appendingPathComponent("conversations")
                        .resolvingSymlinksInPath()
                        .standardizedFileURL
                    if let dbs = try? fm.contentsOfDirectory(at: convDir, includingPropertiesForKeys: nil) {
                        for rawDB in dbs where rawDB.pathExtension == "db" {
                            let db = rawDB.standardizedFileURL
                            items.append(.agy(url: db, source: "agy-\(pname)", mtimeSec: fastDBMtimeSec(db.path)))
                            agyCount += 1
                        }
                    }
                }
            }
        }
        for sub in [".gemini/antigravity", ".gemini/antigravity-ide", ".gemini/antigravity-cli"] {
            let convDir = canonicalHome
                .appendingPathComponent(sub)
                .appendingPathComponent("conversations")
                .resolvingSymlinksInPath()
                .standardizedFileURL
            if let dbs = try? fm.contentsOfDirectory(at: convDir, includingPropertiesForKeys: nil) {
                for rawDB in dbs where rawDB.pathExtension == "db" {
                    let db = rawDB.standardizedFileURL
                    items.append(.agy(url: db, source: "agy-default", mtimeSec: fastDBMtimeSec(db.path)))
                    agyCount += 1
                }
            }
        }

        // Schwartzian sort: zero syscalls inside comparator; active WAL DBs sort first!
        items.sort { $0.mtimeSec > $1.mtimeSec }
        return (items, claudeCount, codexCount, agyCount)
    }

    private static nonisolated func discoverWatchPaths(home: URL) -> [String] {
        let fm = FileManager.default
        var seen = Set<String>()
        var paths: [String] = []

        func addWatchPath(_ rawPath: String) {
            guard fm.fileExists(atPath: rawPath) else { return }
            let canonical = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL.path
            // Avoid redundant child watches when an ancestor directory is already watched
            if paths.contains(where: { canonical == $0 || canonical.hasPrefix($0 + "/") }) {
                return
            }
            if seen.insert(canonical).inserted {
                paths.append(canonical)
            }
        }

        let canonicalHome = home.resolvingSymlinksInPath().standardizedFileURL.path
        let claudeConfigDir = RealHomeResolver.claudeConfigDirectory.resolvingSymlinksInPath().standardizedFileURL

        // Watch CLAUDE_CONFIG_DIR itself (when distinct from ~) so atomic renames of .claude.json trigger events
        if claudeConfigDir.path != canonicalHome {
            addWatchPath(claudeConfigDir.path)
        }
        addWatchPath(claudeConfigDir.appendingPathComponent("projects").path)
        addWatchPath(claudeConfigDir.appendingPathComponent(".claude.json").path)
        addWatchPath(home.appendingPathComponent(".claude.json").path)

        let codexSessions = RealHomeResolver.codexHomeDirectory.appendingPathComponent("sessions").path
        addWatchPath(codexSessions)

        let profilesRoot = home.appendingPathComponent("AntigravityProfiles")
        if let entries = try? fm.contentsOfDirectory(at: profilesRoot, includingPropertiesForKeys: nil) {
            for entry in entries {
                let name = entry.lastPathComponent
                if name.hasPrefix(".quota_cache") && name.hasSuffix(".json") {
                    addWatchPath(entry.path)
                } else if name.hasPrefix("Profile") {
                    if let profEntries = try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil) {
                        for pe in profEntries {
                            let peName = pe.lastPathComponent
                            if peName.hasPrefix(".quota_cache") && peName.hasSuffix(".json") {
                                addWatchPath(pe.path)
                            }
                        }
                    }
                    for sub in ["home/.gemini/antigravity", "home/.gemini/antigravity-ide", "home/.gemini/antigravity-cli"] {
                        let base = entry.appendingPathComponent(sub)
                        // Watch parent dir so conversation_summaries.db-wal, conversations/, and .quota_cache* are always caught
                        addWatchPath(base.path)
                        addWatchPath(base.appendingPathComponent("conversations").path)
                        addWatchPath(base.appendingPathComponent("conversation_summaries.db").path)
                    }
                }
            }
        }
        for sub in [".gemini/antigravity", ".gemini/antigravity-ide", ".gemini/antigravity-cli"] {
            let base = home.appendingPathComponent(sub)
            addWatchPath(base.path)
            addWatchPath(base.appendingPathComponent("conversations").path)
            addWatchPath(base.appendingPathComponent("conversation_summaries.db").path)
        }
        return paths
    }

    private static nonisolated func isRelevantEventPath(_ path: String) -> Bool {
        if path.hasSuffix(".jsonl") {
            return path.contains("/projects/") || path.contains("/sessions/")
        }
        if path.hasSuffix(".db") || path.hasSuffix(".db-wal") {
            return path.contains("/conversations/") || path.contains("conversation_summaries.db")
        }
        if path.hasSuffix("/.claude.json") || path.contains(".quota_cache") {
            return true
        }
        return false
    }

    private static nonisolated func computeSummaryFingerprint(home: URL) -> UInt64 {
        let summaryPaths = AntigravityProjectMapLoader.summaryPaths(home: home)
        var hash: UInt64 = 14_695_981_039_346_656_037 // FNV-1a 64-bit offset basis
        @inline(__always)
        func mix(_ value: UInt64) {
            hash ^= value
            hash &*= 1_099_511_628_211
        }
        for dbPath in summaryPaths.sorted() {
            for candidate in [dbPath, dbPath + "-wal"] {
                var st = stat()
                if stat(candidate, &st) == 0 {
                    mix(UInt64(bitPattern: Int64(st.st_mtimespec.tv_sec)))
                    mix(UInt64(bitPattern: Int64(st.st_mtimespec.tv_nsec)))
                    mix(UInt64(bitPattern: Int64(st.st_size)))
                } else {
                    mix(0)
                }
            }
        }
        return hash
    }

    private static nonisolated func sourceName(forAntigravityPath path: String) -> String {
        if let range = path.range(of: "/AntigravityProfiles/") {
            let after = path[range.upperBound...]
            if let slash = after.firstIndex(of: "/") {
                return "agy-\(after[..<slash].lowercased())"
            }
        }
        return "agy-default"
    }

    private static nonisolated func fastMtimeSec(_ path: String) -> Int64 {
        var st = stat()
        guard stat(path, &st) == 0 else { return 0 }
        return Int64(st.st_mtimespec.tv_sec)
    }

    private static nonisolated func fastDBMtimeSec(_ path: String) -> Int64 {
        max(fastMtimeSec(path), fastMtimeSec(path + "-wal"))
    }
}

/// Thin Sendable wrapper around CoreServices FSEvents stream (kernel-level, 0.0% idle CPU).
private final class FSEventsWatcher: @unchecked Sendable {
    private let paths: [String]
    private let latency: CFTimeInterval
    private let callback: @Sendable ([String]) -> Void
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "io.github.stankela16.milkit.fsevents", qos: .utility)

    init(paths: [String], latency: CFTimeInterval, callback: @escaping @Sendable ([String]) -> Void) {
        self.paths = paths
        self.latency = latency
        self.callback = callback
    }

    func start() {
        var ctx = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagUseCFTypes
        )
        let cb: FSEventStreamCallback = { _, info, _, eventPaths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<FSEventsWatcher>.fromOpaque(info).takeUnretainedValue()
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            guard let changed = cfPaths as? [String], !changed.isEmpty else { return }
            watcher.callback(changed)
        }
        guard let ref = FSEventStreamCreate(
            nil,
            cb,
            &ctx,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            flags
        ) else { return }

        self.stream = ref
        FSEventStreamSetDispatchQueue(ref, queue)
        FSEventStreamStart(ref)
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
