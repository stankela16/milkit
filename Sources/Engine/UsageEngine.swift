import CoreServices
import Foundation
import os

/// Serialized background engine coordinating initial backfill, SQLite rollup queries,
/// and kernel `FSEvents` targeted single-file delta updates (`0.0%` idle CPU, `< 2 ms` live deltas).
public actor UsageEngine {
    private let logger = Logger(subsystem: "io.github.stankela16.milkit", category: "UsageEngine")
    private let home: URL
    private let overridesURL: URL
    private let store: RollupStore
    private var customDataDirectories: [URL]
    private var projectMap: [String: String] = [:]
    private var lastSummaryFingerprint: UInt64 = 0
    private var watcher: FSEventsWatcher?
    private var activeWatchPaths: [String] = []
    private var claudeQuotaWatcher: SingleFileRenameWatcher?
    private var overridesWatcher: SingleFileRenameWatcher?
    private var lastCompactionTimestamp: CFAbsoluteTime?
    private var onSnapshot: (@Sendable (
        _ dashboard: UsageSnapshot,
        _ widget: UsageSnapshot,
        _ spendDelta: SpendDeltaEvent?,
        _ queryGeneration: UInt64,
        _ snapshotSeq: UInt64
    ) -> Void)?
    private var providerFilter: ProviderFilter = .all
    private var rangeDays: Int = 30
    private var queryGeneration: UInt64 = 0
    private var snapshotSeq: UInt64 = 0
    private var lastStatus: IngestionStatus = .idle

    // Coalesced dirty paths from kernel FSEvents (eliminates storm scans without starving streaming writes)
    private var pendingPaths = Set<String>()
    private var pendingQuotaRefresh = false
    private var pendingProjectMapReload = false
    private var pendingPricingReload = false
    private var firstPendingTimestamp: CFAbsoluteTime?
    nonisolated(unsafe) private var debounceTask: Task<Void, Never>?
    private var scanGeneration: UInt64 = 0
    private var isFullScanInProgress = false

    deinit {
        debounceTask?.cancel()
    }

    public init(customDataDirectories: [URL] = []) throws {
        let resolvedHome = RealHomeResolver.homeDirectory
        let dbURL = resolvedHome
            .appendingPathComponent("Library/Application Support/Milkit", isDirectory: true)
            .appendingPathComponent("usage_rollup.sqlite")
        try self.init(home: resolvedHome, dbURL: dbURL, customDataDirectories: customDataDirectories)
    }

    internal init(home: URL, dbURL: URL, overridesURL: URL? = nil, customDataDirectories: [URL] = []) throws {
        self.home = home
        let resolvedOverridesURL = overridesURL
            ?? dbURL.deletingLastPathComponent().appendingPathComponent("pricing_overrides.json")
        self.overridesURL = resolvedOverridesURL
        self.customDataDirectories = Self.sanitizeCustomDataDirectories(customDataDirectories, home: home)
        PricingCatalog.reloadOverrides(from: resolvedOverridesURL)
        self.store = try RollupStore(dbURL: dbURL, pricingFingerprint: PricingCatalog.currentFingerprint)
    }

    public func start(
        onSnapshot: @escaping @Sendable (
            _ dashboard: UsageSnapshot,
            _ widget: UsageSnapshot,
            _ spendDelta: SpendDeltaEvent?,
            _ queryGeneration: UInt64,
            _ snapshotSeq: UInt64
        ) -> Void
    ) async {
        self.onSnapshot = onSnapshot

        // 1. Immediately emit cached snapshots (< 1 ms) so UI paints instantaneously on launch
        emitCurrentSnapshots(spendDelta: nil)

        // 2. Start targeted kernel watchers BEFORE full scan so live writes to already-scanned
        //    files during cold backfill are never missed (chimes are suppressed while scanning)
        startWatcher()

        // 3. Run initial incremental scan (no-op < 10 ms if already indexed; never emits live spend chimes)
        await runFullIncrementalScan(fullProgressEmit: true)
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
        snapshotSeq &+= 1
        onSnapshot?(dash, widget, spendDelta, queryGeneration, snapshotSeq)
    }

    public func updateQuery(
        provider: ProviderFilter,
        rangeDays: Int,
        generation: UInt64
    ) -> (snapshot: UsageSnapshot, sequence: UInt64)? {
        guard !Task.isCancelled, generation >= queryGeneration else {
            return nil
        }
        self.queryGeneration = generation
        self.providerFilter = provider
        self.rangeDays = rangeDays
        let quotas = QuotaReader.readAll(home: home)
        let snap = store.buildSnapshot(
            providerFilter: providerFilter,
            rangeDays: rangeDays,
            quotas: quotas,
            ingestion: lastStatus
        )
        snapshotSeq &+= 1
        return (snap, snapshotSeq)
    }

    public func dayBreakdown(for day: DayActivity, provider: ProviderFilter? = nil) -> DayDetailBreakdown {
        store.dayBreakdown(for: day, providerFilter: provider ?? providerFilter)
    }

    public func fetchProjectDetail(
        project: String,
        rangeDays: Int,
        provider: ProviderFilter
    ) -> ProjectDetailBreakdown {
        store.fetchProjectDetail(project: project, rangeDays: rangeDays, provider: provider)
    }

    public func reloadForMidnightRollover() {
        refreshWatchersIfNeeded()
        emitCurrentSnapshots(spendDelta: nil)
    }

    public func refreshNow() async {
        await runFullIncrementalScan(fullProgressEmit: false)
    }

    /// Lightweight drift check (~10 stat calls) that re-arms FSEvents and scans only if brand-new watch directories appeared.
    public func reconcileWatchPathsIfNeeded() async {
        let before = Set(activeWatchPaths)
        refreshWatchersIfNeeded()
        let after = Set(activeWatchPaths)
        if !after.subtracting(before).isEmpty {
            await runFullIncrementalScan(fullProgressEmit: false)
        }
    }

    public func setCustomDataDirectories(_ urls: [URL]) async {
        let sanitized = Self.sanitizeCustomDataDirectories(urls, home: home)
        let oldSet = Set(customDataDirectories.map(\.path))
        let newSet = Set(sanitized.map(\.path))
        guard oldSet != newSet else { return }
        let removedAny = !oldSet.subtracting(newSet).isEmpty
        self.customDataDirectories = sanitized
        refreshWatchersIfNeeded()
        if removedAny {
            await rebuildIndex()
        } else {
            await runFullIncrementalScan(fullProgressEmit: false)
        }
    }

    internal func watchedPathsForTesting() -> [String] {
        activeWatchPaths
    }

    @discardableResult
    internal func compactHistoryForTesting(now: Date = Date(), retentionDays: Int = 45) -> Int {
        (try? store.compactColdDedupeState(now: now, retentionDays: retentionDays)) ?? 0
    }

    public func rebuildIndex() async {
        scanGeneration &+= 1
        debounceTask?.cancel()
        debounceTask = nil
        firstPendingTimestamp = nil
        pendingPaths.removeAll()
        pendingQuotaRefresh = false
        pendingProjectMapReload = false
        pendingPricingReload = false
        do {
            PricingCatalog.reloadOverrides(from: overridesURL)
            try store.resetAll()
            _ = try? store.syncPricingFingerprint(PricingCatalog.currentFingerprint)
            await runFullIncrementalScan(fullProgressEmit: true)
        } catch {
            logger.error("Failed to reset rollup index: \(error.localizedDescription)")
        }
    }

    // MARK: - Project Map & Live Re-Attribution

    @discardableResult
    private func reloadProjectMapAndReattributeIfNeeded(
        forceReload: Bool,
        forceReattribute: Bool
    ) -> Bool {
        let fp = Self.computeSummaryFingerprint(home: home)
        guard forceReload || projectMap.isEmpty || fp != lastSummaryFingerprint else {
            return false
        }
        let newMap = AntigravityProjectMapLoader.loadMap(home: home)
        let mapChanged = (newMap != projectMap)
        projectMap = newMap
        lastSummaryFingerprint = fp

        guard mapChanged || forceReattribute else { return false }
        do {
            let reattributed = try store.reattributeGeneralSessions(newMap)
            return reattributed > 0
        } catch {
            logger.error("Failed re-attributing general sessions: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Targeted FSEvents Watcher

    private func startWatcher() {
        watcher?.stop()
        watcher = nil
        activeWatchPaths = []
        claudeQuotaWatcher?.stop()
        claudeQuotaWatcher = nil
        overridesWatcher?.stop()
        overridesWatcher = nil

        // Watch ~/.claude.json via rename-aware DispatchSource (never watch ~ via FSEvents)
        let claudeJsonPath = home.appendingPathComponent(".claude.json").standardizedFileURL.path
        let quotaWatcher = SingleFileRenameWatcher(path: claudeJsonPath) { [weak self] changedPath in
            guard let self else { return }
            Task { await self.enqueueChangedPaths([changedPath]) }
        }
        quotaWatcher.start()
        claudeQuotaWatcher = quotaWatcher

        // Watch offline pricing_overrides.json (watches dedicated parent dir while missing and notifies on delete)
        let ovPath = overridesURL.standardizedFileURL.path
        let ovWatcher = SingleFileRenameWatcher(
            path: ovPath,
            notifyOnFinalDelete: true,
            watchParentWhenMissing: true
        ) { [weak self] changedPath in
            guard let self else { return }
            Task { await self.enqueueChangedPaths([changedPath]) }
        }
        ovWatcher.start()
        overridesWatcher = ovWatcher

        refreshWatchersIfNeeded()
    }

    /// Re-evaluates watch roots dynamically so newly installed tools, newly created Antigravity profiles,
    /// or updated custom data folders arm FSEvents immediately without restarting Milkit.
    private func refreshWatchersIfNeeded() {
        let extraRootPaths = customDataDirectories.map(\.path)
        let discovered = Self.discoverWatchPaths(home: home, extraRoots: customDataDirectories)
        if discovered != activeWatchPaths {
            watcher?.stop()
            watcher = nil
            activeWatchPaths = discovered
            if !discovered.isEmpty {
                let fsWatcher = FSEventsWatcher(paths: discovered, latency: 0.55) { [weak self] changedPaths in
                    guard let self else { return }
                    let relevant = changedPaths.filter { Self.isRelevantEventPath($0, extraRootPaths: extraRootPaths) }
                    guard !relevant.isEmpty else { return }
                    Task { await self.enqueueChangedPaths(relevant) }
                }
                fsWatcher.start()
                watcher = fsWatcher
            }
        }
        claudeQuotaWatcher?.rearmIfIdle()
        overridesWatcher?.rearmIfIdle()
    }

    private func enqueueChangedPaths(_ paths: [String]) {
        var accepted = false
        let ovStdPath = overridesURL.standardizedFileURL.path
        for raw in paths {
            let std = URL(fileURLWithPath: raw).standardizedFileURL.path
            if std == ovStdPath || raw.hasSuffix("/pricing_overrides.json") {
                pendingPricingReload = true
                accepted = true
            } else if raw.hasSuffix(".claude.json") || raw.contains(".quota_cache") {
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
        let reloadPricing = pendingPricingReload
        pendingPaths.removeAll()
        pendingQuotaRefresh = false
        pendingProjectMapReload = false
        pendingPricingReload = false
        firstPendingTimestamp = nil
        debounceTask = nil

        guard !paths.isEmpty || refreshQuotas || reloadMap || reloadPricing else { return }
        if reloadPricing {
            PricingCatalog.reloadOverrides(from: overridesURL)
            do {
                if try store.syncPricingFingerprint(PricingCatalog.currentFingerprint) {
                    await runFullIncrementalScan(fullProgressEmit: true)
                    return
                }
                emitCurrentSnapshots(spendDelta: nil)
            } catch {
                logger.error("Failed syncing pricing fingerprint: \(error.localizedDescription)")
                pendingPricingReload = true
                return
            }
        }
        let t0 = CFAbsoluteTimeGetCurrent()

        var anyChanged = false
        var mergedDelta = BatchSpendDelta()
        var sawClaudeDelta = false

        if reloadProjectMapAndReattributeIfNeeded(forceReload: reloadMap, forceReattribute: false) {
            anyChanged = true
        }

        let claudeCfg = RealHomeResolver.claudeConfigDirectory(home: home)
        let claudeRawRoot = claudeCfg
            .appendingPathComponent("projects")
            .standardizedFileURL.path
        let claudeRoot = claudeCfg
            .appendingPathComponent("projects")
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        let codexCfg = RealHomeResolver.codexHomeDirectory(home: home)
        let codexRawRoot = codexCfg
            .appendingPathComponent("sessions")
            .standardizedFileURL.path
        let codexRoot = codexCfg
            .appendingPathComponent("sessions")
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        let extraRootPaths = customDataDirectories.map(\.path)

        for rawPath in paths {
            autoreleasepool {
                let rawStdPath = URL(fileURLWithPath: rawPath).standardizedFileURL.path
                let url = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL
                let path = url.path

                let underCustomRoot = extraRootPaths.contains { root in
                    path == root || path.hasPrefix(root + "/") || rawStdPath == root || rawStdPath.hasPrefix(root + "/")
                }

                var isClaude = rawStdPath.hasSuffix(".jsonl") && (
                    path.hasPrefix(claudeRoot + "/") || path == claudeRoot ||
                    rawStdPath.hasPrefix(claudeRoot + "/") || rawStdPath.hasPrefix(claudeRawRoot + "/")
                )
                var isCodex = !isClaude && rawStdPath.hasSuffix(".jsonl") && (
                    path.hasPrefix(codexRoot + "/") || path == codexRoot ||
                    rawStdPath.hasPrefix(codexRoot + "/") || rawStdPath.hasPrefix(codexRawRoot + "/")
                )
                var isAgy = rawStdPath.hasSuffix(".db") && (
                    path.contains("/conversations/") || rawStdPath.contains("/conversations/")
                )

                if underCustomRoot && !isClaude && !isCodex && !isAgy {
                    switch Self.classifyCustomSourceFile(url) {
                    case .claude: isClaude = true
                    case .codex: isCodex = true
                    case .agy: isAgy = true
                    case nil: break
                    }
                }

                if isClaude {
                    sawClaudeDelta = true
                    let existing = store.cursor(for: path)
                    if let res = ClaudeJSONLParser.parseIncremental(fileURL: url, existingCursor: existing) {
                        do {
                            let delta = try store.saveBatch(records: res.records, cursor: res.cursor)
                            mergedDelta.merge(delta)
                            if !delta.isEmpty || !res.records.isEmpty { anyChanged = true }
                        } catch {
                            let fileName = url.lastPathComponent
                            logger.error("Failed saving Claude delta for \(fileName): \(error.localizedDescription)")
                        }
                    }
                } else if isCodex {
                    let existing = store.cursor(for: path)
                    if let res = CodexJSONLParser.parseIncremental(fileURL: url, existingCursor: existing) {
                        do {
                            let delta = try store.saveBatch(records: res.records, cursor: res.cursor)
                            mergedDelta.merge(delta)
                            if !delta.isEmpty || !res.records.isEmpty { anyChanged = true }
                        } catch {
                            let fileName = url.lastPathComponent
                            logger.error("Failed saving Codex delta for \(fileName): \(error.localizedDescription)")
                        }
                    }
                } else if isAgy {
                    let sourceHint = rawStdPath.contains("/AntigravityProfiles/") ? rawStdPath : path
                    let source = Self.sourceName(forAntigravityPath: sourceHint)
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
                            logger.error("Failed saving Antigravity delta for \(fileName): \(error.localizedDescription)")
                        }
                    }
                }
            }
        }

        if sawClaudeDelta {
            claudeQuotaWatcher?.rearmIfIdle()
        }
        refreshWatchersIfNeeded()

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
        // Suppress live spend bursts/chimes while a full scan or rebuildIndex() is in progress
        let spendEvent = isFullScanInProgress ? nil : mergedDelta.toSpendDeltaEvent()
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

        // Sync offline pricing overrides & catalog fingerprint before scanning
        PricingCatalog.reloadOverrides(from: overridesURL)
        do {
            _ = try store.syncPricingFingerprint(PricingCatalog.currentFingerprint)
        } catch {
            logger.error("Failed syncing pricing fingerprint before scan: \(error.localizedDescription)")
            return
        }

        // Re-arm FSEvents dynamically if newly created provider/profile directories appeared since launch
        refreshWatchersIfNeeded()

        var anyChanged = reloadProjectMapAndReattributeIfNeeded(forceReload: true, forceReattribute: true)

        let (merged, claudeCount, codexCount, agyCount) = Self.discoverSourcesSorted(
            home: home,
            extraRoots: customDataDirectories
        )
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
                            logger.error("Failed saving Claude batch: \(error.localizedDescription)")
                        }
                    }
                case .codex(let url, _):
                    let existing = store.cursor(for: url.path)
                    if let result = CodexJSONLParser.parseIncremental(fileURL: url, existingCursor: existing) {
                        do {
                            try store.saveBatch(records: result.records, cursor: result.cursor)
                            if !result.records.isEmpty { anyChanged = true }
                        } catch {
                            logger.error("Failed saving Codex batch: \(error.localizedDescription)")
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
                            logger.error("Failed saving Antigravity batch: \(error.localizedDescription)")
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

        // Periodic bounded compaction of cold historical dedupe_state rows (at most once every 6 hours)
        let nowTs = CFAbsoluteTimeGetCurrent()
        if lastCompactionTimestamp == nil || (nowTs - (lastCompactionTimestamp ?? 0)) >= 21_600 {
            lastCompactionTimestamp = nowTs
            _ = try? store.compactColdDedupeState()
        }

        refreshWatchersIfNeeded()
        emitIfNeeded(force: true)
    }

    // MARK: - Discovery Helpers (Nonisolated, Single C stat() Per File)

    private enum CustomSourceKind: Sendable {
        case claude
        case codex
        case agy(source: String)
    }

    /// Validates a user-supplied extra watch/data directory, rejecting overly broad system/home roots.
    public static nonisolated func validateCustomDataDirectory(
        _ rawURL: URL,
        home: URL = RealHomeResolver.homeDirectory
    ) -> URL? {
        var isDir: ObjCBool = false
        let canonical = rawURL.resolvingSymlinksInPath().standardizedFileURL
        guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &isDir),
              isDir.boolValue else {
            return nil
        }
        let canonicalHome = home.resolvingSymlinksInPath().standardizedFileURL.path
        let userLibrary = canonicalHome + "/Library"
        let userAppSupport = userLibrary + "/Application Support"
        let milkitAppSupport = userAppSupport + "/Milkit"
        let forbiddenExact: Set<String> = [
            "/", "/Users", "/System", "/Library", "/Applications", "/Volumes",
            "/private", "/var", "/tmp", "/private/tmp", "/private/var", "/dev",
            "/etc", "/private/etc", "/cores",
            "/System/Volumes", "/System/Volumes/Data", "/System/Volumes/Data/Users",
            canonicalHome, userLibrary, userAppSupport, milkitAppSupport
        ]
        if forbiddenExact.contains(canonical.path)
            || canonical.path.hasPrefix("/dev/")
            || canonical.path.hasPrefix("/System/Library/")
            || canonical.path.hasPrefix(milkitAppSupport + "/") {
            return nil
        }
        return canonical
    }

    internal static nonisolated func sanitizeCustomDataDirectories(_ urls: [URL], home: URL) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for url in urls {
            guard let valid = validateCustomDataDirectory(url, home: home) else { continue }
            if seen.insert(valid.path).inserted {
                result.append(valid)
            }
        }
        return result
    }

    private static nonisolated func classifyCustomSourceFile(_ url: URL) -> CustomSourceKind? {
        let ext = url.pathExtension.lowercased()
        let path = url.path
        if ext == "db" {
            if path.contains("/conversations/") || url.deletingLastPathComponent().lastPathComponent == "conversations" {
                return .agy(source: sourceName(forAntigravityPath: path))
            }
            return nil
        }
        guard ext == "jsonl" else { return nil }
        let name = url.lastPathComponent
        if name.hasPrefix("rollout-") || path.contains("/sessions/") {
            return .codex
        }
        if path.contains("/projects/") {
            return .claude
        }

        // Fast 8 KB read-only regular-file head probe for flat custom log folders
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0,
              let fp = fopen(path, "rb") else {
            return nil
        }
        defer { fclose(fp) }
        var buf = [UInt8](repeating: 0, count: 8192)
        let n = fread(&buf, 1, buf.count, fp)
        guard n > 0 else { return nil }
        let snippet = String(decoding: buf.prefix(n), as: UTF8.self)
        if snippet.contains("\"session_meta\"") || snippet.contains("\"token_count\"") || snippet.contains("\"turn_context\"") {
            return .codex
        }
        if snippet.contains("\"assistant\"") || snippet.contains("\"requestId\"") || snippet.contains("\"cache_read_input_tokens\"") {
            return .claude
        }
        return nil
    }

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

    private static nonisolated func discoverSourcesSorted(
        home: URL,
        extraRoots: [URL] = []
    ) -> ([DiscoveredSource], Int, Int, Int) {
        let fm = FileManager.default
        var items: [DiscoveredSource] = []
        var seenPaths = Set<String>()
        var claudeCount = 0
        var codexCount = 0
        var agyCount = 0

        let canonicalHome = home.resolvingSymlinksInPath().standardizedFileURL

        let claudeRoot = RealHomeResolver.claudeConfigDirectory(home: home)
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
                    let url = rawURL.resolvingSymlinksInPath().standardizedFileURL
                    if seenPaths.insert(url.path).inserted {
                        items.append(.claude(url: url, mtimeSec: fastMtimeSec(url.path)))
                        claudeCount += 1
                    }
                }
            }
        }

        let codexRoot = RealHomeResolver.codexHomeDirectory(home: home)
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
                    let url = rawURL.resolvingSymlinksInPath().standardizedFileURL
                    if seenPaths.insert(url.path).inserted {
                        items.append(.codex(url: url, mtimeSec: fastMtimeSec(url.path)))
                        codexCount += 1
                    }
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
                            let db = rawDB.resolvingSymlinksInPath().standardizedFileURL
                            if seenPaths.insert(db.path).inserted {
                                items.append(.agy(url: db, source: "agy-\(pname)", mtimeSec: fastDBMtimeSec(db.path)))
                                agyCount += 1
                            }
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
                    let db = rawDB.resolvingSymlinksInPath().standardizedFileURL
                    if seenPaths.insert(db.path).inserted {
                        items.append(.agy(url: db, source: "agy-default", mtimeSec: fastDBMtimeSec(db.path)))
                        agyCount += 1
                    }
                }
            }
        }

        for extraRoot in extraRoots {
            guard let enumerator = fm.enumerator(
                at: extraRoot,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            while let obj = enumerator.nextObject() {
                guard let rawURL = obj as? URL else { continue }
                let ext = rawURL.pathExtension.lowercased()
                guard ext == "jsonl" || ext == "db" else { continue }
                let url = rawURL.resolvingSymlinksInPath().standardizedFileURL
                guard !seenPaths.contains(url.path),
                      let kind = classifyCustomSourceFile(url) else { continue }
                seenPaths.insert(url.path)
                switch kind {
                case .claude:
                    items.append(.claude(url: url, mtimeSec: fastMtimeSec(url.path)))
                    claudeCount += 1
                case .codex:
                    items.append(.codex(url: url, mtimeSec: fastMtimeSec(url.path)))
                    codexCount += 1
                case .agy(let src):
                    items.append(.agy(url: url, source: src, mtimeSec: fastDBMtimeSec(url.path)))
                    agyCount += 1
                }
            }
        }

        // Schwartzian sort: zero syscalls inside comparator; active WAL DBs sort first!
        items.sort { $0.mtimeSec > $1.mtimeSec }
        return (items, claudeCount, codexCount, agyCount)
    }

    internal static nonisolated func discoverWatchPaths(home: URL, extraRoots: [URL] = []) -> [String] {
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
        let claudeConfigDir = RealHomeResolver.claudeConfigDirectory(home: home).resolvingSymlinksInPath().standardizedFileURL

        // Watch CLAUDE_CONFIG_DIR itself (when distinct from ~) so atomic renames of .claude.json and creation of projects/ trigger events.
        // Never watch ~ directly via FSEvents; ~/.claude.json is monitored by SingleFileRenameWatcher instead.
        if claudeConfigDir.path != canonicalHome {
            addWatchPath(claudeConfigDir.path)
        }
        addWatchPath(claudeConfigDir.appendingPathComponent("projects").path)

        let codexHomeDir = RealHomeResolver.codexHomeDirectory(home: home).resolvingSymlinksInPath().standardizedFileURL
        if codexHomeDir.path != canonicalHome {
            addWatchPath(codexHomeDir.path)
        }
        addWatchPath(codexHomeDir.appendingPathComponent("sessions").path)

        // Watch ~/AntigravityProfiles as a directory so atomic renames/creations of .quota_cache*.json
        // and all Profile*/home/.gemini/antigravity* subdirectories are reliably caught.
        let profilesRoot = home.appendingPathComponent("AntigravityProfiles")
        addWatchPath(profilesRoot.path)
        if let entries = try? fm.contentsOfDirectory(at: profilesRoot, includingPropertiesForKeys: nil) {
            for entry in entries where entry.lastPathComponent.hasPrefix("Profile") {
                for sub in ["home/.gemini/antigravity", "home/.gemini/antigravity-ide", "home/.gemini/antigravity-cli"] {
                    let base = entry.appendingPathComponent(sub)
                    // Deduped automatically unless symlinked outside ~/AntigravityProfiles
                    addWatchPath(base.path)
                    addWatchPath(base.appendingPathComponent("conversations").path)
                }
            }
        }
        for sub in [".gemini/antigravity", ".gemini/antigravity-ide", ".gemini/antigravity-cli"] {
            let base = home.appendingPathComponent(sub)
            addWatchPath(base.path)
            addWatchPath(base.appendingPathComponent("conversations").path)
        }
        for extra in extraRoots {
            addWatchPath(extra.path)
        }
        return paths
    }

    private static nonisolated func isRelevantEventPath(_ path: String, extraRootPaths: [String] = []) -> Bool {
        if path.hasSuffix(".jsonl") {
            if path.contains("/projects/") || path.contains("/sessions/") {
                return true
            }
            if !extraRootPaths.isEmpty {
                let std = URL(fileURLWithPath: path).standardizedFileURL.path
                if extraRootPaths.contains(where: { std == $0 || std.hasPrefix($0 + "/") }) {
                    return true
                }
            }
            return false
        }
        if path.hasSuffix(".db") || path.hasSuffix(".db-wal") {
            return path.contains("/conversations/") || path.contains("conversation_summaries.db")
        }
        if path.hasSuffix("/.claude.json") || path.contains(".quota_cache") || path.hasSuffix("/pricing_overrides.json") {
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
internal final class FSEventsWatcher: @unchecked Sendable {
    private final class CallbackBox: Sendable {
        let callback: @Sendable ([String]) -> Void
        init(_ callback: @escaping @Sendable ([String]) -> Void) {
            self.callback = callback
        }
    }

    private let paths: [String]
    private let latency: CFTimeInterval
    private let callbackBox: CallbackBox
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "io.github.stankela16.milkit.fsevents", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()

    init(paths: [String], latency: CFTimeInterval, callback: @escaping @Sendable ([String]) -> Void) {
        self.paths = paths
        self.latency = latency
        self.callbackBox = CallbackBox(callback)
        self.queue.setSpecific(key: queueKey, value: 1)
    }

    func start() {
        stop()
        guard !paths.isEmpty else { return }

        var ctx = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(callbackBox).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                let retained = Unmanaged<CallbackBox>.fromOpaque(info).retain()
                return UnsafeRawPointer(retained.toOpaque())
            },
            release: { info in
                guard let info else { return }
                Unmanaged<CallbackBox>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagUseCFTypes
        )
        let cb: FSEventStreamCallback = { _, info, _, eventPaths, _, _ in
            guard let info else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue()
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            guard let changed = cfPaths as? [String], !changed.isEmpty else { return }
            box.callback(changed)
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

    func stop() {
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        if DispatchQueue.getSpecific(key: queueKey) == nil {
            queue.sync {}
        }
    }

    deinit {
        stop()
    }
}

/// Kernel `DispatchSource` watcher for a single file (such as `~/.claude.json`) that survives
/// atomic temp-file renames without watching the entire home directory via FSEvents.
private final class SingleFileRenameWatcher: @unchecked Sendable {
    private let path: String
    private let notifyOnFinalDelete: Bool
    private let watchParentWhenMissing: Bool
    private let callback: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "io.github.stankela16.milkit.filewatch", qos: .utility)
    private var source: DispatchSourceFileSystemObject?
    private var parentDirSource: DispatchSourceFileSystemObject?
    private var rearmWorkItem: DispatchWorkItem?
    private var isStopped = false

    init(
        path: String,
        notifyOnFinalDelete: Bool = false,
        watchParentWhenMissing: Bool = false,
        callback: @escaping @Sendable (String) -> Void
    ) {
        self.path = path
        self.notifyOnFinalDelete = notifyOnFinalDelete
        self.watchParentWhenMissing = watchParentWhenMissing
        self.callback = callback
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.attachLocked(notifyOnAttach: false)
        }
    }

    func rearmIfIdle() {
        queue.async { [weak self] in
            guard let self, !self.isStopped, self.source == nil, self.rearmWorkItem == nil else { return }
            self.attachLocked(notifyOnAttach: true)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isStopped = true
            self.rearmWorkItem?.cancel()
            self.rearmWorkItem = nil
            self.parentDirSource?.cancel()
            self.parentDirSource = nil
            self.source?.cancel()
            self.source = nil
        }
    }

    private func attachParentWatcherIfNeededLocked() {
        guard !isStopped, watchParentWhenMissing, source == nil, parentDirSource == nil else { return }
        let parentPath = (path as NSString).deletingLastPathComponent
        guard !parentPath.isEmpty else { return }
        let dirFD = open(parentPath, O_EVTONLY)
        guard dirFD >= 0 else { return }

        let dirSrc = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: dirFD,
            eventMask: [.write, .extend, .rename, .delete, .revoke],
            queue: queue
        )
        dirSrc.setCancelHandler {
            close(dirFD)
        }
        dirSrc.setEventHandler { [weak self] in
            guard let self, !self.isStopped else { return }
            let flags = self.parentDirSource?.data ?? []
            if flags.contains(.delete) || flags.contains(.revoke) || flags.contains(.rename) {
                self.parentDirSource?.cancel()
                self.parentDirSource = nil
                return
            }
            if access(self.path, F_OK) == 0 {
                self.attachLocked(notifyOnAttach: true)
            }
        }
        parentDirSource = dirSrc
        dirSrc.resume()
    }

    private func attachLocked(notifyOnAttach: Bool) {
        guard !isStopped else { return }
        source?.cancel()
        source = nil

        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else {
            attachParentWatcherIfNeededLocked()
            return
        }

        parentDirSource?.cancel()
        parentDirSource = nil

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .attrib, .extend, .revoke],
            queue: queue
        )
        src.setCancelHandler {
            close(fd)
        }
        src.setEventHandler { [weak self] in
            guard let self, !self.isStopped else { return }
            let flags = self.source?.data ?? []
            if flags.contains(.rename) || flags.contains(.delete) || flags.contains(.revoke) {
                self.source?.cancel()
                self.source = nil
                self.scheduleRearmLocked(attempt: 0)
            } else {
                self.callback(self.path)
            }
        }
        self.source = src
        src.resume()
        if notifyOnAttach {
            callback(path)
        }
    }

    private func scheduleRearmLocked(attempt: Int) {
        rearmWorkItem?.cancel()
        rearmWorkItem = nil
        guard !isStopped else { return }
        guard attempt < 6 else {
            if source == nil {
                attachParentWatcherIfNeededLocked()
                if notifyOnFinalDelete {
                    callback(path)
                }
            }
            return
        }
        let delay: TimeInterval = attempt < 2 ? 0.25 : 0.6
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped else { return }
            self.rearmWorkItem = nil
            self.attachLocked(notifyOnAttach: true)
            if self.source == nil {
                self.scheduleRearmLocked(attempt: attempt + 1)
            }
        }
        rearmWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    deinit {
        isStopped = true
        rearmWorkItem?.cancel()
        rearmWorkItem = nil
        parentDirSource?.cancel()
        parentDirSource = nil
        source?.cancel()
        source = nil
    }
}
