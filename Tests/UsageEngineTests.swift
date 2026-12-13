import SQLite3
import XCTest
@testable import Milkit

final class UsageEngineTests: XCTestCase {

    func testPricingCatalogAndFallbackEstimation() {
        let opus = PricingCatalog.pricing(for: "claude-opus-5-5")
        XCTAssertFalse(opus.isEstimated)
        let (cost, saved) = opus.computeCost(input: 1_000_000, output: 100_000, cacheRead: 1_000_000, cacheCreate: 0)
        // 5.0 + 2.5 + 0.5 = 8.0 ; saved = 5.0 - 0.5 = 4.5
        XCTAssertEqual(cost, 8.0, accuracy: 0.001)
        XCTAssertEqual(saved, 4.5, accuracy: 0.001)

        let unknown = PricingCatalog.pricing(for: "brand-new-model-x9")
        XCTAssertTrue(unknown.isEstimated)
        let (uCost, _) = unknown.computeCost(input: 1_000_000, output: 0, cacheRead: 0, cacheCreate: 0)
        XCTAssertGreaterThan(uCost, 0)
    }

    func testRollupStoreMonotonicDeduplication() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = try RollupStore(dbURL: tmp)
        let today = LocalDateFormatting.dayAndHour(from: Date())
        let cursor = FileCursor(path: "/tmp/a.jsonl", inode: 1, byteOffset: 100, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 1)

        // First streaming chunk: 100 output tokens
        let rec1 = UsageRecord(
            dedupeKey: "cc:msg1:req1",
            day: today.day,
            hour: today.hour,
            provider: "claude",
            source: "claude-code",
            model: "claude-opus-5-5",
            project: "milkit",
            sessionId: "s1",
            inputTokens: 1000,
            outputTokens: 100,
            cacheReadTokens: 5000,
            cacheCreateTokens: 0,
            costUSD: 0.01,
            cacheSavedUSD: 0.02,
            isEstimated: false
        )
        // Duplicate + expanded streaming chunk: 250 output tokens (delta should be +150, NOT +250!)
        let rec2 = UsageRecord(
            dedupeKey: "cc:msg1:req1",
            day: today.day,
            hour: today.hour,
            provider: "claude",
            source: "claude-code",
            model: "claude-opus-5-5",
            project: "milkit",
            sessionId: "s1",
            inputTokens: 1000,
            outputTokens: 250,
            cacheReadTokens: 5000,
            cacheCreateTokens: 0,
            costUSD: 0.025,
            cacheSavedUSD: 0.02,
            isEstimated: false
        )

        try store.saveBatch(records: [rec1, rec2], cursor: cursor)
        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle)
        XCTAssertEqual(snap.today.inputTokens, 1000)
        XCTAssertEqual(snap.today.outputTokens, 250)
        XCTAssertEqual(snap.today.cacheReadTokens, 5000)
        XCTAssertEqual(snap.today.costUSD, 0.025, accuracy: 0.0001)
    }

    func testQuotaItemAutoResetAndStaleLabel() {
        let expired = QuotaItem(
            id: "q1",
            label: "Claude 5h",
            sublabel: "Session",
            provider: .claude,
            usedFraction: 0.85,
            resetsAt: Date().addingTimeInterval(-300),
            fetchedAt: Date().addingTimeInterval(-7200),
            isAvailable: true
        )
        XCTAssertTrue(expired.isExpired)
        XCTAssertEqual(expired.effectiveUsedPercent, 0)
        XCTAssertNil(expired.staleLabel)

        let stale = QuotaItem(
            id: "q2",
            label: "AGY P4",
            sublabel: "Ultra",
            provider: .antigravity,
            usedFraction: 0.42,
            resetsAt: Date().addingTimeInterval(3600),
            fetchedAt: Date().addingTimeInterval(-5400),
            isAvailable: true
        )
        XCTAssertFalse(stale.isExpired)
        XCTAssertEqual(stale.effectiveUsedPercent, 42)
        XCTAssertTrue(stale.isStale)
        XCTAssertEqual(stale.staleLabel, "90m ago")
    }

    func testProjectNormalizerAndDirectoryPaths() {
        XCTAssertEqual(
            ProjectNormalizer.fromClaudeFolderName("-Users-alice-Developer-milkit"),
            "milkit"
        )
        XCTAssertEqual(
            ProjectNormalizer.fromClaudeFolderName("-Users-bob-workspace-nebula-api"),
            "nebula-api"
        )
        XCTAssertEqual(
            ProjectNormalizer.fromDirectoryPath("/Users/alice/src/swift-canvas"),
            "swift-canvas"
        )
    }

    func testClaudeJSONLSubagentAttributionAnd1hCachePricing() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-cc-test-\(UUID().uuidString)", isDirectory: true)
        let subagentDir = tmpRoot
            .appendingPathComponent("-Users-alice-Developer-nebula-api", isDirectory: true)
            .appendingPathComponent("parent-session-42", isDirectory: true)
            .appendingPathComponent("subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: subagentDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let fileURL = subagentDir.appendingPathComponent("agent-a1.jsonl")
        let line = """
        {"type":"assistant","requestId":"req-1","sessionId":"parent-session-42","cwd":"/Users/alice/src/real-cwd-repo","timestamp":"2026-11-26T12:00:00Z","message":{"id":"msg-1","model":"claude-haiku-5-5","usage":{"input_tokens":1000000,"output_tokens":100000,"cache_read_input_tokens":0,"cache_creation_input_tokens":500000,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":500000}}}}
        """ + "\n"
        try line.write(to: fileURL, atomically: true, encoding: .utf8)

        let parsed = ClaudeJSONLParser.parseIncremental(fileURL: fileURL, existingCursor: nil)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.records.count, 1)
        let rec = try XCTUnwrap(parsed?.records.first)
        XCTAssertEqual(rec.project, "real-cwd-repo")
        XCTAssertNotEqual(rec.project, "subagents")
        XCTAssertEqual(rec.sessionId, "cc:parent-session-42")
        XCTAssertFalse(rec.isEstimated)
        // claude-haiku-5-5: 1M in ($1.0) + 100k out ($0.5) + 500k 1h cache write (2.0x * $1.0 * 0.5 = $1.0) = $2.50
        XCTAssertEqual(rec.costUSD, 2.50, accuracy: 0.001)
    }

    func testPricingCatalogSuffixStrippingAndCodexModels() {
        XCTAssertEqual(PricingCatalog.normalizeModelName("model-high-20260901"), "model")
        XCTAssertEqual(PricingCatalog.normalizeModelName("gemini-2.5-pro-high-20260901"), "gemini-2.5-pro")
        let haiku5 = PricingCatalog.pricing(for: "claude-haiku-5-5-20260901")
        XCTAssertFalse(haiku5.isEstimated)
        XCTAssertEqual(haiku5.inputPerMillion, 1.0, accuracy: 0.001)

        let codex = PricingCatalog.pricing(for: "gpt-5.3-codex")
        XCTAssertFalse(codex.isEstimated)
        XCTAssertEqual(codex.inputPerMillion, 1.25, accuracy: 0.001)
        XCTAssertEqual(codex.outputPerMillion, 10.0, accuracy: 0.001)
    }

    func testDayBreakdownCountsDistinctSessions() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-breakdown-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = try RollupStore(dbURL: tmp)
        let today = LocalDateFormatting.dayAndHour(from: Date())
        let cursor = FileCursor(path: "/tmp/b.jsonl", inode: 2, byteOffset: 200, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 2)
        let r1 = UsageRecord(
            dedupeKey: "k1", day: today.day, hour: today.hour,
            provider: "claude", source: "claude-code", model: "claude-sonnet-4-5",
            project: "nebula-api", sessionId: "s1",
            inputTokens: 1000, outputTokens: 200, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 0.10, cacheSavedUSD: 0, isEstimated: false
        )
        let r2 = UsageRecord(
            dedupeKey: "k2", day: today.day, hour: today.hour,
            provider: "claude", source: "claude-code", model: "claude-sonnet-4-5",
            project: "nebula-api", sessionId: "s2",
            inputTokens: 1000, outputTokens: 200, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 0.15, cacheSavedUSD: 0, isEstimated: false
        )
        try store.saveBatch(records: [r1, r2], cursor: cursor)
        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle)
        let detail = store.dayBreakdown(for: snap.today, providerFilter: .all)
        XCTAssertEqual(detail.projects.first?.sessions, 2)
    }

    func testCodexJSONLParserExtractsProjectModelAndCachedTokens() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-codex-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("rollout-2026-11-26.jsonl")
        let content = """
        {"timestamp":"2026-11-26T14:00:00Z","type":"session_meta","payload":{"id":"codex-sess-1","cwd":"/Users/alice/Developer/milkit"}}
        {"timestamp":"2026-11-26T14:00:01Z","type":"turn_context","payload":{"model":"gpt-5.3-codex"}}
        {"timestamp":"2026-11-26T14:00:05Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000000,"cached_input_tokens":400000,"output_tokens":100000},"total_token_usage":{"total_tokens":1100000}}}}
        """ + "\n"
        try content.write(to: fileURL, atomically: true, encoding: .utf8)

        let parsed = CodexJSONLParser.parseIncremental(fileURL: fileURL, existingCursor: nil)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.records.count, 1)
        let rec = try XCTUnwrap(parsed?.records.first)
        XCTAssertEqual(rec.provider, ProviderKind.codex.rawValue)
        XCTAssertEqual(rec.project, "milkit")
        XCTAssertEqual(rec.model, "gpt-5.3-codex")
        XCTAssertEqual(rec.inputTokens, 600_000)
        XCTAssertEqual(rec.cacheReadTokens, 400_000)
        XCTAssertEqual(rec.outputTokens, 100_000)
        XCTAssertFalse(rec.isEstimated)
        // 0.6M * $1.25 ($0.75) + 0.4M * $0.125 ($0.05) + 0.1M * $10 ($1.00) = $1.80
        XCTAssertEqual(rec.costUSD, 1.80, accuracy: 0.001)
    }

    func testFastISO8601ParserMatchesFoundation() {
        let samples = [
            "2026-11-25T07:09:45.676Z",
            "2026-11-26T15:45:00Z",
            "2026-11-26T16:45:00+01:00"
        ]
        let ref = ISO8601DateFormatter()
        ref.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let refBasic = ISO8601DateFormatter()
        refBasic.formatOptions = [.withInternetDateTime]

        for s in samples {
            let parsed = LocalDateFormatting.parseISO8601(s)
            let expected = ref.date(from: s) ?? refBasic.date(from: s)
            XCTAssertNotNil(parsed)
            XCTAssertNotNil(expected)
            XCTAssertEqual(parsed!.timeIntervalSince1970, expected!.timeIntervalSince1970, accuracy: 0.002)
        }
    }

    func testCodexDuplicateTotalTokensWithNewTimestampIsDeduplicated() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-codex-dedupe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("rollout-2026-11-26.jsonl")
        let content = """
        {"timestamp":"2026-11-26T14:00:00Z","type":"session_meta","payload":{"id":"codex-sess-dup","cwd":"/Users/alice/Developer/milkit"}}
        {"timestamp":"2026-11-26T14:00:01Z","type":"turn_context","payload":{"model":"gpt-5.3-codex"}}
        {"timestamp":"2026-11-26T14:00:05Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000000,"cached_input_tokens":400000,"output_tokens":100000},"total_token_usage":{"total_tokens":1100000}}}}
        {"timestamp":"2026-11-26T14:00:09Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000000,"cached_input_tokens":400000,"output_tokens":100000},"total_token_usage":{"total_tokens":1100000}}}}
        """ + "\n"
        try content.write(to: fileURL, atomically: true, encoding: .utf8)

        let parsed = try XCTUnwrap(CodexJSONLParser.parseIncremental(fileURL: fileURL, existingCursor: nil))
        XCTAssertEqual(parsed.records.count, 2)
        XCTAssertEqual(parsed.records[0].dedupeKey, "codex:codex-sess-dup:total:1100000")
        XCTAssertEqual(parsed.records[1].dedupeKey, parsed.records[0].dedupeKey)

        let dbURL = tmpDir.appendingPathComponent("milkit-dedupe.sqlite")
        let store = try RollupStore(dbURL: dbURL)
        try store.saveBatch(records: parsed.records, cursor: parsed.cursor)
        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 30, quotas: [], ingestion: .idle)
        let proj = try XCTUnwrap(snap.projects.first(where: { $0.project == "milkit" }))
        XCTAssertEqual(proj.totalTokens, 1_100_000)
        XCTAssertEqual(proj.costUSD, 1.80, accuracy: 0.001)
    }

    func testMultiDaySessionCountsOncePerProject() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-multiday-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = try RollupStore(dbURL: tmp)
        let now = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now
        let d1 = LocalDateFormatting.dayAndHour(from: yesterday)
        let d2 = LocalDateFormatting.dayAndHour(from: now)
        let cursor = FileCursor(path: "/tmp/multiday.jsonl", inode: 9, byteOffset: 300, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 9)

        let r1 = UsageRecord(
            dedupeKey: "md-1", day: d1.day, hour: d1.hour,
            provider: "claude", source: "claude-code", model: "claude-sonnet-4-5",
            project: "nebula-api", sessionId: "shared-session-1",
            inputTokens: 1000, outputTokens: 200, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 0.10, cacheSavedUSD: 0, isEstimated: false
        )
        let r2 = UsageRecord(
            dedupeKey: "md-2", day: d2.day, hour: d2.hour,
            provider: "claude", source: "claude-code", model: "claude-sonnet-4-5",
            project: "nebula-api", sessionId: "shared-session-1",
            inputTokens: 1000, outputTokens: 200, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 0.15, cacheSavedUSD: 0, isEstimated: false
        )
        try store.saveBatch(records: [r1, r2], cursor: cursor)
        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle)
        let proj = try XCTUnwrap(snap.projects.first(where: { $0.project == "nebula-api" }))
        XCTAssertEqual(proj.sessions, 1)
    }

    func testNumberFormattingRoundingAndClamping() {
        XCTAssertEqual(NumberFormatting.compactUSD(999.52), "$1.0K")
        XCTAssertEqual(NumberFormatting.compactUSD(999.4), "$999")
        XCTAssertEqual(NumberFormatting.compactUSD(-10), "$0.00")
        XCTAssertEqual(NumberFormatting.compactTokens(-42), "0")
        XCTAssertEqual(NumberFormatting.compactTokens(1_500_000), "1.5M")
    }

    // MARK: - QuotaItem Freshness, Relevance & Antigravity Dual-Window

    func testQuotaItemFreshnessRelevanceAndDualWindow() throws {
        let now = Date(timeIntervalSince1970: 1_797_200_000)

        // 1. Ancient expired cache (18d ago) -> .inactive, "18d ago", "Inactive", irrelevant for widget
        let ancient = QuotaItem(
            id: "claude-5h",
            label: "Claude 5h",
            sublabel: "Session window",
            provider: .claude,
            usedFraction: 0.76,
            resetsAt: now.addingTimeInterval(-17 * 86_400),
            fetchedAt: now.addingTimeInterval(-18 * 86_400),
            isAvailable: true
        )
        XCTAssertEqual(ancient.health(at: now), .inactive)
        XCTAssertEqual(ancient.staleLabel(at: now), "18d ago")
        XCTAssertEqual(ancient.statusText(at: now), "Inactive")
        XCTAssertEqual(ancient.statusText(at: now, compact: true), "")
        XCTAssertTrue(ancient.isStale(at: now))
        XCTAssertFalse(ancient.isRelevantForWidget(at: now))

        // 2. Fresh reset (fetched 2h ago, reset 10m ago) -> .ready, relevant for widget
        let freshReset = QuotaItem(
            id: "codex-5h",
            label: "Codex 5h",
            sublabel: "Session window",
            provider: .codex,
            usedFraction: 0.64,
            resetsAt: now.addingTimeInterval(-600),
            fetchedAt: now.addingTimeInterval(-7_200),
            isAvailable: true
        )
        XCTAssertTrue(freshReset.isExpired(at: now))
        XCTAssertEqual(freshReset.health(at: now), .ready)
        XCTAssertEqual(freshReset.effectiveUsedPercent(at: now), 0)
        XCTAssertNil(freshReset.staleLabel(at: now))
        XCTAssertEqual(freshReset.statusText(at: now), "Ready (0%)")
        XCTAssertEqual(freshReset.statusText(at: now, compact: true), "Ready")
        XCTAssertTrue(freshReset.isRelevantForWidget(at: now))

        // Ready quota whose provider hasn't been used in >7 days is hidden from widget
        let oldDay = LocalDateFormatting.dayAndHour(from: now.addingTimeInterval(-10 * 86_400)).day
        XCTAssertFalse(freshReset.isRelevantForWidget(at: now, providerLastActiveDay: oldDay))
        let recentDay = LocalDateFormatting.dayAndHour(from: now.addingTimeInterval(-2 * 86_400)).day
        XCTAssertTrue(freshReset.isRelevantForWidget(at: now, providerLastActiveDay: recentDay))

        // 3. Antigravity dual-window: 5h expired, weekly still active -> NOT expired, reflects weekly!
        let weeklyReset = now.addingTimeInterval(3 * 86_400)
        let dualWindow = QuotaItem(
            id: "agy-default",
            label: "Antigravity",
            sublabel: "Ultra · Gemini 100% 5h / 58% wk",
            provider: .antigravity,
            usedFraction: 0.85,
            resetsAt: now.addingTimeInterval(-900),
            fetchedAt: now.addingTimeInterval(-300),
            isAvailable: true,
            secondaryUsedFraction: 0.42,
            secondaryResetsAt: weeklyReset
        )
        XCTAssertFalse(dualWindow.isExpired(at: now))
        XCTAssertEqual(dualWindow.effectiveUsedPercent(at: now), 42)
        XCTAssertEqual(dualWindow.effectiveResetsAt(at: now), weeklyReset)
        XCTAssertEqual(dualWindow.health(at: now), .active)
        XCTAssertEqual(dualWindow.statusText(at: now), "42%")
        XCTAssertTrue(dualWindow.isRelevantForWidget(at: now))

        // 4. QuotaReader.readAntigravityQuotas dual-window handoff from live JSON cache
        let tmpHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-agy-quota-\(UUID().uuidString)", isDirectory: true)
        let agyDir = tmpHome.appendingPathComponent(".gemini/antigravity", isDirectory: true)
        try FileManager.default.createDirectory(at: agyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpHome) }

        let fiveHourReset = now.addingTimeInterval(1_800)
        let cacheJSON: [String: Any] = [
            "tier": "Ultra",
            "updated": now.timeIntervalSince1970,
            "g5_pct": 25.0, // 75% used
            "g5_reset": fiveHourReset.timeIntervalSince1970,
            "gw_pct": 62.0, // 38% used
            "gw_reset": weeklyReset.timeIntervalSince1970
        ]
        let cacheData = try JSONSerialization.data(withJSONObject: cacheJSON)
        try cacheData.write(to: agyDir.appendingPathComponent(".quota_cache.json"))

        let items = QuotaReader.readAntigravityQuotas(home: tmpHome, now: now)
        let agy = try XCTUnwrap(items.first)
        XCTAssertEqual(agy.effectiveUsedPercent(at: now), 75)
        XCTAssertEqual(agy.secondaryUsedFraction ?? -1, 0.38, accuracy: 0.001)
        // Once clock ticks past 5h reset, effective usage smoothly falls back to active weekly pool (38%)
        let after5h = fiveHourReset.addingTimeInterval(60)
        XCTAssertFalse(agy.isExpired(at: after5h))
        XCTAssertEqual(agy.effectiveUsedPercent(at: after5h), 38)
        XCTAssertEqual(agy.effectiveResetsAt(at: after5h)?.timeIntervalSince1970 ?? 0, weeklyReset.timeIntervalSince1970, accuracy: 1.0)
    }

    // MARK: - ProjectNormalizer Comprehensive Rules

    func testProjectNormalizerSubdirsArchiveGitWorktreeNoiseAndURI() throws {
        // 1. Dev-root subdir normalization
        XCTAssertEqual(
            ProjectNormalizer.fromDirectoryPath("/Users/alice/Developer/aurora-ios/Aurora/Tests"),
            "aurora-ios"
        )
        XCTAssertEqual(
            ProjectNormalizer.fromDirectoryPath("/Users/alice/Developer/swift-kit/Sources/App/Fonts"),
            "swift-kit"
        )
        XCTAssertEqual(
            ProjectNormalizer.fromDirectoryPath("/Users/alice/Developer/_archive/legacy-cli-tool"),
            "legacy-cli-tool"
        )
        XCTAssertEqual(
            ProjectNormalizer.fromClaudeFolderName("-Users-alice-Developer-_archive-legacy-cli-tool"),
            "legacy-cli-tool"
        )

        // 2. Real temp .git directory & git worktree file resolution
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-norm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let plainTempSub = tmpRoot.appendingPathComponent("plain-scratch/nested", isDirectory: true)
        try FileManager.default.createDirectory(at: plainTempSub, withIntermediateDirectories: true)
        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath(plainTempSub.path), "general")

        let gitRepo = tmpRoot.appendingPathComponent("aurora-engine", isDirectory: true)
        let gitSubdir = gitRepo.appendingPathComponent("Sources/Core", isDirectory: true)
        try FileManager.default.createDirectory(at: gitRepo.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gitSubdir, withIntermediateDirectories: true)
        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath(gitSubdir.path), "aurora-engine")

        // Absolute gitdir worktree pointer
        let wtAbs = tmpRoot.appendingPathComponent("aurora-wt-abs", isDirectory: true)
        let wtAbsSub = wtAbs.appendingPathComponent("Tests", isDirectory: true)
        try FileManager.default.createDirectory(at: wtAbsSub, withIntermediateDirectories: true)
        let absGitDir = gitRepo.appendingPathComponent(".git/worktrees/aurora-wt-abs").path
        try "gitdir: \(absGitDir)\n".write(to: wtAbs.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath(wtAbsSub.path), "aurora-engine")

        // Relative gitdir worktree pointer
        let wtRel = tmpRoot.appendingPathComponent("aurora-wt-rel", isDirectory: true)
        let wtRelSub = wtRel.appendingPathComponent("Docs", isDirectory: true)
        try FileManager.default.createDirectory(at: wtRelSub, withIntermediateDirectories: true)
        try "gitdir: ../aurora-engine/.git/worktrees/aurora-wt-rel\n"
            .write(to: wtRel.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath(wtRelSub.path), "aurora-engine")

        // 3. Noise / temp / home filtering
        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath("/tmp/t3code-claude-title-M7WwJ3"), "general")
        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath("/Users/alice/Developer/t3code-claude-title-M7WwJ3"), "general")
        XCTAssertEqual(ProjectNormalizer.fromClaudeFolderName("-tmp-t3code-claude-title-M7WwJ3"), "general")
        XCTAssertEqual(ProjectNormalizer.normalize("t3code-claude-title-M7WwJ3"), "general")

        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath(RealHomeResolver.homeDirectory.path), "general")
        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath("~"), "general")
        XCTAssertEqual(ProjectNormalizer.fromClaudeFolderName("-Users-alice"), "general")

        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath("/Users/alice/Developer/milkit/subagents"), "general")
        XCTAssertEqual(ProjectNormalizer.normalize("subagents"), "general")

        // Ephemeral Antigravity swarm worktree URIs should fall back to parent resolution instead of creating fake swarm-* projects
        XCTAssertEqual(
            ProjectNormalizer.fromDirectoryPath("/Users/alice/.gemini/antigravity/worktrees/34619cd6-0943-4b40-ba5f-d5f788ef4d99/swarm-kit-network-crypto-9c7a04e3"),
            "general"
        )

        // 4. Percent-encoded fromWorkspaceURIJSON with spaces & .code-workspace
        XCTAssertEqual(
            ProjectNormalizer.fromWorkspaceURIJSON(#"["file:///Users/alice/Developer/acme%20site"]"#),
            "acme-site"
        )
        XCTAssertEqual(
            ProjectNormalizer.fromWorkspaceURIJSON(#"["file:///Users/alice/Developer/ncr%20hackathon.code-workspace"]"#),
            "ncr-hackathon"
        )
        XCTAssertEqual(
            ProjectNormalizer.fromWorkspaceURIJSON(#"["file:///Users/alice","file:///Users/alice/Developer/ncr%20hackathon.code-workspace"]"#),
            "ncr-hackathon"
        )

        // 5. Space / hyphen canonicalization
        XCTAssertEqual(
            ProjectNormalizer.normalize("ncr hackathon"),
            ProjectNormalizer.normalize("ncr-hackathon")
        )
        XCTAssertEqual(ProjectNormalizer.normalize("  NCR   Hackathon  "), "ncr-hackathon")
    }

    // MARK: - PricingCatalog Expanded Coverage

    func testPricingCatalogExpandedModelsAndSynthetic() {
        struct Case {
            let model: String
            let input: Double
            let output: Double
            let estimated: Bool
        }
        let cases: [Case] = [
            Case(model: "gpt-4.1-mini", input: 0.40, output: 1.60, estimated: false),
            Case(model: "gpt-4.1-nano", input: 0.10, output: 0.40, estimated: false),
            Case(model: "o3-pro", input: 20.0, output: 80.0, estimated: false),
            Case(model: "gpt-5-nano", input: 0.05, output: 0.40, estimated: false),
            Case(model: "gpt-5-pro", input: 15.0, output: 120.0, estimated: false),
            Case(model: "claude-3-5-haiku-20241022", input: 0.80, output: 4.0, estimated: false),
            Case(model: "claude-opus-4-7", input: 5.0, output: 25.0, estimated: false),
            Case(model: "gemini-3-pro", input: 2.0, output: 12.0, estimated: false),
            Case(model: "gemini-4-neon", input: 2.0, output: 12.0, estimated: true),
            Case(model: "<synthetic>", input: 0.0, output: 0.0, estimated: false)
        ]

        for c in cases {
            let p = PricingCatalog.pricing(for: c.model)
            XCTAssertEqual(p.inputPerMillion, c.input, accuracy: 0.0001, "input rate mismatch for \(c.model)")
            XCTAssertEqual(p.outputPerMillion, c.output, accuracy: 0.0001, "output rate mismatch for \(c.model)")
            XCTAssertEqual(p.isEstimated, c.estimated, "isEstimated mismatch for \(c.model)")
        }

        let synthetic = PricingCatalog.pricing(for: "<synthetic>")
        let (synCost, synSaved) = synthetic.computeCost(input: 500_000, output: 100_000, cacheRead: 200_000, cacheCreate: 50_000)
        XCTAssertEqual(synCost, 0.0, accuracy: 0.000001)
        XCTAssertEqual(synSaved, 0.0, accuracy: 0.000001)
    }

    // MARK: - RollupStore: BatchSpendDelta, Reattribution, Cross-Hour Dedupe, Analytics & Project Detail

    func testBatchSpendDeltaStreamingAndEventIntensity() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-delta-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = try RollupStore(dbURL: tmp)
        let today = LocalDateFormatting.dayAndHour(from: Date())
        let cursor1 = FileCursor(path: "/tmp/stream.jsonl", inode: 10, byteOffset: 100, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 10)
        let cursor2 = FileCursor(path: "/tmp/stream.jsonl", inode: 10, byteOffset: 220, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 20)

        let chunk1 = UsageRecord(
            dedupeKey: "cc:m1:r1",
            day: today.day,
            hour: today.hour,
            provider: ProviderKind.claude.rawValue,
            source: "claude-code",
            model: "claude-opus-4-7",
            project: "milkit",
            sessionId: "cc:s1",
            inputTokens: 1_000,
            outputTokens: 200,
            cacheReadTokens: 2_000,
            cacheCreateTokens: 0,
            costUSD: 0.04,
            cacheSavedUSD: 0.01,
            isEstimated: false
        )
        let d1 = try store.saveBatch(records: [chunk1], cursor: cursor1)
        XCTAssertFalse(d1.isEmpty)
        XCTAssertEqual(d1.costUSD, 0.04, accuracy: 0.0001)
        XCTAssertEqual(d1.tokens, 3_200)
        XCTAssertEqual(d1.cacheSavedUSD, 0.01, accuracy: 0.0001)
        XCTAssertEqual(d1.turns, 1)

        let event1 = try XCTUnwrap(d1.toSpendDeltaEvent())
        XCTAssertEqual(event1.topProvider, .claude)
        XCTAssertEqual(event1.topProject, "milkit")
        XCTAssertEqual(event1.topModel, "claude-opus-4-7")
        XCTAssertEqual(event1.costUSD, 0.04, accuracy: 0.0001)
        XCTAssertGreaterThan(event1.intensity, 0.25)
        XCTAssertLessThanOrEqual(event1.intensity, 1.0)

        // Expanded streaming update for the same turn -> exact incremental delta only, turns == 0
        let chunk2 = UsageRecord(
            dedupeKey: "cc:m1:r1",
            day: today.day,
            hour: today.hour,
            provider: ProviderKind.claude.rawValue,
            source: "claude-code",
            model: "claude-opus-4-7",
            project: "milkit",
            sessionId: "cc:s1",
            inputTokens: 1_000,
            outputTokens: 600,
            cacheReadTokens: 2_000,
            cacheCreateTokens: 0,
            costUSD: 0.14,
            cacheSavedUSD: 0.01,
            isEstimated: false
        )
        let d2 = try store.saveBatch(records: [chunk2], cursor: cursor2)
        XCTAssertEqual(d2.costUSD, 0.10, accuracy: 0.0001)
        XCTAssertEqual(d2.tokens, 400)
        XCTAssertEqual(d2.turns, 0)
        let event2 = try XCTUnwrap(d2.toSpendDeltaEvent())
        XCTAssertEqual(event2.costUSD, 0.10, accuracy: 0.0001)
        XCTAssertEqual(event2.intensity, 0.67, accuracy: 0.03)

        // Exact replay produces empty delta and nil event
        let replay = try store.saveBatch(records: [chunk2], cursor: cursor2)
        XCTAssertTrue(replay.isEmpty)
        XCTAssertNil(replay.toSpendDeltaEvent())

        // Intensity calibration across spend tiers
        XCTAssertEqual(SpendDeltaEvent(costUSD: 0.0).intensity, 0.25, accuracy: 0.001)
        XCTAssertEqual(SpendDeltaEvent(costUSD: 0.01).intensity, 0.35, accuracy: 0.03)
        XCTAssertEqual(SpendDeltaEvent(costUSD: 0.50).intensity, 1.0, accuracy: 0.001)
        XCTAssertEqual(SpendDeltaEvent(costUSD: 5.0).intensity, 1.0, accuracy: 0.001)
    }

    func testReattributeGeneralSessionsAcrossAllTables() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-reattr-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = try RollupStore(dbURL: tmp)
        let today = LocalDateFormatting.dayAndHour(from: Date())
        let uuid = "12345678-1234-1234-1234-123456789abc"
        let cursor = FileCursor(path: "/tmp/\(uuid).db", inode: 7, byteOffset: 0, lastStepIdx: 1, lastGenIdx: 1, mtimeNs: 100)

        let r1 = UsageRecord(
            dedupeKey: "agy:resp-1",
            day: today.day,
            hour: 11,
            provider: ProviderKind.antigravity.rawValue,
            source: "agy-default",
            model: "gemini-3-pro",
            project: "general",
            sessionId: "agy:\(uuid)",
            inputTokens: 10_000,
            outputTokens: 2_000,
            cacheReadTokens: 40_000,
            cacheCreateTokens: 0,
            costUSD: 0.45,
            cacheSavedUSD: 0.07,
            isEstimated: false
        )
        let r2 = UsageRecord(
            dedupeKey: "agy:resp-2",
            day: today.day,
            hour: 12,
            provider: ProviderKind.antigravity.rawValue,
            source: "agy-default",
            model: "gemini-3-pro",
            project: "general",
            sessionId: "agy:\(uuid)",
            inputTokens: 5_000,
            outputTokens: 1_000,
            cacheReadTokens: 10_000,
            cacheCreateTokens: 0,
            costUSD: 0.25,
            cacheSavedUSD: 0.03,
            isEstimated: false
        )
        try store.saveBatch(records: [r1, r2], cursor: cursor)

        let movedCount = try store.reattributeGeneralSessions([uuid: "match-engine"])
        XCTAssertEqual(movedCount, 1)

        // Snapshot reflects zero leftover "general" and exact totals on "match-engine"
        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle)
        XCTAssertNil(snap.projects.first(where: { $0.project == "general" }))
        let target = try XCTUnwrap(snap.projects.first(where: { $0.project == "match-engine" }))
        XCTAssertEqual(target.costUSD, 0.70, accuracy: 0.0001)
        XCTAssertEqual(target.turns, 2)
        XCTAssertEqual(target.sessions, 1)

        // Verify hourly_cube, day_sessions, and dedupe_state directly via SQLite
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(tmp.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        func countRows(_ sql: String) -> Int {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return -1 }
            defer { sqlite3_finalize(s) }
            return sqlite3_step(s) == SQLITE_ROW ? Int(sqlite3_column_int(s, 0)) : -1
        }

        XCTAssertEqual(countRows("SELECT COUNT(*) FROM hourly_cube WHERE project = 'general'"), 0)
        XCTAssertEqual(countRows("SELECT COUNT(*) FROM day_sessions WHERE project = 'general'"), 0)
        XCTAssertEqual(countRows("SELECT COUNT(*) FROM dedupe_state WHERE project = 'general'"), 0)
        XCTAssertEqual(countRows("SELECT COUNT(*) FROM hourly_cube WHERE project = 'match-engine'"), 2)
        XCTAssertEqual(countRows("SELECT COUNT(*) FROM day_sessions WHERE project = 'match-engine' AND session_id = 'agy:\(uuid)'"), 1)
        XCTAssertEqual(countRows("SELECT COUNT(*) FROM dedupe_state WHERE project = 'match-engine' AND session_id = 'agy:\(uuid)'"), 2)
    }

    func testCrossHourMonotonicDedupePreservesSingleBucket() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-crosshour-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = try RollupStore(dbURL: tmp)
        let today = LocalDateFormatting.dayAndHour(from: Date()).day
        let cursor = FileCursor(path: "/tmp/crosshour.jsonl", inode: 11, byteOffset: 100, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 11)

        let chunkHour10 = UsageRecord(
            dedupeKey: "cc:cross:1",
            day: today,
            hour: 10,
            provider: ProviderKind.claude.rawValue,
            source: "claude-code",
            model: "claude-sonnet-4-5",
            project: "milkit",
            sessionId: "cc:cross-s1",
            inputTokens: 2_000,
            outputTokens: 100,
            cacheReadTokens: 0,
            cacheCreateTokens: 0,
            costUSD: 0.10,
            cacheSavedUSD: 0,
            isEstimated: false
        )
        let chunkHour11 = UsageRecord(
            dedupeKey: "cc:cross:1",
            day: today,
            hour: 11,
            provider: ProviderKind.claude.rawValue,
            source: "claude-code",
            model: "claude-sonnet-4-5",
            project: "milkit",
            sessionId: "cc:cross-s1",
            inputTokens: 2_000,
            outputTokens: 350,
            cacheReadTokens: 0,
            cacheCreateTokens: 0,
            costUSD: 0.30,
            cacheSavedUSD: 0,
            isEstimated: false
        )
        try store.saveBatch(records: [chunkHour10, chunkHour11], cursor: cursor)

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(tmp.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "SELECT hour, output_tok, cost_usd, turns FROM hourly_cube ORDER BY hour ASC", -1, &stmt, nil),
            SQLITE_OK
        )
        defer { sqlite3_finalize(stmt) }

        var rows: [(hour: Int, outTok: Int64, cost: Double, turns: Int64)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append((
                Int(sqlite3_column_int(stmt, 0)),
                sqlite3_column_int64(stmt, 1),
                sqlite3_column_double(stmt, 2),
                sqlite3_column_int64(stmt, 3)
            ))
        }
        XCTAssertEqual(rows.count, 1, "Must keep single bucket with zero turns=0 ghost row")
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.hour, 10)
        XCTAssertEqual(row.outTok, 350)
        XCTAssertEqual(row.cost, 0.30, accuracy: 0.0001)
        XCTAssertEqual(row.turns, 1)
    }

    func testAnalyticsSummaryAndProjectDetailBreakdown() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-analytics-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = try RollupStore(dbURL: tmp)
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        func dayKey(_ offsetDays: Int) -> String {
            let d = cal.date(byAdding: .day, value: offsetDays, to: todayStart) ?? todayStart
            return LocalDateFormatting.dayAndHour(from: d).day
        }
        func mon0Weekday(_ offsetDays: Int) -> Int {
            let d = cal.date(byAdding: .day, value: offsetDays, to: todayStart) ?? todayStart
            return (cal.component(.weekday, from: d) + 5) % 7
        }

        let todayKey = dayKey(0)
        let twoDaysAgoKey = dayKey(-2)
        let priorPeriodKey = dayKey(-9) // Inside prior 7-day window (-13...-7)
        let cursor = FileCursor(path: "/tmp/analytics.jsonl", inode: 21, byteOffset: 500, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 21)

        let records: [UsageRecord] = [
            // Prior 7D period: $2.00 total, 100k tokens, 1 turn, 1 session
            UsageRecord(
                dedupeKey: "prior-1", day: priorPeriodKey, hour: 9,
                provider: ProviderKind.claude.rawValue, source: "claude-code",
                model: "claude-opus-4-7", project: "milkit", sessionId: "cc:prior-s1",
                inputTokens: 50_000, outputTokens: 50_000, cacheReadTokens: 0, cacheCreateTokens: 0,
                costUSD: 2.0, cacheSavedUSD: 0.0, isEstimated: false
            ),
            // Current 7D period: today hour 14, Claude, milkit ($3.00, saved $1.00, 600k CR / 200k in / 200k cc -> 60% cache hit)
            UsageRecord(
                dedupeKey: "cur-1", day: todayKey, hour: 14,
                provider: ProviderKind.claude.rawValue, source: "claude-code",
                model: "claude-opus-4-7", project: "milkit", sessionId: "cc:s-today-1",
                inputTokens: 200_000, outputTokens: 100_000, cacheReadTokens: 600_000, cacheCreateTokens: 200_000,
                costUSD: 3.0, cacheSavedUSD: 1.0, isEstimated: false
            ),
            // Current 7D period: today hour 14, Codex, milkit ($1.00, saved $0.25)
            UsageRecord(
                dedupeKey: "cur-2", day: todayKey, hour: 14,
                provider: ProviderKind.codex.rawValue, source: "codex-cli",
                model: "gpt-5.3-codex", project: "milkit", sessionId: "codex:s-today-2",
                inputTokens: 100_000, outputTokens: 50_000, cacheReadTokens: 100_000, cacheCreateTokens: 0,
                costUSD: 1.0, cacheSavedUSD: 0.25, isEstimated: false
            ),
            // Current 7D period: 2 days ago hour 21, Antigravity, other-proj ($2.00, estimated)
            UsageRecord(
                dedupeKey: "cur-3", day: twoDaysAgoKey, hour: 21,
                provider: ProviderKind.antigravity.rawValue, source: "agy-default",
                model: "gemini-4-neon", project: "other-proj", sessionId: "agy:s-old-3",
                inputTokens: 100_000, outputTokens: 50_000, cacheReadTokens: 100_000, cacheCreateTokens: 0,
                costUSD: 2.0, cacheSavedUSD: 0.25, isEstimated: true
            )
        ]
        try store.saveBatch(records: records, cursor: cursor)

        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle)
        let analytics = snap.analytics

        // 1. Hourly rhythm (24 buckets) & peakHour (hour 14 has $4.00 vs hour 21 $2.00)
        XCTAssertEqual(analytics.hourlyRhythm.count, 24)
        XCTAssertEqual(analytics.peakHour, 14)
        XCTAssertEqual(analytics.hourlyRhythm[14].costUSD, 4.0, accuracy: 0.0001)
        XCTAssertEqual(analytics.hourlyRhythm[14].turns, 2)
        XCTAssertEqual(analytics.hourlyRhythm[21].costUSD, 2.0, accuracy: 0.0001)

        // 2. Weekday breakdown (7 buckets) & 7x24 activityCostMatrix
        XCTAssertEqual(analytics.weekdayBreakdown.count, 7)
        XCTAssertEqual(analytics.activityCostMatrix.count, 7)
        XCTAssertTrue(analytics.activityCostMatrix.allSatisfy { $0.count == 24 })
        let todayWd = mon0Weekday(0)
        let twoDaysAgoWd = mon0Weekday(-2)
        XCTAssertEqual(analytics.activityCostMatrix[todayWd][14], 4.0, accuracy: 0.0001)
        XCTAssertEqual(analytics.activityCostMatrix[twoDaysAgoWd][21], 2.0, accuracy: 0.0001)
        XCTAssertEqual(analytics.peakWeekday, todayWd)

        // 3. PeriodDelta vs prior 7D ($6.00 vs $2.00 -> +200% = +2.0 ratio)
        XCTAssertEqual(analytics.periodDelta.previousCostUSD, 2.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(analytics.periodDelta.costChangeRatio), 2.0, accuracy: 0.0001)
        XCTAssertEqual(analytics.periodDelta.previousTurns, 1)
        XCTAssertEqual(try XCTUnwrap(analytics.periodDelta.turnsChangeRatio), 2.0, accuracy: 0.0001)
        XCTAssertEqual(analytics.periodDelta.previousSessions, 1)

        // 4. BurnRate
        XCTAssertGreaterThanOrEqual(analytics.burnRate.todayElapsedHours, 0.25)
        XCTAssertEqual(
            analytics.burnRate.todayHourlyRateUSD,
            4.0 / analytics.burnRate.todayElapsedHours,
            accuracy: 0.001
        )
        XCTAssertEqual(
            analytics.burnRate.projectedTodayUSD,
            analytics.burnRate.todayHourlyRateUSD * 24.0,
            accuracy: 0.001
        )
        XCTAssertEqual(analytics.burnRate.avgActiveDayCostUSD, 3.0, accuracy: 0.0001) // $6 / 2 active days
        XCTAssertEqual(analytics.burnRate.avgCalendarDayCostUSD, 2.0, accuracy: 0.0001) // $6 / 3 calendar days since -2d
        XCTAssertEqual(analytics.burnRate.projectedMonthlyUSD, 60.0, accuracy: 0.001)
        XCTAssertEqual(analytics.burnRate.peakDayKey, todayKey)
        XCTAssertEqual(analytics.burnRate.peakDayCostUSD, 4.0, accuracy: 0.0001)

        // 5. Efficiency
        // curCost = $6.00, curSaved = $1.50, gross = $7.50, turns = 3
        // curIn = 400k, curCR = 800k, curCC = 200k -> cacheHitRate = 800k / 1400k = 4/7
        XCTAssertEqual(analytics.efficiency.totalTurns, 3)
        XCTAssertEqual(analytics.efficiency.costPerTurn, 2.0, accuracy: 0.0001)
        XCTAssertEqual(analytics.efficiency.cacheHitRate, 800_000.0 / 1_400_000.0, accuracy: 0.0001)
        XCTAssertEqual(analytics.efficiency.effectiveCacheDiscount, 1.5 / 7.5, accuracy: 0.0001)
        XCTAssertEqual(analytics.efficiency.grossAPIEquivalentUSD, 7.5, accuracy: 0.0001)
        XCTAssertEqual(analytics.efficiency.estimatedCostShare, 2.0 / 6.0, accuracy: 0.0001)

        // 6. Provider summaries & dominantProvider
        XCTAssertEqual(analytics.dominantProvider, .claude)
        XCTAssertEqual(analytics.providerSummaries.map(\.provider), [.claude, .antigravity, .codex])
        let claudeSum = try XCTUnwrap(analytics.providerSummaries.first(where: { $0.provider == .claude }))
        XCTAssertEqual(claudeSum.costUSD, 3.0, accuracy: 0.0001)
        XCTAssertEqual(claudeSum.costShare, 0.5, accuracy: 0.0001)
        XCTAssertEqual(claudeSum.lastActiveDay, todayKey)

        // 7. ProjectStat.dailyCosts (14 points) & ModelStat.turns / cacheHitRate
        let milkitProj = try XCTUnwrap(snap.projects.first(where: { $0.project == "milkit" }))
        XCTAssertEqual(milkitProj.dailyCosts.count, 14)
        XCTAssertEqual(milkitProj.dailyCosts.last ?? -1, 4.0, accuracy: 0.0001)
        XCTAssertEqual(milkitProj.turns, 2)

        let opusStat = try XCTUnwrap(snap.models.first(where: { $0.model == "claude-opus-4-7" }))
        XCTAssertEqual(opusStat.turns, 1)
        XCTAssertEqual(opusStat.cacheHitRate, 0.60, accuracy: 0.0001)

        // 8. fetchProjectDetail(project:rangeDays:provider:)
        let detail = store.fetchProjectDetail(project: "milkit", rangeDays: 7, provider: .all)
        XCTAssertEqual(detail.project, "milkit")
        XCTAssertEqual(detail.totalCostUSD, 4.0, accuracy: 0.0001)
        XCTAssertEqual(detail.turns, 2)
        XCTAssertEqual(detail.sessions, 2)
        XCTAssertEqual(detail.claudeCostUSD, 3.0, accuracy: 0.0001)
        XCTAssertEqual(detail.codexCostUSD, 1.0, accuracy: 0.0001)
        XCTAssertEqual(detail.agyCostUSD, 0.0, accuracy: 0.0001)
        XCTAssertEqual(detail.dailySeries.count, 7)
        XCTAssertEqual(detail.dailySeries.last?.dayKey, todayKey)
        XCTAssertEqual(detail.dailySeries.last?.costUSD ?? -1, 4.0, accuracy: 0.0001)
        XCTAssertEqual(detail.hourlyCosts.count, 24)
        XCTAssertEqual(detail.hourlyCosts[14], 4.0, accuracy: 0.0001)
        XCTAssertEqual(detail.topModels.map(\.model), ["claude-opus-4-7", "gpt-5.3-codex"])

        // Provider filter isolation in fetchProjectDetail
        let claudeOnly = store.fetchProjectDetail(project: "milkit", rangeDays: 7, provider: .claude)
        XCTAssertEqual(claudeOnly.totalCostUSD, 3.0, accuracy: 0.0001)
        XCTAssertEqual(claudeOnly.codexCostUSD, 0.0, accuracy: 0.0001)
        XCTAssertEqual(claudeOnly.turns, 1)
        XCTAssertEqual(claudeOnly.sessions, 1)
        XCTAssertEqual(claudeOnly.topModels.count, 1)
    }

    // MARK: - Parsers: EOF Without Newline, Synthetic Errors, Codex cwd Fallback, Orphan WAL & Colon-less ISO8601

    func testClaudeJSONLParserEOFWithoutNewlineAndSyntheticErrorRecord() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-cc-eof-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("-Users-alice-Developer-milkit", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir.deletingLastPathComponent()) }

        // No trailing '\n' on the final line + synthetic API error line
        let fileURL = tmpDir.appendingPathComponent("session-eof.jsonl")
        let line1 = #"{"type":"assistant","requestId":"req-err","sessionId":"s-eof","cwd":"/Users/alice/Developer/milkit","timestamp":"2026-11-26T12:00:00Z","isApiErrorMessage":true,"message":{"id":"msg-err","model":"<synthetic>","usage":{"input_tokens":500,"output_tokens":50}}}"#
        let line2 = #"{"type":"assistant","requestId":"req-ok","sessionId":"s-eof","cwd":"/Users/alice/Developer/milkit","timestamp":"2026-11-26T12:01:00Z","message":{"id":"msg-ok","model":"claude-opus-4-7","usage":{"input_tokens":100000,"output_tokens":10000}}}"#
        let rawContent = line1 + "\n" + line2 // deliberately omit final '\n'
        try rawContent.write(to: fileURL, atomically: true, encoding: .utf8)

        let parsed = try XCTUnwrap(ClaudeJSONLParser.parseIncremental(fileURL: fileURL, existingCursor: nil))
        XCTAssertEqual(parsed.records.count, 2)
        XCTAssertEqual(parsed.cursor.byteOffset, Int64(rawContent.utf8.count))

        let errRec = parsed.records[0]
        XCTAssertEqual(errRec.model, "<synthetic>")
        XCTAssertEqual(errRec.costUSD, 0.0, accuracy: 0.000001)
        XCTAssertFalse(errRec.isEstimated)

        let okRec = parsed.records[1]
        XCTAssertEqual(okRec.model, "claude-opus-4-7")
        XCTAssertEqual(okRec.project, "milkit")
        XCTAssertGreaterThan(okRec.costUSD, 0)

        // Truncated EOF line is held back without advancing past it
        let truncURL = tmpDir.appendingPathComponent("session-trunc.jsonl")
        let partial = line1 + "\n" + #"{"type":"assistant","requestId":"req-partial"#
        try partial.write(to: truncURL, atomically: true, encoding: .utf8)
        let truncParsed = try XCTUnwrap(ClaudeJSONLParser.parseIncremental(fileURL: truncURL, existingCursor: nil))
        XCTAssertEqual(truncParsed.records.count, 1)
        XCTAssertEqual(truncParsed.cursor.byteOffset, Int64((line1 + "\n").utf8.count))
    }

    func testCodexJSONLParserTurnContextCWDFallbackAndEOFWithoutNewline() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-codex-eof-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("rollout-eof.jsonl")
        let line1 = #"{"timestamp":"2026-11-26T14:00:00Z","type":"session_meta","payload":{"id":"codex-eof-1"}}"#
        let line2 = #"{"timestamp":"2026-11-26T14:00:01Z","type":"turn_context","payload":{"model":"gpt-5-nano","cwd":"/Users/alice/Developer/aurora-ios/Aurora/Tests"}}"#
        let line3 = #"{"timestamp":"2026-11-26T14:00:05Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":500000},"total_token_usage":{"total_tokens":1500000}}}}"#
        let rawContent = [line1, line2, line3].joined(separator: "\n") // no trailing '\n'
        try rawContent.write(to: fileURL, atomically: true, encoding: .utf8)

        let parsed = try XCTUnwrap(CodexJSONLParser.parseIncremental(fileURL: fileURL, existingCursor: nil))
        XCTAssertEqual(parsed.records.count, 1)
        XCTAssertEqual(parsed.cursor.byteOffset, Int64(rawContent.utf8.count))

        let rec = try XCTUnwrap(parsed.records.first)
        XCTAssertEqual(rec.project, "aurora-ios")
        XCTAssertEqual(rec.model, "gpt-5-nano")
        XCTAssertFalse(rec.isEstimated)
        // gpt-5-nano: 1M * $0.05 ($0.05) + 0.5M * $0.40 ($0.20) = $0.25
        XCTAssertEqual(rec.costUSD, 0.25, accuracy: 0.001)
    }

    func testSafeReadOnlySQLiteOrphanWALRecoveryLeavesSourceUntouched() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("milkit-wal-\(UUID().uuidString)", isDirectory: true)
        let writerDir = root.appendingPathComponent("writer", isDirectory: true)
        let orphanDir = root.appendingPathComponent("orphan", isDirectory: true)
        try fm.createDirectory(at: writerDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let writerDBPath = writerDir.appendingPathComponent("sample.db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(writerDBPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }

        func execSQL(_ sql: String) {
            var err: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, sql, nil, nil, &err)
            if let err { sqlite3_free(err) }
            XCTAssertEqual(rc, SQLITE_OK, "SQLite exec failed for: \(sql)")
        }

        execSQL("PRAGMA journal_mode = WAL;")
        execSQL("PRAGMA wal_autocheckpoint = 0;")
        execSQL("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL);")
        execSQL("INSERT INTO notes(id, body) VALUES (1, 'committed-main');")
        execSQL("PRAGMA wal_checkpoint(TRUNCATE);")
        // Second row lives strictly in -wal until checkpointed
        execSQL("INSERT INTO notes(id, body) VALUES (2, 'wal-only-row');")

        // Snapshot .db and .db-wal WITHOUT -shm into isolated orphanDir while writer still holds open WAL
        let orphanDBURL = orphanDir.appendingPathComponent("sample.db")
        try fm.copyItem(atPath: writerDBPath, toPath: orphanDBURL.path)
        try fm.copyItem(atPath: writerDBPath + "-wal", toPath: orphanDBURL.path + "-wal")
        sqlite3_close(db)
        db = nil

        XCTAssertFalse(fm.fileExists(atPath: orphanDBURL.path + "-shm"))
        let walAttrs = try fm.attributesOfItem(atPath: orphanDBURL.path + "-wal")
        XCTAssertGreaterThan((walAttrs[.size] as? Int64) ?? 0, 0)

        let beforeFiles = Set(try fm.contentsOfDirectory(atPath: orphanDir.path))
        let rows: [String] = try SafeReadOnlySQLite.withConnection(to: orphanDBURL.path) { conn in
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(conn, "SELECT body FROM notes ORDER BY id ASC", -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            var out: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 0) {
                    out.append(String(cString: c))
                }
            }
            return out
        }
        let afterFiles = Set(try fm.contentsOfDirectory(atPath: orphanDir.path))

        XCTAssertEqual(rows, ["committed-main", "wal-only-row"])
        XCTAssertEqual(beforeFiles, afterFiles, "SafeReadOnlySQLite must never create -shm or sidecar files next to source DB")
        XCTAssertFalse(fm.fileExists(atPath: orphanDBURL.path + "-shm"))
    }

    func testFastISO8601ParserHandlesColonlessOffsets() throws {
        let zulu = try XCTUnwrap(LocalDateFormatting.parseISO8601("2026-11-26T15:45:00Z"))
        let plus0100 = try XCTUnwrap(LocalDateFormatting.parseISO8601("2026-11-26T16:45:00+0100"))
        let minus0530 = try XCTUnwrap(LocalDateFormatting.parseISO8601("2026-11-26T10:15:00-0530"))
        let fracPlus0100 = try XCTUnwrap(LocalDateFormatting.parseISO8601("2026-11-26T16:45:00.250+0100"))

        XCTAssertEqual(plus0100.timeIntervalSince1970, zulu.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(minus0530.timeIntervalSince1970, zulu.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(fracPlus0100.timeIntervalSince1970, zulu.timeIntervalSince1970 + 0.250, accuracy: 0.002)
    }
}
