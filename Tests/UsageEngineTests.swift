import AppKit
import Carbon.HIToolbox
import SQLite3
import XCTest
@testable import Milkit

final class UsageEngineTests: XCTestCase {

    private static let fixedNow = Date(timeIntervalSince1970: 1_795_694_400) // 2026-11-26T12:00:00Z

    private static var localGregorianCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        return cal
    }

    private func withClearedQuotaEnv(_ body: () throws -> Void) rethrows {
        let keys = ["CODEX_HOME", "CLAUDE_CONFIG_DIR"]
        var saved: [String: String?] = [:]
        for k in keys {
            saved[k] = ProcessInfo.processInfo.environment[k]
            unsetenv(k)
        }
        defer {
            for (k, v) in saved {
                if let v {
                    setenv(k, v, 1)
                } else {
                    unsetenv(k)
                }
            }
        }
        try body()
    }

    private func withClearedQuotaEnvAsync(_ body: () async throws -> Void) async rethrows {
        let keys = ["CODEX_HOME", "CLAUDE_CONFIG_DIR"]
        var saved: [String: String?] = [:]
        for k in keys {
            saved[k] = ProcessInfo.processInfo.environment[k]
            unsetenv(k)
        }
        defer {
            for (k, v) in saved {
                if let v {
                    setenv(k, v, 1)
                } else {
                    unsetenv(k)
                }
            }
        }
        try await body()
    }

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
        let now = Self.fixedNow
        let today = LocalDateFormatting.dayAndHour(from: now)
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
        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle, now: now)
        XCTAssertEqual(snap.today.inputTokens, 1000)
        XCTAssertEqual(snap.today.outputTokens, 250)
        XCTAssertEqual(snap.today.cacheReadTokens, 5000)
        XCTAssertEqual(snap.today.costUSD, 0.025, accuracy: 0.0001)
    }

    func testQuotaItemAutoResetAndStaleLabel() {
        let now = Self.fixedNow
        let expired = QuotaItem(
            id: "q1",
            label: "Claude 5h",
            sublabel: "Session",
            provider: .claude,
            usedFraction: 0.85,
            resetsAt: now.addingTimeInterval(-300),
            fetchedAt: now.addingTimeInterval(-7200),
            isAvailable: true
        )
        XCTAssertTrue(expired.isExpired(at: now))
        XCTAssertEqual(expired.effectiveUsedPercent(at: now), 0)
        XCTAssertNil(expired.staleLabel(at: now))

        let stale = QuotaItem(
            id: "q2",
            label: "AGY P4",
            sublabel: "Ultra",
            provider: .antigravity,
            usedFraction: 0.42,
            resetsAt: now.addingTimeInterval(3600),
            fetchedAt: now.addingTimeInterval(-5400),
            isAvailable: true
        )
        XCTAssertFalse(stale.isExpired(at: now))
        XCTAssertEqual(stale.effectiveUsedPercent(at: now), 42)
        XCTAssertTrue(stale.isStale(at: now))
        XCTAssertEqual(stale.staleLabel(at: now), "90m ago")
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
        let now = Self.fixedNow
        let today = LocalDateFormatting.dayAndHour(from: now)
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
        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle, now: now)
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
        let codexNow = try XCTUnwrap(LocalDateFormatting.parseISO8601("2026-11-26T15:00:00Z"))
        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 30, quotas: [], ingestion: .idle, now: codexNow)
        let proj = try XCTUnwrap(snap.projects.first(where: { $0.project == "milkit" }))
        XCTAssertEqual(proj.totalTokens, 1_100_000)
        XCTAssertEqual(proj.costUSD, 1.80, accuracy: 0.001)
    }

    func testMultiDaySessionCountsOncePerProject() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-multiday-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = try RollupStore(dbURL: tmp)
        let now = Self.fixedNow
        let cal = Self.localGregorianCalendar
        let yesterday = cal.date(byAdding: .day, value: -1, to: now) ?? now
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
        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle, now: now)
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
        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath("/tmp/plain-scratch/nested"), "general")
        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath("/var/folders/ab/cd1234/T/plain-scratch/nested"), "general")
        if tmpRoot.path.hasPrefix("/var/folders/") || tmpRoot.path.hasPrefix("/private/var/folders/") || tmpRoot.path.hasPrefix("/tmp/") || tmpRoot.path.hasPrefix("/private/tmp/") {
            XCTAssertEqual(ProjectNormalizer.fromDirectoryPath(plainTempSub.path), "general")
        }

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
            ProjectNormalizer.fromDirectoryPath("/Users/alice/.gemini/antigravity/worktrees/00000000-0000-4000-8000-000000000001/swarm-kit-network-crypto-9c7a04e3"),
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
        let now = Self.fixedNow
        let today = LocalDateFormatting.dayAndHour(from: now)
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
        let now = Self.fixedNow
        let today = LocalDateFormatting.dayAndHour(from: now)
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
        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle, now: now)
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
        let today = LocalDateFormatting.dayAndHour(from: Self.fixedNow).day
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
        let now = Self.fixedNow
        let cal = Self.localGregorianCalendar
        let todayStart = cal.startOfDay(for: now)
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

        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle, now: now)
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
        let detail = store.fetchProjectDetail(project: "milkit", rangeDays: 7, provider: .all, now: now)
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
        let claudeOnly = store.fetchProjectDetail(project: "milkit", rangeDays: 7, provider: .claude, now: now)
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

    // MARK: - Protobuf Test Encoding Helpers

    private static func pbVarint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    private static func pbVarintField(_ number: Int, _ value: UInt64) -> [UInt8] {
        pbVarint(UInt64(number << 3)) + pbVarint(value)
    }

    private static func pbBytesField(_ number: Int, _ bytes: [UInt8]) -> [UInt8] {
        pbVarint(UInt64((number << 3) | 2)) + pbVarint(UInt64(bytes.count)) + bytes
    }

    private static func pbStringField(_ number: Int, _ string: String) -> [UInt8] {
        pbBytesField(number, Array(string.utf8))
    }

    private static func makeAgyUsageBlob(
        modelEnum: UInt64 = 1001,
        input: UInt64,
        output: UInt64,
        responseId: String
    ) -> [UInt8] {
        pbVarintField(1, modelEnum)
            + pbVarintField(2, input)
            + pbVarintField(3, output)
            + pbStringField(7, responseId)
    }

    private static func makeAgyGenMetadataBlob(
        modelEnum: UInt64 = 1001,
        modelSlug: String = "gemini-3-pro",
        usage: [UInt8]?
    ) -> Data {
        var inner = pbVarintField(3, modelEnum) + pbStringField(19, modelSlug)
        if let usage {
            inner += pbBytesField(4, usage)
        }
        return Data(pbBytesField(1, inner))
    }

    private static func makeAgyStepMetadataBlob(
        epochSec: UInt64,
        modelEnum: UInt64 = 1001,
        usage: [UInt8]?
    ) -> Data {
        var out = pbBytesField(1, pbVarintField(1, epochSec)) + pbVarintField(11, modelEnum)
        if let usage {
            out += pbBytesField(9, usage)
        }
        return Data(out)
    }

    // MARK: - RollupStore Regression Suite

    func testRollupStoreV1ToV3SchemaMigrationAndIdempotentReopen() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-v1-mig-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(atPath: tmp.path + "-wal")
            try? FileManager.default.removeItem(atPath: tmp.path + "-shm")
        }

        // Seed raw v1.0.0 schema (user_version = 0, 7-column dedupe_state without day/hour/project/session_id)
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(tmp.path, &rawDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        let v1SQL = """
        PRAGMA user_version = 0;
        CREATE TABLE file_cursors (
            path TEXT PRIMARY KEY,
            inode INTEGER NOT NULL,
            byte_offset INTEGER NOT NULL,
            last_step_idx INTEGER NOT NULL,
            last_gen_idx INTEGER NOT NULL,
            mtime_ns INTEGER NOT NULL
        );
        CREATE TABLE dedupe_state (
            dedupe_key TEXT PRIMARY KEY,
            input_tok INTEGER NOT NULL,
            output_tok INTEGER NOT NULL,
            cache_read INTEGER NOT NULL,
            cache_create INTEGER NOT NULL,
            cost_usd REAL NOT NULL,
            cache_saved REAL NOT NULL
        );
        CREATE TABLE hourly_cube (
            day TEXT NOT NULL,
            hour INTEGER NOT NULL,
            provider TEXT NOT NULL,
            source TEXT NOT NULL,
            model TEXT NOT NULL,
            project TEXT NOT NULL,
            input_tok INTEGER NOT NULL,
            output_tok INTEGER NOT NULL,
            cache_read INTEGER NOT NULL,
            cache_create INTEGER NOT NULL,
            cost_usd REAL NOT NULL,
            cache_saved REAL NOT NULL,
            is_estimated INTEGER NOT NULL,
            turns INTEGER NOT NULL,
            PRIMARY KEY (day, hour, provider, source, model, project)
        );
        CREATE TABLE day_sessions (
            day TEXT NOT NULL,
            provider TEXT NOT NULL,
            project TEXT NOT NULL,
            session_id TEXT NOT NULL,
            PRIMARY KEY (day, provider, project, session_id)
        );
        INSERT INTO dedupe_state VALUES ('legacy-key', 100, 50, 0, 0, 0.5, 0.0);
        INSERT INTO hourly_cube VALUES ('2026-11-26', 10, 'claude', 'claude-code', 'claude-opus-4-7', 'legacy', 100, 50, 0, 0, 0.5, 0.0, 0, 1);
        """
        XCTAssertEqual(sqlite3_exec(rawDB, v1SQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB)

        // Open with RollupStore -> clean atomic upgrade to v3
        do {
            let store = try RollupStore(dbURL: tmp)
            let snapAfterMig = store.buildSnapshot(providerFilter: .all, rangeDays: 30, quotas: [], ingestion: .idle, now: Self.fixedNow)
            XCTAssertTrue(snapAfterMig.projects.isEmpty, "v1->v3 migration must drop stale legacy rows for clean re-index")

            let today = LocalDateFormatting.dayAndHour(from: Self.fixedNow)
            let rec = UsageRecord(
                dedupeKey: "v3-key-1", day: today.day, hour: today.hour,
                provider: "claude", source: "claude-code", model: "claude-opus-4-7",
                project: "milkit", sessionId: "cc:v3-s1",
                inputTokens: 1_000, outputTokens: 200, cacheReadTokens: 0, cacheCreateTokens: 0,
                costUSD: 0.75, cacheSavedUSD: 0, isEstimated: false
            )
            let cur = FileCursor(path: "/tmp/v3.jsonl", inode: 1, byteOffset: 64, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 1)
            try store.saveBatch(records: [rec], cursor: cur)
        }

        // Verify PRAGMA user_version == 3, new columns, and required indexes directly
        var checkDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(tmp.path, &checkDB, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(checkDB) }

        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(checkDB, "PRAGMA user_version;", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 3)
        sqlite3_finalize(stmt)

        var cols = Set<String>()
        XCTAssertEqual(sqlite3_prepare_v2(checkDB, "PRAGMA table_info(dedupe_state);", -1, &stmt, nil), SQLITE_OK)
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 1) { cols.insert(String(cString: c)) }
        }
        sqlite3_finalize(stmt)
        for expected in ["day", "hour", "provider", "source", "model", "project", "session_id"] {
            XCTAssertTrue(cols.contains(expected), "Missing v3 column \(expected) on dedupe_state")
        }

        var indexes = Set<String>()
        XCTAssertEqual(sqlite3_prepare_v2(checkDB, "SELECT name FROM sqlite_master WHERE type='index';", -1, &stmt, nil), SQLITE_OK)
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { indexes.insert(String(cString: c)) }
        }
        sqlite3_finalize(stmt)
        for idx in ["idx_cube_day", "idx_cube_provider_day", "idx_cube_project_day", "idx_dedupe_project_session", "idx_sessions_day", "idx_sessions_project_day", "idx_sessions_session_id"] {
            XCTAssertTrue(indexes.contains(idx), "Missing v3 index \(idx)")
        }

        // Idempotent re-open preserves v3 data
        let reopened = try RollupStore(dbURL: tmp)
        let snap2 = reopened.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle, now: Self.fixedNow)
        XCTAssertEqual(snap2.today.costUSD, 0.75, accuracy: 0.0001)
    }

    func testRollupStoreResetAllRollbackRecoveryAfterInducedError() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-reset-rollback-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(atPath: tmp.path + "-wal")
            try? FileManager.default.removeItem(atPath: tmp.path + "-shm")
        }

        let store = try RollupStore(dbURL: tmp)
        let today = LocalDateFormatting.dayAndHour(from: Self.fixedNow)
        let r1 = UsageRecord(
            dedupeKey: "rb-1", day: today.day, hour: today.hour,
            provider: "claude", source: "claude-code", model: "claude-opus-4-7",
            project: "milkit", sessionId: "cc:rb-1",
            inputTokens: 1_000, outputTokens: 200, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 0.50, cacheSavedUSD: 0, isEstimated: false
        )
        let c1 = FileCursor(path: "/tmp/rb1.jsonl", inode: 1, byteOffset: 100, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 1)
        try store.saveBatch(records: [r1], cursor: c1)

        // Induce mid-transaction failure on the 4th DELETE inside resetAll()
        var helperDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(tmp.path, &helperDB, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { if let helperDB { sqlite3_close(helperDB) } }
        let triggerSQL = "CREATE TRIGGER block_day_sessions_delete BEFORE DELETE ON day_sessions BEGIN SELECT RAISE(ABORT, 'induced_reset_failure'); END;"
        XCTAssertEqual(sqlite3_exec(helperDB, triggerSQL, nil, nil, nil), SQLITE_OK)

        XCTAssertThrowsError(try store.resetAll())

        // Drop trigger and prove transaction rolled back cleanly (data intact + connection NOT wedged)
        XCTAssertEqual(sqlite3_exec(helperDB, "DROP TRIGGER block_day_sessions_delete;", nil, nil, nil), SQLITE_OK)

        let r2 = UsageRecord(
            dedupeKey: "rb-2", day: today.day, hour: today.hour,
            provider: "claude", source: "claude-code", model: "claude-opus-4-7",
            project: "milkit", sessionId: "cc:rb-2",
            inputTokens: 1_000, outputTokens: 200, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 0.25, cacheSavedUSD: 0, isEstimated: false
        )
        let c2 = FileCursor(path: "/tmp/rb2.jsonl", inode: 2, byteOffset: 100, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 2)
        XCTAssertNoThrow(try store.saveBatch(records: [r2], cursor: c2))

        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle, now: Self.fixedNow)
        XCTAssertEqual(snap.today.costUSD, 0.75, accuracy: 0.0001)
    }

    func testRollupStoreSQLiteBusyLockThrowsWithoutWipingV3DB() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-busy-open-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(atPath: tmp.path + "-wal")
            try? FileManager.default.removeItem(atPath: tmp.path + "-shm")
        }

        let today = LocalDateFormatting.dayAndHour(from: Self.fixedNow)
        do {
            let store = try RollupStore(dbURL: tmp)
            let rec = UsageRecord(
                dedupeKey: "keep-1", day: today.day, hour: today.hour,
                provider: "claude", source: "claude-code", model: "claude-opus-4-7",
                project: "milkit", sessionId: "cc:keep-1",
                inputTokens: 5_000, outputTokens: 500, cacheReadTokens: 0, cacheCreateTokens: 0,
                costUSD: 1.25, cacheSavedUSD: 0, isEstimated: false
            )
            try store.saveBatch(
                records: [rec],
                cursor: FileCursor(path: "/tmp/keep.jsonl", inode: 1, byteOffset: 50, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 1)
            )
        }

        // Hold an exclusive write lock on a second connection so openAndMigrate hits SQLITE_BUSY
        var lockDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(tmp.path, &lockDB, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer {
            if let lockDB {
                sqlite3_exec(lockDB, "ROLLBACK;", nil, nil, nil)
                sqlite3_close(lockDB)
            }
        }
        XCTAssertEqual(sqlite3_exec(lockDB, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)

        XCTAssertThrowsError(try RollupStore(dbURL: tmp), "SQLITE_BUSY on startup must throw instead of silently wiping v3 DB")

        // Release lock and verify v3 data survived completely intact
        XCTAssertEqual(sqlite3_exec(lockDB, "ROLLBACK;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(lockDB)
        lockDB = nil

        let recovered = try RollupStore(dbURL: tmp)
        let snap = recovered.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle, now: Self.fixedNow)
        XCTAssertEqual(snap.today.costUSD, 1.25, accuracy: 0.0001)
    }

    func testRollupStoreBuildSnapshotExplainQueryPlanZeroFullScans() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-eqp-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(atPath: tmp.path + "-wal")
            try? FileManager.default.removeItem(atPath: tmp.path + "-shm")
        }

        let store = try RollupStore(dbURL: tmp)
        let today = LocalDateFormatting.dayAndHour(from: Self.fixedNow)
        let rec = UsageRecord(
            dedupeKey: "eqp-1", day: today.day, hour: 12,
            provider: "claude", source: "claude-code", model: "claude-opus-4-7",
            project: "milkit", sessionId: "cc:eqp-1",
            inputTokens: 1_000, outputTokens: 200, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 0.50, cacheSavedUSD: 0, isEstimated: false
        )
        try store.saveBatch(
            records: [rec],
            cursor: FileCursor(path: "/tmp/eqp.jsonl", inode: 1, byteOffset: 10, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 1)
        )

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(tmp.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }

        func assertNoTableScan(_ name: String, sql: String) {
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + sql, -1, &stmt, nil), SQLITE_OK, "Failed preparing \(name)")
            defer { sqlite3_finalize(stmt) }
            var details: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(stmt, 3) {
                    details.append(String(cString: c))
                }
            }
            let joined = details.joined(separator: " | ")
            XCTAssertFalse(joined.contains("SCAN hourly_cube"), "\(name) performed full SCAN on hourly_cube: \(joined)")
            XCTAssertFalse(joined.contains("SCAN day_sessions"), "\(name) performed full SCAN on day_sessions: \(joined)")
            XCTAssertTrue(joined.contains("SEARCH"), "\(name) expected indexed SEARCH plan: \(joined)")
        }

        for provSuffix in ["", " AND provider = 'claude'"] {
            let tag = provSuffix.isEmpty ? "all" : "claude"
            assertNoTableScan("sesSQL[\(tag)]", sql: "SELECT day, COUNT(*) FROM day_sessions WHERE day >= '2026-01-01' AND day <= '2026-11-26'\(provSuffix) GROUP BY day")
            assertNoTableScan("topProjSQL[\(tag)]", sql: "SELECT day, project, SUM(cost_usd) FROM hourly_cube WHERE day >= '2026-01-01' AND day <= '2026-11-26'\(provSuffix) GROUP BY day, +project")
            assertNoTableScan("dailySQL[\(tag)]", sql: "SELECT day, SUM(cost_usd) FROM hourly_cube WHERE day >= '2026-01-01' AND day <= '2026-11-26'\(provSuffix) GROUP BY day")
            assertNoTableScan("psSQL[\(tag)]", sql: "SELECT project, COUNT(DISTINCT session_id) FROM day_sessions WHERE day >= '2026-10-28' AND day <= '2026-11-26'\(provSuffix) GROUP BY +project")
            assertNoTableScan("sparkSQL[\(tag)]", sql: "SELECT project, day, SUM(cost_usd) FROM hourly_cube WHERE day >= '2026-11-13' AND day <= '2026-11-26'\(provSuffix) GROUP BY +project, +day")
            assertNoTableScan("projSQL[\(tag)]", sql: "SELECT project, SUM(cost_usd) FROM hourly_cube WHERE day >= '2026-10-28' AND day <= '2026-11-26'\(provSuffix) GROUP BY +project ORDER BY SUM(cost_usd) DESC LIMIT 60")
            assertNoTableScan("modelSQL[\(tag)]", sql: "SELECT model, provider, SUM(cost_usd) FROM hourly_cube WHERE day >= '2026-10-28' AND day <= '2026-11-26'\(provSuffix) GROUP BY model, provider ORDER BY SUM(cost_usd) DESC LIMIT 40")
            assertNoTableScan("rhythmSQL[\(tag)]", sql: "SELECT day, hour, SUM(cost_usd) FROM hourly_cube WHERE day >= '2026-10-28' AND day <= '2026-11-26'\(provSuffix) GROUP BY day, hour")
            assertNoTableScan("curTotalsSQL[\(tag)]", sql: "SELECT SUM(cost_usd) FROM hourly_cube WHERE day >= '2026-10-28' AND day <= '2026-11-26'\(provSuffix)")
            assertNoTableScan("curSesSQL[\(tag)]", sql: "SELECT COUNT(DISTINCT session_id) FROM day_sessions WHERE day >= '2026-10-28' AND day <= '2026-11-26'\(provSuffix)")
        }
        assertNoTableScan("lastActiveSQL", sql: "SELECT day FROM hourly_cube WHERE provider = 'claude' AND day <= '2026-11-26' AND (cost_usd > 0 OR (input_tok + output_tok + cache_read + cache_create) > 0) ORDER BY day DESC LIMIT 1")
        assertNoTableScan("provSesSQL", sql: "SELECT provider, COUNT(DISTINCT session_id) FROM day_sessions WHERE day >= '2026-10-28' AND day <= '2026-11-26' GROUP BY +provider")
        assertNoTableScan("provRangeSQL", sql: "SELECT provider, SUM(cost_usd) FROM hourly_cube WHERE day >= '2026-10-28' AND day <= '2026-11-26' GROUP BY +provider")
    }

    func testRollupStoreOutputRatioFutureDateProjectDetailOver365AndGregorian() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-edge-store-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(atPath: tmp.path + "-wal")
            try? FileManager.default.removeItem(atPath: tmp.path + "-shm")
        }

        let store = try RollupStore(dbURL: tmp)
        let now = Self.fixedNow
        let cal = Self.localGregorianCalendar
        let todayStart = cal.startOfDay(for: now)
        func dayKey(_ offset: Int) -> String {
            let d = cal.date(byAdding: .day, value: offset, to: todayStart) ?? todayStart
            return LocalDateFormatting.dayAndHour(from: d).day
        }

        let todayKey = dayKey(0)
        let tomorrowKey = dayKey(1)
        let old400Key = dayKey(-400)
        let cur = FileCursor(path: "/tmp/edge.jsonl", inode: 1, byteOffset: 100, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 1)

        // 1. 100%-cached Codex turn (inputTokens == 0, cacheRead == 500_000, output == 20_000) -> ratio = 0.04 (never 20000x!)
        let cachedTurn = UsageRecord(
            dedupeKey: "cached-1", day: todayKey, hour: 10,
            provider: ProviderKind.codex.rawValue, source: "codex-cli",
            model: "gpt-5.3-codex", project: "milkit", sessionId: "codex:c1",
            inputTokens: 0, outputTokens: 20_000, cacheReadTokens: 500_000, cacheCreateTokens: 0,
            costUSD: 2.0, cacheSavedUSD: 0.5, isEstimated: false
        )
        // 2. Future-dated row (tomorrow) must be excluded from current-range queries
        let futureTurn = UsageRecord(
            dedupeKey: "future-1", day: tomorrowKey, hour: 10,
            provider: ProviderKind.claude.rawValue, source: "claude-code",
            model: "claude-opus-4-7", project: "milkit", sessionId: "cc:future",
            inputTokens: 100_000, outputTokens: 50_000, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 99.0, cacheSavedUSD: 0.0, isEstimated: false
        )
        // 3. Row 400 days ago for fetchProjectDetail(rangeDays: 500)
        let oldTurn = UsageRecord(
            dedupeKey: "old-400", day: old400Key, hour: 8,
            provider: ProviderKind.claude.rawValue, source: "claude-code",
            model: "claude-opus-4-7", project: "milkit", sessionId: "cc:old400",
            inputTokens: 10_000, outputTokens: 5_000, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 3.0, cacheSavedUSD: 0.0, isEstimated: false
        )
        try store.saveBatch(records: [cachedTurn, futureTurn, oldTurn], cursor: cur)

        let snap = store.buildSnapshot(providerFilter: .all, rangeDays: 7, quotas: [], ingestion: .idle, now: now)
        XCTAssertTrue(snap.analytics.efficiency.outputToInputRatio.isFinite)
        XCTAssertEqual(snap.analytics.efficiency.outputToInputRatio, 20_000.0 / 500_000.0, accuracy: 0.0001)
        XCTAssertEqual(snap.today.day, todayKey)
        XCTAssertEqual(snap.today.costUSD, 2.0, accuracy: 0.0001)
        XCTAssertEqual(snap.projects.first?.costUSD ?? -1, 2.0, accuracy: 0.0001)
        XCTAssertEqual(snap.projects.first?.lastActiveDay, todayKey)
        XCTAssertNotEqual(snap.analytics.providerSummaries.first(where: { $0.provider == .claude })?.lastActiveDay, tomorrowKey)
        XCTAssertEqual(snap.analytics.providerSummaries.first(where: { $0.provider == .claude })?.lastActiveDay, old400Key)

        // Gregorian weekday consistency
        let expectedWeekday = (cal.component(.weekday, from: todayStart) + 5) % 7
        XCTAssertEqual(snap.analytics.peakWeekday, expectedWeekday)

        // fetchProjectDetail(rangeDays: >365) preserves newest 365 days ending today while summing full 500d window
        let detail500 = store.fetchProjectDetail(project: "milkit", rangeDays: 500, provider: .all, now: now)
        XCTAssertEqual(detail500.totalCostUSD, 5.0, accuracy: 0.0001) // $2 today + $3 at -400d (excludes $99 tomorrow)
        XCTAssertEqual(detail500.dailySeries.count, 365)
        XCTAssertEqual(detail500.dailySeries.last?.dayKey, todayKey)
        XCTAssertEqual(detail500.dailySeries.last?.costUSD ?? -1, 2.0, accuracy: 0.0001)
    }

    func testRollupStoreReattributeAndShouldMigrateProjectInvariants() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-inv-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(atPath: tmp.path + "-wal")
            try? FileManager.default.removeItem(atPath: tmp.path + "-shm")
        }

        let store = try RollupStore(dbURL: tmp)
        let cal = Self.localGregorianCalendar
        let d0 = LocalDateFormatting.dayAndHour(from: Self.fixedNow).day
        let d1 = LocalDateFormatting.dayAndHour(from: cal.date(byAdding: .day, value: -1, to: Self.fixedNow)!).day
        let cur = FileCursor(path: "/tmp/inv.jsonl", inode: 1, byteOffset: 100, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 1)

        let sessA = "aaaaaaaa-1111-2222-3333-444444444444"
        let sessB = "bbbbbbbb-1111-2222-3333-444444444444"

        let initial: [UsageRecord] = [
            // Session A in general across 2 days & 2 models
            UsageRecord(
                dedupeKey: "agy:a1", day: d0, hour: 10,
                provider: "antigravity", source: "agy-default", model: "gemini-3-pro",
                project: "general", sessionId: "agy:\(sessA)",
                inputTokens: 10_000, outputTokens: 2_000, cacheReadTokens: 5_000, cacheCreateTokens: 1_000,
                costUSD: 0.40, cacheSavedUSD: 0.05, isEstimated: false
            ),
            UsageRecord(
                dedupeKey: "agy:a2", day: d1, hour: 15,
                provider: "antigravity", source: "agy-default", model: "gemini-3-flash",
                project: "general", sessionId: "agy:\(sessA)",
                inputTokens: 8_000, outputTokens: 1_500, cacheReadTokens: 2_000, cacheCreateTokens: 0,
                costUSD: 0.15, cacheSavedUSD: 0.02, isEstimated: false
            ),
            // Session B shares exact same (d0, 10, gemini-3-pro) "general" bucket and stays "general"
            UsageRecord(
                dedupeKey: "agy:b1", day: d0, hour: 10,
                provider: "antigravity", source: "agy-default", model: "gemini-3-pro",
                project: "general", sessionId: "agy:\(sessB)",
                inputTokens: 4_000, outputTokens: 800, cacheReadTokens: 1_000, cacheCreateTokens: 500,
                costUSD: 0.20, cacheSavedUSD: 0.01, isEstimated: false
            ),
            // Same-key streaming record starting as "general" (will migrate via shouldMigrateProject)
            UsageRecord(
                dedupeKey: "cc:mig:1", day: d0, hour: 11,
                provider: "claude", source: "claude-code", model: "claude-opus-4-7",
                project: "general", sessionId: "cc:mig-s1",
                inputTokens: 2_000, outputTokens: 100, cacheReadTokens: 3_000, cacheCreateTokens: 200,
                costUSD: 0.05, cacheSavedUSD: 0.01, isEstimated: false
            )
        ]
        try store.saveBatch(records: initial, cursor: cur)

        // 1. Same-key streaming migration from "general" -> "aurora-app"
        let migratedTurn = UsageRecord(
            dedupeKey: "cc:mig:1", day: d0, hour: 11,
            provider: "claude", source: "claude-code", model: "claude-opus-4-7",
            project: "aurora-app", sessionId: "cc:mig-s1",
            inputTokens: 2_000, outputTokens: 350, cacheReadTokens: 3_000, cacheCreateTokens: 200,
            costUSD: 0.12, cacheSavedUSD: 0.01, isEstimated: false
        )
        try store.saveBatch(records: [migratedTurn], cursor: cur)

        // 2. Reattribute Session A only ("general" -> "nebula-api"), leaving Session B in "general"
        let moved = try store.reattributeGeneralSessions([sessA: "nebula-api"])
        XCTAssertEqual(moved, 1)

        // 3. Subsequent streaming update for Session A after reattribution
        let postReattr = UsageRecord(
            dedupeKey: "agy:a1", day: d0, hour: 10,
            provider: "antigravity", source: "agy-default", model: "gemini-3-pro",
            project: "nebula-api", sessionId: "agy:\(sessA)",
            inputTokens: 10_000, outputTokens: 3_000, cacheReadTokens: 5_000, cacheCreateTokens: 1_000,
            costUSD: 0.55, cacheSavedUSD: 0.05, isEstimated: false
        )
        try store.saveBatch(records: [postReattr], cursor: cur)

        // Assert strict SUM(hourly_cube) == SUM(dedupe_state) globally and per project
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(tmp.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }

        struct Totals {
            var inTok: Int64, outTok: Int64, cr: Int64, cc: Int64, cost: Double, saved: Double, turns: Int64
        }
        func fetchTotals(_ sql: String) -> Totals {
            var s: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &s, nil), SQLITE_OK)
            defer { sqlite3_finalize(s) }
            XCTAssertEqual(sqlite3_step(s), SQLITE_ROW)
            return Totals(
                inTok: sqlite3_column_int64(s, 0),
                outTok: sqlite3_column_int64(s, 1),
                cr: sqlite3_column_int64(s, 2),
                cc: sqlite3_column_int64(s, 3),
                cost: sqlite3_column_double(s, 4),
                saved: sqlite3_column_double(s, 5),
                turns: sqlite3_column_int64(s, 6)
            )
        }

        for projClause in ["", " WHERE project = 'nebula-api'", " WHERE project = 'general'", " WHERE project = 'aurora-app'"] {
            let cube = fetchTotals("SELECT COALESCE(SUM(input_tok),0), COALESCE(SUM(output_tok),0), COALESCE(SUM(cache_read),0), COALESCE(SUM(cache_create),0), COALESCE(SUM(cost_usd),0), COALESCE(SUM(cache_saved),0), COALESCE(SUM(turns),0) FROM hourly_cube\(projClause)")
            let dedupe = fetchTotals("SELECT COALESCE(SUM(input_tok),0), COALESCE(SUM(output_tok),0), COALESCE(SUM(cache_read),0), COALESCE(SUM(cache_create),0), COALESCE(SUM(cost_usd),0), COALESCE(SUM(cache_saved),0), COUNT(*) FROM dedupe_state\(projClause)")
            XCTAssertEqual(cube.inTok, dedupe.inTok, "input_tok mismatch\(projClause)")
            XCTAssertEqual(cube.outTok, dedupe.outTok, "output_tok mismatch\(projClause)")
            XCTAssertEqual(cube.cr, dedupe.cr, "cache_read mismatch\(projClause)")
            XCTAssertEqual(cube.cc, dedupe.cc, "cache_create mismatch\(projClause)")
            XCTAssertEqual(cube.cost, dedupe.cost, accuracy: 0.0001, "cost mismatch\(projClause)")
            XCTAssertEqual(cube.saved, dedupe.saved, accuracy: 0.0001, "saved mismatch\(projClause)")
            XCTAssertEqual(cube.turns, dedupe.turns, "turns mismatch\(projClause)")
        }
    }

    // MARK: - UsageEngine, FSEventsWatcher, SoundEngine & AppState Regression Suite

    func testUsageEngineOutOfOrderUpdateQueryAndExplicitDayBreakdown() async throws {
        try await withClearedQuotaEnvAsync {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("milkit-eng-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let dbURL = tmpDir.appendingPathComponent("usage.sqlite")
            // Seed on yesterday so 7D/30D snapshots and dayBreakdown are 100% immune to midnight rollovers
            let cal = Self.localGregorianCalendar
            let seedDate = cal.date(byAdding: .day, value: -1, to: Date()) ?? Date()
            let seedDay = LocalDateFormatting.dayAndHour(from: seedDate)
            do {
                let seedStore = try RollupStore(dbURL: dbURL)
                let cur = FileCursor(path: "/tmp/eng-seed.jsonl", inode: 1, byteOffset: 100, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 1)
                let claudeRec = UsageRecord(
                    dedupeKey: "eng-cc-1", day: seedDay.day, hour: 12,
                    provider: ProviderKind.claude.rawValue, source: "claude-code",
                    model: "claude-opus-4-7", project: "alpha-proj", sessionId: "cc:e1",
                    inputTokens: 10_000, outputTokens: 1_000, cacheReadTokens: 0, cacheCreateTokens: 0,
                    costUSD: 3.0, cacheSavedUSD: 0, isEstimated: false
                )
                let codexRec = UsageRecord(
                    dedupeKey: "eng-cx-1", day: seedDay.day, hour: 12,
                    provider: ProviderKind.codex.rawValue, source: "codex-cli",
                    model: "gpt-5.3-codex", project: "beta-proj", sessionId: "codex:e2",
                    inputTokens: 5_000, outputTokens: 500, cacheReadTokens: 0, cacheCreateTokens: 0,
                    costUSD: 1.0, cacheSavedUSD: 0, isEstimated: false
                )
                try seedStore.saveBatch(records: [claudeRec, codexRec], cursor: cur)
            }

            let engine = try UsageEngine(home: tmpDir, dbURL: dbURL)

            // Newer generation (2 -> .codex) lands first
            let res2 = await engine.updateQuery(provider: .codex, rangeDays: 7, generation: 2)
            let unwrapped2 = try XCTUnwrap(res2)
            XCTAssertEqual(unwrapped2.sequence, 1)
            XCTAssertEqual(unwrapped2.snapshot.projects.map(\.project), ["beta-proj"])
            XCTAssertEqual(unwrapped2.snapshot.projects.first?.costUSD ?? -1, 1.0, accuracy: 0.0001)

            // Stale out-of-order generation (1 -> .claude) MUST be rejected and NOT overwrite engine filter
            let stale1 = await engine.updateQuery(provider: .claude, rangeDays: 30, generation: 1)
            XCTAssertNil(stale1)

            let targetDay = try XCTUnwrap(unwrapped2.snapshot.dailySeries.first(where: { $0.day == seedDay.day }))

            // Default dayBreakdown must still reflect .codex (not reverted to .claude)
            let defaultDay = await engine.dayBreakdown(for: targetDay)
            XCTAssertEqual(defaultDay.projects.map(\.project), ["beta-proj"])

            // Explicit provider parameter isolates breakdown without mutating engine filter
            let explicitClaude = await engine.dayBreakdown(for: targetDay, provider: .claude)
            XCTAssertEqual(explicitClaude.projects.map(\.project), ["alpha-proj"])

            let stillCodex = await engine.dayBreakdown(for: targetDay)
            XCTAssertEqual(stillCodex.projects.map(\.project), ["beta-proj"])

            // Generation 3 advances monotonic sequence
            let res3Raw = await engine.updateQuery(provider: .all, rangeDays: 30, generation: 3)
            let res3 = try XCTUnwrap(res3Raw)
            XCTAssertGreaterThan(res3.sequence, unwrapped2.sequence)
            XCTAssertEqual(res3.snapshot.projects.reduce(0.0) { $0 + $1.costUSD }, 4.0, accuracy: 0.0001)
        }
    }

    func testFSEventsWatcherRepeatedStartStopAndDeinitSafety() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-fsevents-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        for i in 0..<3 {
            var watcher: FSEventsWatcher? = FSEventsWatcher(paths: [tmpDir.path], latency: 0.02) { _ in }
            watcher?.start()
            watcher?.start() // repeated start must stop prior stream cleanly
            try "ping-\(i)".write(to: tmpDir.appendingPathComponent("f\(i).jsonl"), atomically: true, encoding: .utf8)
            watcher?.stop()
            watcher?.stop() // idempotent stop
            watcher?.start()
            watcher = nil // deinit must drain queue safely with zero UAF/deadlock
        }
    }

    @MainActor
    func testSoundEngineNaNVolumeClampAndPlaybackGating() {
        let engine = SoundEngine.shared
        let origEnabled = engine.isEnabled
        let origVolume = engine.volume
        defer {
            engine.isEnabled = origEnabled
            engine.volume = origVolume
        }

        // Use high synthetic timestamp base so tests never collide with real clock
        let t0: CFAbsoluteTime = 2_000_000_000.0

        // Non-finite and near-zero volumes must never clamp NaN to 1.0
        engine.isEnabled = true
        for badVol in [Float.nan, Float.infinity, -Float.infinity, -0.5, 0.0, 0.001] {
            engine.volume = badVol
            XCTAssertNil(engine.evaluatePlayback(.click, now: t0, bypassRateLimit: true, ignoreMute: true))
        }

        // Clamping above 1.0
        engine.volume = 2.5
        XCTAssertEqual(engine.evaluatePlayback(.click, now: t0, bypassRateLimit: true, ignoreMute: false) ?? -1, 1.0, accuracy: 0.0001)

        // Mute gating: bypassRateLimit does NOT bypass mute unless ignoreMute is true
        engine.isEnabled = false
        engine.volume = 0.5
        XCTAssertNil(engine.evaluatePlayback(.liveChime, now: t0 + 100, bypassRateLimit: true, ignoreMute: false))
        XCTAssertEqual(engine.evaluatePlayback(.liveChime, now: t0 + 100, bypassRateLimit: true, ignoreMute: true) ?? -1, 0.5, accuracy: 0.0001)

        // Rate-limit gating when enabled
        engine.isEnabled = true
        let first = engine.evaluatePlayback(.hoverTick, now: t0 + 200, bypassRateLimit: false, ignoreMute: false)
        XCTAssertEqual(first ?? -1, 0.5, accuracy: 0.0001)
        let rateLimited = engine.evaluatePlayback(.hoverTick, now: t0 + 200.005, bypassRateLimit: false, ignoreMute: false)
        XCTAssertNil(rateLimited)
        let bypassed = engine.evaluatePlayback(.hoverTick, now: t0 + 200.005, bypassRateLimit: true, ignoreMute: false)
        XCTAssertEqual(bypassed ?? -1, 0.5, accuracy: 0.0001)

        // Headless test-host play() remains silent no-op
        engine.play(.liveChime, bypassRateLimit: true, ignoreMute: true)
    }

    @MainActor
    func testAppStateSpendPreviewAndSelectProjectClearsStaleDetail() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-appstate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dbURL = tmpDir.appendingPathComponent("usage.sqlite")
        let cal = Self.localGregorianCalendar
        let seedDate = cal.date(byAdding: .day, value: -1, to: Date()) ?? Date()
        let seedDay = LocalDateFormatting.dayAndHour(from: seedDate)
        do {
            let store = try RollupStore(dbURL: dbURL)
            let cur = FileCursor(path: "/tmp/appstate.jsonl", inode: 1, byteOffset: 100, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: 1)
            let rA = UsageRecord(
                dedupeKey: "as-a", day: seedDay.day, hour: 12,
                provider: "claude", source: "claude-code", model: "claude-opus-4-7",
                project: "alpha-app", sessionId: "cc:a",
                inputTokens: 1_000, outputTokens: 200, cacheReadTokens: 0, cacheCreateTokens: 0,
                costUSD: 2.0, cacheSavedUSD: 0, isEstimated: false
            )
            let rB = UsageRecord(
                dedupeKey: "as-b", day: seedDay.day, hour: 12,
                provider: "codex", source: "codex-cli", model: "gpt-5.3-codex",
                project: "beta-app", sessionId: "codex:b",
                inputTokens: 2_000, outputTokens: 400, cacheReadTokens: 0, cacheCreateTokens: 0,
                costUSD: 5.0, cacheSavedUSD: 0, isEstimated: false
            )
            try store.saveBatch(records: [rA, rB], cursor: cur)
        }

        let state = AppState()
        let engine = try UsageEngine(home: tmpDir, dbURL: dbURL)
        state.attachEngineForTesting(engine)

        // Real spend delta must survive triggerSpendPreview() unclobbered
        let realDelta = SpendDeltaEvent(
            costUSD: 0.45,
            tokens: 12_000,
            cacheSavedUSD: 0.10,
            turns: 1,
            byProvider: [.claude: 0.45],
            byProject: ["alpha-app": 0.45],
            topProvider: .claude,
            topProject: "alpha-app",
            topModel: "claude-opus-4-7",
            isPreview: false
        )
        let nilProjDelta = SpendDeltaEvent(costUSD: 0.05, topProvider: .codex, topProject: nil, isPreview: false)
        state.recentSpendDeltas = [realDelta, nilProjDelta]
        state.lastSpendDelta = realDelta
        state.spendEventID = realDelta.id
        XCTAssertEqual(state.lastActiveProject, "alpha-app", "lastActiveProject must skip empty/nil topProject entries")

        state.triggerSpendPreview()
        XCTAssertEqual(state.lastSpendDelta?.id, realDelta.id)
        XCTAssertEqual(state.lastSpendDelta?.isPreview, false)
        XCTAssertEqual(state.lastSpendPreview?.isPreview, true)
        XCTAssertEqual(state.activeSpendReaction?.id, state.lastSpendPreview?.id)

        // selectProject loads alpha-app, then immediately clears stale detail when switching to beta-app
        state.selectProject("alpha-app")
        for _ in 0..<50 where state.selectedProjectDetail == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(state.selectedProjectDetail?.project, "alpha-app")
        XCTAssertEqual(state.selectedProjectDetail?.totalCostUSD ?? -1, 2.0, accuracy: 0.0001)

        state.selectProject("beta-app")
        XCTAssertEqual(state.selectedProject, "beta-app")
        XCTAssertNil(state.selectedProjectDetail, "Switching projects must clear stale detail synchronously")
        XCTAssertTrue(state.isLoadingProjectDetail)

        for _ in 0..<50 where state.isLoadingProjectDetail {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(state.selectedProjectDetail?.project, "beta-app")
        XCTAssertEqual(state.selectedProjectDetail?.totalCostUSD ?? -1, 5.0, accuracy: 0.0001)
    }

    // MARK: - Parsers, Pricing, Protobuf, Quota & Models Regression Suite

    func testAntigravityDBParserSQLiteBusyStreamingGenMetadataAndNon3TerminalSteps() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-agy-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let convUUID = "11111111-2222-3333-4444-555555555555"
        let dbURL = tmpDir.appendingPathComponent("\(convUUID).db")

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }

        let schema = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, status INTEGER NOT NULL, metadata BLOB);
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)

        func insertBlob(_ sql: String, idx: Int64, status: Int32? = nil, data: Data) {
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, idx)
            let blobIdx: Int32
            if let status {
                sqlite3_bind_int(stmt, 2, status)
                blobIdx = 3
            } else {
                blobIdx = 2
            }
            data.withUnsafeBytes { raw in
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                sqlite3_bind_blob(stmt, blobIdx, raw.baseAddress, Int32(raw.count), transient)
            }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }

        let epoch: UInt64 = 1_795_694_400
        // gen_metadata: idx 0 has streaming usage (100 out), idx 1 is empty/in-progress (no usage)
        let gen0Initial = Self.makeAgyGenMetadataBlob(
            usage: Self.makeAgyUsageBlob(input: 1_000, output: 100, responseId: "resp-gen-0")
        )
        let gen1Empty = Self.makeAgyGenMetadataBlob(usage: nil)
        insertBlob("INSERT OR REPLACE INTO gen_metadata(idx, data) VALUES (?, ?)", idx: 0, data: gen0Initial)
        insertBlob("INSERT OR REPLACE INTO gen_metadata(idx, data) VALUES (?, ?)", idx: 1, data: gen1Empty)

        // steps: sparse idx 2 with non-3 terminal status (4 = cancelled/error), idx 5 status 3 with usage,
        //        idx 6 status 2 (still running), idx 7 status 3
        insertBlob("INSERT OR REPLACE INTO steps(idx, status, metadata) VALUES (?, ?, ?)", idx: 2, status: 4, data: Self.makeAgyStepMetadataBlob(epochSec: epoch, usage: nil))
        insertBlob("INSERT OR REPLACE INTO steps(idx, status, metadata) VALUES (?, ?, ?)", idx: 5, status: 3, data: Self.makeAgyStepMetadataBlob(epochSec: epoch, usage: Self.makeAgyUsageBlob(input: 2_000, output: 300, responseId: "resp-step-5")))
        insertBlob("INSERT OR REPLACE INTO steps(idx, status, metadata) VALUES (?, ?, ?)", idx: 6, status: 2, data: Self.makeAgyStepMetadataBlob(epochSec: epoch, usage: nil))
        insertBlob("INSERT OR REPLACE INTO steps(idx, status, metadata) VALUES (?, ?, ?)", idx: 7, status: 3, data: Self.makeAgyStepMetadataBlob(epochSec: epoch, usage: nil))

        // 1. SQLITE_BUSY (active WAL with -shm + exclusive writer lock) returns nil without advancing mtimeNs
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA locking_mode = EXCLUSIVE; BEGIN EXCLUSIVE; UPDATE steps SET status = status WHERE idx = 2;", nil, nil, nil), SQLITE_OK)
        let busyRes = AntigravityDBParser.parseIncremental(
            dbURL: dbURL,
            sourceName: "agy-default",
            projectMap: [convUUID: "milkit"],
            existingCursor: nil
        )
        XCTAssertNil(busyRes, "SQLITE_BUSY must return nil so caller never advances mtimeNs")
        XCTAssertEqual(sqlite3_exec(db, "ROLLBACK; PRAGMA locking_mode = NORMAL; SELECT 1 FROM steps LIMIT 1;", nil, nil, nil), SQLITE_OK)

        // 2. Initial parse succeeds: maxGenIdx == 0 (did not skip empty idx 1), maxFinalStep == 5 (crossed status 4 & gap, stopped before status 2)
        let p1 = try XCTUnwrap(AntigravityDBParser.parseIncremental(
            dbURL: dbURL,
            sourceName: "agy-default",
            projectMap: [convUUID: "milkit"],
            existingCursor: nil
        ))
        XCTAssertEqual(p1.cursor.lastGenIdx, 0)
        XCTAssertEqual(p1.cursor.lastStepIdx, 5)
        XCTAssertEqual(p1.records.count, 2) // resp-step-5 + resp-gen-0

        // 3. Stream update to gen_metadata idx 0 (output 100 -> 250), populate idx 1, and finalize step idx 6 (status 2 -> 3)
        let gen0Updated = Self.makeAgyGenMetadataBlob(
            usage: Self.makeAgyUsageBlob(input: 1_000, output: 250, responseId: "resp-gen-0")
        )
        let gen1Filled = Self.makeAgyGenMetadataBlob(
            usage: Self.makeAgyUsageBlob(input: 500, output: 400, responseId: "resp-gen-1")
        )
        insertBlob("INSERT OR REPLACE INTO gen_metadata(idx, data) VALUES (?, ?)", idx: 0, data: gen0Updated)
        insertBlob("INSERT OR REPLACE INTO gen_metadata(idx, data) VALUES (?, ?)", idx: 1, data: gen1Filled)
        insertBlob("INSERT OR REPLACE INTO steps(idx, status, metadata) VALUES (?, ?, ?)", idx: 6, status: 3, data: Self.makeAgyStepMetadataBlob(epochSec: epoch, usage: Self.makeAgyUsageBlob(input: 800, output: 150, responseId: "resp-step-6")))

        // Force distinct mtimeNs in cursor so fast-path skip isn't triggered within same filesystem tick
        let prevCursor = FileCursor(
            path: p1.cursor.path,
            inode: p1.cursor.inode,
            byteOffset: p1.cursor.byteOffset,
            lastStepIdx: p1.cursor.lastStepIdx,
            lastGenIdx: p1.cursor.lastGenIdx,
            mtimeNs: p1.cursor.mtimeNs - 1
        )
        let p2 = try XCTUnwrap(AntigravityDBParser.parseIncremental(
            dbURL: dbURL,
            sourceName: "agy-default",
            projectMap: [convUUID: "milkit"],
            existingCursor: prevCursor
        ))
        XCTAssertEqual(p2.cursor.lastGenIdx, 1)
        XCTAssertEqual(p2.cursor.lastStepIdx, 7)
        let recGen0 = try XCTUnwrap(p2.records.first(where: { $0.dedupeKey == "agy:resp-gen-0" }))
        XCTAssertEqual(recGen0.outputTokens, 250)
        XCTAssertNotNil(p2.records.first(where: { $0.dedupeKey == "agy:resp-gen-1" }))
        XCTAssertNotNil(p2.records.first(where: { $0.dedupeKey == "agy:resp-step-6" }))
    }

    func testClaudeJSONLParserIncrementalSessionPinningAndCacheCreationRemainder() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-cc-pin-\(UUID().uuidString)", isDirectory: true)
        let projDir = tmpRoot
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent("-Users-alice-Developer-fallback-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let fileURL = projDir.appendingPathComponent("sess-pin.jsonl")
        // Turn 1: real cwd + cache_creation_input_tokens (1M) > explicit 5m (0) + 1h (200k) -> 800k remainder billed at 5m (1.25x)
        let turn1 = #"{"type":"assistant","requestId":"r1","sessionId":"s-pin","cwd":"/Users/alice/Developer/pinned-real-repo","timestamp":"2026-11-26T12:00:00Z","message":{"id":"m1","model":"claude-haiku-5-5","usage":{"input_tokens":0,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":1000000,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":200000}}}}"# + "\n"
        try turn1.write(to: fileURL, atomically: true, encoding: .utf8)

        let p1 = try XCTUnwrap(ClaudeJSONLParser.parseIncremental(fileURL: fileURL, existingCursor: nil))
        let rec1 = try XCTUnwrap(p1.records.first)
        XCTAssertEqual(rec1.project, "pinned-real-repo")
        // claude-haiku-5-5 ($1/M base): 200k * 2.0 ($0.40) + 800k * 1.25 ($1.00) = $1.40
        XCTAssertEqual(rec1.costUSD, 1.40, accuracy: 0.001)

        // Append Turn 2 with temp/noise cwd -> must retain pinned-real-repo across incremental call
        let turn2 = #"{"type":"assistant","requestId":"r2","sessionId":"s-pin","cwd":"/tmp/scratch-dir","timestamp":"2026-11-26T12:01:00Z","message":{"id":"m2","model":"claude-haiku-5-5","usage":{"input_tokens":0,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":400000,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0}}}}"# + "\n"
        let fh = try FileHandle(forWritingTo: fileURL)
        defer { try? fh.close() }
        try fh.seekToEnd()
        try fh.write(contentsOf: Data(turn2.utf8))
        try fh.close()

        let p2 = try XCTUnwrap(ClaudeJSONLParser.parseIncremental(fileURL: fileURL, existingCursor: p1.cursor))
        let rec2 = try XCTUnwrap(p2.records.first)
        XCTAssertEqual(rec2.project, "pinned-real-repo", "pinnedSessionProject must persist across incremental parses")
        // 400k unallocated remainder billed at 5m rate (1.25x * $1.00 * 0.4 = $0.50), not $0
        XCTAssertEqual(rec2.costUSD, 0.50, accuracy: 0.001)
    }

    func testCodexJSONLParserZeroTotalTokensAvoidsKeyCollision() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-codex-zero-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("rollout-zero.jsonl")
        let content = """
        {"timestamp":"2026-11-26T14:00:00Z","type":"session_meta","payload":{"id":"cx-zero","cwd":"/Users/alice/Developer/milkit"}}
        {"timestamp":"2026-11-26T14:00:01Z","type":"turn_context","payload":{"model":"gpt-5.3-codex"}}
        {"timestamp":"2026-11-26T14:00:05Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":100},"total_token_usage":{"total_tokens":0}}}}
        {"timestamp":"2026-11-26T14:00:10Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":2000,"cached_input_tokens":0,"output_tokens":200},"total_token_usage":{"total_tokens":0}}}}
        """ + "\n"
        try content.write(to: fileURL, atomically: true, encoding: .utf8)

        let parsed = try XCTUnwrap(CodexJSONLParser.parseIncremental(fileURL: fileURL, existingCursor: nil))
        XCTAssertEqual(parsed.records.count, 2)
        XCTAssertNotEqual(parsed.records[0].dedupeKey, "codex:cx-zero:total:0")
        XCTAssertNotEqual(parsed.records[0].dedupeKey, parsed.records[1].dedupeKey)
    }

    func testProjectNormalizerAdversarialPaths() throws {
        // Leftmost dev-root marker after -Users-<user> prevents hijacking by later markers in project name
        XCTAssertEqual(
            ProjectNormalizer.fromClaudeFolderName("-Users-alice-code-my-developer-portal"),
            "my-developer-portal"
        )
        XCTAssertEqual(
            ProjectNormalizer.fromClaudeFolderName("-Users-alice-src-claude-code-plugin"),
            "claude-code-plugin"
        )
        XCTAssertEqual(
            ProjectNormalizer.fromClaudeFolderName("-Users-john-doe-Developer-my-app"),
            "my-app"
        )

        // Real project subdir named Caches must NOT be discarded; only /Library/Caches and /.cache are noise
        XCTAssertEqual(
            ProjectNormalizer.fromDirectoryPath("/Users/alice/Developer/my-app/Sources/Caches/ImageCache"),
            "my-app"
        )
        XCTAssertEqual(
            ProjectNormalizer.fromDirectoryPath("/Users/alice/Library/Caches/com.apple.foo"),
            "general"
        )
        XCTAssertEqual(
            ProjectNormalizer.fromDirectoryPath("/Users/alice/.cache/pip"),
            "general"
        )
        XCTAssertEqual(
            ProjectNormalizer.fromClaudeFolderName("-Users-alice-Library-Caches-foo"),
            "general"
        )

        // Unanchored dev-root names inside a git repo must not hijack project identity
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-adv-norm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        let repo = tmpRoot.appendingPathComponent("client-app", isDirectory: true)
        let codeSub = repo.appendingPathComponent("code", isDirectory: true)
        let sitesSub = repo.appendingPathComponent("sites/landing", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codeSub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sitesSub, withIntermediateDirectories: true)

        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath(codeSub.path), "client-app")
        XCTAssertEqual(ProjectNormalizer.fromDirectoryPath(sitesSub.path), "client-app")

        // localhost file URI stripping
        XCTAssertEqual(
            ProjectNormalizer.fromWorkspaceURI("file://localhost/Users/alice/Developer/local%20host%20app"),
            "local-host-app"
        )
    }

    func testPricingCatalogTokenBoundaryAndGemini4Precedence() {
        // Substring "o3" inside unrelated model names must NOT match OpenAI o3
        for nonO3 in ["gemini-pro3", "studio3", "nano3"] {
            let p = PricingCatalog.pricing(for: nonO3)
            XCTAssertTrue(p.isEstimated, "\(nonO3) must not match exact OpenAI o3 pricing")
        }
        for exactO3 in ["o3", "o3-2025-04-16", "openai/o3"] {
            let p = PricingCatalog.pricing(for: exactO3)
            XCTAssertFalse(p.isEstimated, "\(exactO3) should match exact OpenAI o3")
            XCTAssertEqual(p.inputPerMillion, 2.0, accuracy: 0.0001)
            XCTAssertEqual(p.outputPerMillion, 8.0, accuracy: 0.0001)
        }

        // gemini-4-flash-lite must hit Gemini 4 preview (estimated) before generic flash-lite (exact)
        let g4FlashLite = PricingCatalog.pricing(for: "gemini-4-flash-lite")
        XCTAssertTrue(g4FlashLite.isEstimated)
        XCTAssertEqual(g4FlashLite.inputPerMillion, 0.50, accuracy: 0.0001)

        let g25FlashLite = PricingCatalog.pricing(for: "gemini-2.5-flash-lite")
        XCTAssertFalse(g25FlashLite.isEstimated)
        XCTAssertEqual(g25FlashLite.inputPerMillion, 0.10, accuracy: 0.0001)
    }

    func testProtobufWireMalformedFuzzAndNestedTagIsolation() {
        // Malformed wire payloads must never crash or OOM
        let malformedSamples: [Data] = [
            Data(),
            Data([0x08, 0x80, 0x80]), // truncated varint
            Data([0x08, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02]), // 10-byte overflow varint
            Data([0x08, 0x81, 0x81, 0x81, 0x81, 0x81, 0x81, 0x81, 0x81, 0x81, 0x81]), // >64-bit varint
            Data([0x12, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]), // UInt64.max length-delimited
            Data([0x0B, 0x01, 0x02]), // wire type 3
            Data([0x0C, 0x01, 0x02]), // wire type 4
            Data([0x0E, 0x01, 0x02]), // wire type 6
            Data([0x0F, 0x01, 0x02]), // wire type 7
            Data([0x09, 0x01, 0x02]), // truncated 64-bit
            Data([0x0D, 0x01, 0x02]), // truncated 32-bit
            Data([0x00, 0x01])        // field number 0
        ]
        for sample in malformedSamples {
            let fields = ProtobufWire.scan(sample)
            XCTAssertTrue(fields.isEmpty, "Malformed payload should safely return empty fields")
            _ = AntigravityBlobDecoder.decodeTrajectoryMetadata(sample)
            _ = AntigravityBlobDecoder.decodeGenMetadata(sample)
            _ = AntigravityBlobDecoder.decodeStepMetadata(sample)
        }

        // Nested wireType-2 workspace URI adjacent to printable ASCII field tag 0x42 ('B') + 0x24 ('$')
        let uri = "file:///Users/alice/Developer/milkit"
        let siblingUUID = "00000000-0000-4000-8000-000000000001" // length 36 == 0x24 == '$'
        // Wrap under field 4 (not top-level 1 or 7) so nested recursive walk extracts cleanly without tag bleed
        let inner = Self.pbStringField(3, uri) + Self.pbStringField(8, siblingUUID) // field 8 wireType 2 -> 0x42 ('B')
        let blob = Data(Self.pbBytesField(4, inner))

        let decoded = AntigravityBlobDecoder.decodeTrajectoryMetadata(blob)
        XCTAssertEqual(decoded.workspaceURIs, [uri], "Adjacent printable protobuf tags must not bleed into URI")
    }

    func testQuotaItemReadyStateAndQuotaReaderNullUtilizationAndResumedCodex() throws {
        let now = Self.fixedNow

        // 1. Antigravity 100%-remaining (resetsAt == nil) aged 2h -> .ready, NOT stale, respects >7d inactivity
        let agyReady = QuotaItem(
            id: "agy-ready",
            label: "Antigravity",
            sublabel: "Ultra",
            provider: .antigravity,
            usedFraction: 0.0,
            resetsAt: nil,
            fetchedAt: now.addingTimeInterval(-7_200),
            isAvailable: true
        )
        XCTAssertEqual(agyReady.health(at: now), .ready)
        XCTAssertFalse(agyReady.isStale(at: now))
        XCTAssertNil(agyReady.staleLabel(at: now))
        let recentDay = LocalDateFormatting.dayAndHour(from: now.addingTimeInterval(-2 * 86_400)).day
        let staleDay = LocalDateFormatting.dayAndHour(from: now.addingTimeInterval(-10 * 86_400)).day
        XCTAssertTrue(agyReady.isRelevantForWidget(at: now, providerLastActiveDay: recentDay))
        XCTAssertFalse(agyReady.isRelevantForWidget(at: now, providerLastActiveDay: staleDay))

        try withClearedQuotaEnv {
            let tmpHome = FileManager.default.temporaryDirectory
                .appendingPathComponent("milkit-quota-edge-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tmpHome, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpHome) }

            // 2. Claude null / boolean utilization must NOT fabricate 0%
            let claudeNullJSON = """
            {"cachedUsageUtilization":{"fetchedAtMs":\(Int64(now.timeIntervalSince1970 * 1000)),"utilization":{"five_hour":{"utilization":null,"resets_at":null},"seven_day":{"utilization":true,"resets_at":null}}}}
            """
            try claudeNullJSON.write(to: tmpHome.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
            XCTAssertTrue(QuotaReader.readClaudeQuotas(home: tmpHome).isEmpty)

            // 3. Antigravity quota under .gemini/antigravity-ide is discovered
            let ideDir = tmpHome.appendingPathComponent(".gemini/antigravity-ide", isDirectory: true)
            try FileManager.default.createDirectory(at: ideDir, withIntermediateDirectories: true)
            let ideCache: [String: Any] = [
                "tier": "Pro",
                "updated": now.timeIntervalSince1970,
                "g5_pct": 60.0,
                "g5_reset": now.addingTimeInterval(3600).timeIntervalSince1970
            ]
            try JSONSerialization.data(withJSONObject: ideCache)
                .write(to: ideDir.appendingPathComponent(".quota_cache.json"))
            let agyItems = QuotaReader.readAntigravityQuotas(home: tmpHome, now: now)
            XCTAssertEqual(agyItems.count, 1)
            XCTAssertEqual(agyItems.first?.effectiveUsedPercent(at: now), 40)

            // 4. Codex resumed session in >2-day-old folder with >128 KB trailing output after rate_limits
            let sessionsRoot = tmpHome.appendingPathComponent(".codex/sessions", isDirectory: true)
            let oldFolder = sessionsRoot.appendingPathComponent("2026/11/01", isDirectory: true)
            for day in ["01", "02", "03", "04"] {
                let d = sessionsRoot.appendingPathComponent("2026/11/\(day)", isDirectory: true)
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
                let f = d.appendingPathComponent("rollout-\(day).jsonl")
                let olderLine = #"{"timestamp":"2026-11-\#(day)T10:00:00Z","type":"event_msg","payload":{"rate_limits":{"primary":{"used_percent":12,"resets_at":1795700000}}}}"# + "\n"
                try olderLine.write(to: f, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: f.path)
            }
            let resumedFile = oldFolder.appendingPathComponent("rollout-resumed.jsonl")
            let rateLimitLine = #"{"timestamp":"2026-11-26T11:55:00Z","type":"event_msg","payload":{"rate_limits":{"primary":{"used_percent":67,"resets_at":1795712400}}}}"# + "\n"
            let fillerLine = #"{"timestamp":"2026-11-26T11:56:00Z","type":"event_msg","payload":{"note":""# + String(repeating: "x", count: 1_000) + #""}}"# + "\n"
            var blob = rateLimitLine
            for _ in 0..<200 { blob += fillerLine } // ~210 KB tail (> 128 KB first window)
            try blob.write(to: resumedFile, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: resumedFile.path)

            let codexQuotas = QuotaReader.readCodexQuotas(home: tmpHome)
            let primary = try XCTUnwrap(codexQuotas.first(where: { $0.id == "codex-5h" }))
            XCTAssertEqual(primary.usedFraction, 0.67, accuracy: 0.001)
        }
    }

    func testNumberFormattingBoundariesAndProjectStatZeroCost() {
        XCTAssertEqual(NumberFormatting.splitUSD(123.4599).major, "$123.46")
        XCTAssertEqual(NumberFormatting.splitUSD(123.4599).subCents, "")

        let expected1000 = "$\(1000.formatted(.number)).00"
        XCTAssertEqual(NumberFormatting.splitUSD(999.99999).major, expected1000)
        XCTAssertEqual(NumberFormatting.splitUSD(999.99999).subCents, "")

        for nonFinite in [Double.nan, .infinity, -.infinity] {
            let s = NumberFormatting.splitUSD(nonFinite)
            XCTAssertEqual(s.major, "$0.00")
            XCTAssertEqual(s.subCents, "")
            XCTAssertEqual(NumberFormatting.compactUSD(nonFinite), "$0.00")
        }

        XCTAssertEqual(NumberFormatting.compactTokens(999_999), "1.0M")
        XCTAssertEqual(NumberFormatting.compactTokens(999_950_000), "1.00B")

        let zeroProj = ProjectStat(
            project: "zero-cost",
            totalTokens: 1_000,
            costUSD: 0.0,
            cacheSavedUSD: 0.0,
            claudeCostUSD: 0.0,
            codexCostUSD: 0.0,
            agyCostUSD: 0.0,
            sessions: 1
        )
        XCTAssertEqual(zeroProj.claudeShare, 0.0, accuracy: 0.0001)
        XCTAssertEqual(zeroProj.codexShare, 0.0, accuracy: 0.0001)
        XCTAssertEqual(zeroProj.agyShare, 0.0, accuracy: 0.0001)
    }

    func testLocalDateFormattingValidationAnd4DigitYear() throws {
        let invalid = [
            "2026-99-99T99:99:99Z",
            "2026-02-29T12:00:00Z", // non-leap year
            "2026-11-26T15:45:00Zfoo",
            "2026-11-26T15:45:00.000",
            "2026-11-26T15:45:00.",
            "2026-11-26T15:45:00+25:00",
            "2026-11-26T15:45:00+01:99"
        ]
        for s in invalid {
            XCTAssertNil(LocalDateFormatting.parseISO8601(s), "Expected nil for invalid ISO-8601: \(s)")
        }
        XCTAssertNotNil(LocalDateFormatting.parseISO8601("2024-02-29T12:00:00Z"))

        // 4-digit zero-padded year sorts lexicographically before modern years
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let year999 = try XCTUnwrap(utcCal.date(from: DateComponents(year: 999, month: 6, day: 15, hour: 12)))
        let formatted = LocalDateFormatting.dayAndHour(from: year999)
        XCTAssertEqual(formatted.day.count, 10)
        XCTAssertTrue(formatted.day.hasPrefix("0999-"), "Expected 4-digit zero-padded year, got \(formatted.day)")
        XCTAssertLessThan(formatted.day, "2026-01-01")
    }

    func testPureViewAnalyticsFormatHelpersHeadlessly() {
        // deltaBadgeText clamping & non-finite safety
        XCTAssertNil(AnalyticsFormat.deltaBadgeText(nil, rangeLabel: "30D"))
        XCTAssertNil(AnalyticsFormat.deltaBadgeText(.nan, rangeLabel: "30D"))
        XCTAssertNil(AnalyticsFormat.deltaBadgeText(.infinity, rangeLabel: "30D"))
        XCTAssertEqual(AnalyticsFormat.deltaBadgeText(12.5, rangeLabel: "30D"), ">+999% vs prev 30D")
        XCTAssertEqual(AnalyticsFormat.deltaBadgeText(1e20, rangeLabel: "30D"), ">+999% vs prev 30D")
        XCTAssertEqual(AnalyticsFormat.deltaBadgeText(-2.5, rangeLabel: "30D"), "<-100% vs prev 30D")
        XCTAssertEqual(AnalyticsFormat.deltaBadgeText(0.25, rangeLabel: "7D"), "+25% vs prev 7D")
        XCTAssertEqual(AnalyticsFormat.deltaBadgeText(-0.10, rangeLabel: "7D"), "-10% vs prev 7D")
        XCTAssertEqual(AnalyticsFormat.deltaBadgeText(0.0, rangeLabel: "7D"), "0% vs prev 7D")

        // percentInt NaN & clamping
        XCTAssertEqual(AnalyticsFormat.percentInt(.nan), 0)
        XCTAssertEqual(AnalyticsFormat.percentInt(.infinity), 0)
        XCTAssertEqual(AnalyticsFormat.percentInt(-0.2), 0)
        XCTAssertEqual(AnalyticsFormat.percentInt(0.666), 67)
        XCTAssertEqual(AnalyticsFormat.percentInt(1.5), 100)

        // relativeDayLabel Gregorian consistency with injected now
        let now = Self.fixedNow
        let cal = Self.localGregorianCalendar
        let todayStart = cal.startOfDay(for: now)
        let todayKey = LocalDateFormatting.dayAndHour(from: todayStart).day
        let yestKey = LocalDateFormatting.dayAndHour(from: cal.date(byAdding: .day, value: -1, to: todayStart)!).day
        let fiveDaysKey = LocalDateFormatting.dayAndHour(from: cal.date(byAdding: .day, value: -5, to: todayStart)!).day
        XCTAssertEqual(AnalyticsFormat.relativeDayLabel(todayKey, now: now), "Today")
        XCTAssertEqual(AnalyticsFormat.relativeDayLabel(yestKey, now: now), "Yesterday")
        XCTAssertEqual(AnalyticsFormat.relativeDayLabel(fiveDaysKey, now: now), "5d ago")
        XCTAssertEqual(AnalyticsFormat.relativeDayLabel(nil, now: now), "No activity")
        XCTAssertEqual(AnalyticsFormat.hourLabel(5), "05:00")
        XCTAssertEqual(AnalyticsFormat.shortDayKey("2026-11-26"), "Nov 26")
    }

    // MARK: - Launch at Login, Menu-Bar-Only Mode, Live Menu Bar Readouts & Configurable Global HotKey

    @MainActor
    private final class MockLaunchAtLoginController: LaunchAtLoginControlling {
        var state: LaunchAtLoginState = .notRegistered
        var nextError: Error?
        var registerCalls = 0
        var unregisterCalls = 0
        var openedSettingsCalls = 0

        var currentState: LaunchAtLoginState { state }

        func register() throws {
            registerCalls += 1
            if let err = nextError {
                nextError = nil
                throw err
            }
            if state == .enabled || state == .requiresApproval {
                throw NSError(domain: "SMAppServiceErrorDomain", code: 1, userInfo: [NSLocalizedDescriptionKey: "kSMErrorAlreadyRegistered"])
            }
            state = .enabled
        }

        func unregister() throws {
            unregisterCalls += 1
            if let err = nextError {
                nextError = nil
                throw err
            }
            if state == .notRegistered {
                throw NSError(domain: "SMAppServiceErrorDomain", code: 2, userInfo: [NSLocalizedDescriptionKey: "kSMErrorJobNotFound"])
            }
            state = .notRegistered
        }

        func openSystemSettingsLoginItems() {
            openedSettingsCalls += 1
        }
    }

    @MainActor
    func testLaunchAtLoginStateMachineAndErrorHandling() {
        let suiteName = "io.github.stankela16.milkit.tests.login.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }

        let mock = MockLaunchAtLoginController()
        let state = AppState(userDefaults: ud, launchAtLoginController: mock)
        XCTAssertFalse(state.launchAtLoginEnabled)
        XCTAssertFalse(state.launchAtLoginRequiresApproval)
        XCTAssertNil(state.launchAtLoginError)

        // 1. Enable cleanly (and redundant setLaunchAtLogin(true) must NOT re-call register() or throw kSMErrorAlreadyRegistered)
        state.setLaunchAtLogin(true)
        XCTAssertEqual(mock.registerCalls, 1)
        XCTAssertTrue(state.launchAtLoginEnabled)
        XCTAssertNil(state.launchAtLoginError)
        state.setLaunchAtLogin(true)
        XCTAssertEqual(mock.registerCalls, 1)
        XCTAssertNil(state.launchAtLoginError)

        // 2. External approval-required transition: setLaunchAtLogin(true) surfaces approval prompt without calling register(),
        //    and toggleLaunchAtLogin() from .requiresApproval unregisters cleanly back to .notRegistered!
        mock.state = .requiresApproval
        state.refreshLaunchAtLoginStatus()
        state.setLaunchAtLogin(true)
        XCTAssertEqual(mock.registerCalls, 1)
        XCTAssertFalse(state.launchAtLoginEnabled)
        XCTAssertTrue(state.launchAtLoginRequiresApproval)
        XCTAssertNotNil(state.launchAtLoginError)

        state.openLoginItemsSystemSettings()
        XCTAssertEqual(mock.openedSettingsCalls, 1)

        // 3. Toggle / disable from .requiresApproval cleanly unregisters and clears error (and redundant false is idempotent)
        state.toggleLaunchAtLogin()
        XCTAssertEqual(mock.unregisterCalls, 1)
        XCTAssertFalse(state.launchAtLoginEnabled)
        XCTAssertFalse(state.launchAtLoginRequiresApproval)
        XCTAssertNil(state.launchAtLoginError)
        state.setLaunchAtLogin(false)
        XCTAssertEqual(mock.unregisterCalls, 1)

        // 4. Registration failure reverts state and surfaces error
        mock.nextError = NSError(domain: "SMAppServiceErrorDomain", code: 1, userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"])
        state.setLaunchAtLogin(true)
        XCTAssertFalse(state.launchAtLoginEnabled)
        XCTAssertEqual(state.launchAtLoginError, "Operation not permitted")
    }

    @MainActor
    func testDesktopWidgetVisibilityMenuBarReadoutsAndQuotaWakeSchedule() {
        let suiteName = "io.github.stankela16.milkit.tests.menubar.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }

        let mock = MockLaunchAtLoginController()
        let state = AppState(userDefaults: ud, launchAtLoginController: mock)
        XCTAssertTrue(state.showDesktopWidget)
        XCTAssertEqual(state.menuBarReadoutMode, .iconOnly)

        var visibilityEvents: [Bool] = []
        var menuBarUpdateCount = 0
        state.onShowDesktopWidgetChanged = { visibilityEvents.append($0) }
        state.onMenuBarStateChanged = { menuBarUpdateCount += 1 }

        state.showDesktopWidget = false
        XCTAssertEqual(visibilityEvents, [false])

        let now = Self.fixedNow
        let todayKey = LocalDateFormatting.dayAndHour(from: now).day
        let todayAct = DayActivity(
            day: todayKey,
            date: now,
            inputTokens: 500_000,
            outputTokens: 100_000,
            cacheReadTokens: 200_000,
            cacheCreateTokens: 0,
            costUSD: 14.25,
            cacheSavedUSD: 2.50,
            claudeCostUSD: 14.25,
            codexCostUSD: 0,
            agyCostUSD: 0,
            sessions: 3,
            topProject: "milkit",
            isEstimated: false
        )
        let resetDate = now.addingTimeInterval(1_800)
        let quota = QuotaItem(
            id: "cc-5h",
            label: "Claude 5h",
            sublabel: "Max",
            provider: .claude,
            usedFraction: 0.64,
            resetsAt: resetDate,
            fetchedAt: now.addingTimeInterval(-120),
            isAvailable: true
        )
        state.widgetSnapshot = UsageSnapshot(
            generatedAt: now,
            dailySeries: [todayAct],
            today: todayAct,
            currentStreakDays: 5,
            longestStreakDays: 10,
            projects: [],
            models: [],
            quotas: [quota],
            ingestion: .idle,
            analytics: .empty
        )

        XCTAssertEqual(state.menuBarStatusTitle(at: now), "")
        XCTAssertNil(state.nextMenuBarQuotaWakeDate(after: now))

        state.menuBarReadoutMode = .todayUSD
        XCTAssertEqual(menuBarUpdateCount, 1)
        XCTAssertEqual(state.menuBarStatusTitle(at: now), "$14.2")
        XCTAssertNil(state.nextMenuBarQuotaWakeDate(after: now))

        state.menuBarReadoutMode = .topQuota
        XCTAssertEqual(state.menuBarStatusTitle(at: now), "64%")
        let wake = state.nextMenuBarQuotaWakeDate(after: now)
        XCTAssertNotNil(wake)
        XCTAssertEqual(wake!.timeIntervalSince(resetDate), 1.0, accuracy: 0.01)
        // After quota reset window expires, menu bar readout drops to 0%
        XCTAssertEqual(state.menuBarStatusTitle(at: resetDate.addingTimeInterval(2)), "0%")

        state.menuBarReadoutMode = .burnAndQuota
        XCTAssertEqual(state.menuBarStatusTitle(at: now), "$14.2 · 64%")
        XCTAssertTrue(state.menuBarTooltip(at: now).contains("Claude 5h: 64%"))

        // Empty quotas fallback cleanly without ugly separators in burnAndQuota
        state.widgetSnapshot = UsageSnapshot(
            generatedAt: now,
            dailySeries: [todayAct],
            today: todayAct,
            currentStreakDays: 5,
            longestStreakDays: 10,
            projects: [],
            models: [],
            quotas: [],
            ingestion: .idle,
            analytics: .empty
        )
        XCTAssertEqual(state.menuBarStatusTitle(at: now), "$14.2")
        state.menuBarReadoutMode = .topQuota
        XCTAssertEqual(state.menuBarStatusTitle(at: now), "—")

        // Verify persistence across AppState reload
        let reloaded = AppState(userDefaults: ud, launchAtLoginController: mock)
        XCTAssertFalse(reloaded.showDesktopWidget)
        XCTAssertEqual(reloaded.menuBarReadoutMode, .topQuota)
    }

    @MainActor
    func testGlobalHotKeyValidationAndPersistence() {
        let def = GlobalHotKeyConfig.defaultConfig
        XCTAssertTrue(def.isValid)
        XCTAssertEqual(def.displayString, "⌃⌥T")
        XCTAssertEqual(def.menuKeyEquivalent, "t")

        // Reject bare keys, Shift-only keys, unknown keycodes, and reserved single-Command shortcuts
        XCTAssertFalse(GlobalHotKeyConfig(keyCode: UInt32(kVK_ANSI_T), carbonModifiers: 0).isValid)
        XCTAssertFalse(GlobalHotKeyConfig(keyCode: UInt32(kVK_ANSI_T), carbonModifiers: UInt32(shiftKey)).isValid)
        XCTAssertFalse(GlobalHotKeyConfig(keyCode: 999, carbonModifiers: UInt32(controlKey | optionKey)).isValid)
        XCTAssertFalse(GlobalHotKeyConfig(keyCode: UInt32(kVK_ANSI_Q), carbonModifiers: UInt32(cmdKey)).isValid)
        XCTAssertFalse(GlobalHotKeyConfig(keyCode: UInt32(kVK_ANSI_W), carbonModifiers: UInt32(cmdKey)).isValid)
        XCTAssertFalse(GlobalHotKeyConfig(keyCode: UInt32(kVK_ANSI_Comma), carbonModifiers: UInt32(cmdKey)).isValid)
        XCTAssertFalse(GlobalHotKeyConfig(keyCode: UInt32(kVK_ANSI_R), carbonModifiers: UInt32(cmdKey)).isValid)
        XCTAssertFalse(GlobalHotKeyConfig(keyCode: UInt32(kVK_ANSI_1), carbonModifiers: UInt32(cmdKey)).isValid)

        // Accept valid multi-modifier and function/space shortcuts
        let custom = GlobalHotKeyConfig(
            keyCode: UInt32(kVK_ANSI_K),
            carbonModifiers: UInt32(controlKey | optionKey | cmdKey)
        )
        XCTAssertTrue(custom.isValid)
        XCTAssertEqual(custom.displayString, "⌃⌥⌘K")
        XCTAssertEqual(custom.menuKeyEquivalent, "k")

        let fKey = GlobalHotKeyConfig(keyCode: UInt32(kVK_F5), carbonModifiers: UInt32(controlKey))
        XCTAssertTrue(fKey.isValid)
        XCTAssertEqual(fKey.displayString, "⌃F5")
        XCTAssertNil(fKey.menuKeyEquivalent)

        let suiteName = "io.github.stankela16.milkit.tests.hotkey.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }

        let state = AppState(userDefaults: ud, launchAtLoginController: MockLaunchAtLoginController())
        var hotKeyCallbacks = 0
        state.onGlobalHotKeyChanged = { hotKeyCallbacks += 1 }

        state.globalHotKeyConfig = custom
        XCTAssertEqual(state.globalHotKeyConfig, custom)
        XCTAssertEqual(hotKeyCallbacks, 1)

        // Assigning an invalid bare key must revert to previous valid config without firing callback
        state.globalHotKeyConfig = GlobalHotKeyConfig(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: 0)
        XCTAssertEqual(state.globalHotKeyConfig, custom)
        XCTAssertEqual(hotKeyCallbacks, 1)

        state.globalHotKeyEnabled = false
        XCTAssertEqual(hotKeyCallbacks, 2)

        let reloaded = AppState(userDefaults: ud, launchAtLoginController: MockLaunchAtLoginController())
        XCTAssertFalse(reloaded.globalHotKeyEnabled)
        XCTAssertEqual(reloaded.globalHotKeyConfig, custom)
    }

    // MARK: - Subscription ROI ("Milking Multiplier") & Headless PNG Card Export

    @MainActor
    func testSubscriptionROIMultiplierProrationFilterIsolationAndPrivacySafeExport() throws {
        let now = Self.fixedNow
        let cal = Self.localGregorianCalendar
        let todayStart = cal.startOfDay(for: now)

        var series: [DayActivity] = []
        for offset in 0..<30 {
            let d = cal.date(byAdding: .day, value: -(29 - offset), to: todayStart)!
            let key = LocalDateFormatting.dayAndHour(from: d).day
            // Last 30 days: Claude = $20/day ($600 total), Codex = $5/day ($150 total), Antigravity = $10/day ($300 total)
            series.append(DayActivity(
                day: key,
                date: d,
                inputTokens: 1_000_000,
                outputTokens: 200_000,
                cacheReadTokens: 3_000_000,
                cacheCreateTokens: 100_000,
                costUSD: 35.0,
                cacheSavedUSD: 12.0,
                claudeCostUSD: 20.0,
                codexCostUSD: 5.0,
                agyCostUSD: 10.0,
                sessions: 4,
                topProject: "secret-private-client-repo",
                isEstimated: false
            ))
        }
        let snapshot = UsageSnapshot(
            generatedAt: now,
            dailySeries: series,
            today: series.last!,
            currentStreakDays: 14,
            longestStreakDays: 30,
            projects: [
                ProjectStat(
                    project: "secret-private-client-repo",
                    totalTokens: 129_000_000,
                    costUSD: 1_050.0,
                    cacheSavedUSD: 360.0,
                    claudeCostUSD: 600.0,
                    codexCostUSD: 150.0,
                    agyCostUSD: 300.0,
                    sessions: 40
                )
            ],
            models: [],
            quotas: [],
            ingestion: .idle,
            analytics: .empty
        )

        // 1. Unconfigured ($0/mo) -> nil multiplier
        let zeroROI = SubscriptionROISummary.compute(
            snapshot: snapshot,
            rangeDays: 30,
            providerFilter: .all,
            plans: SubscriptionPlanCosts()
        )
        XCTAssertFalse(zeroROI.hasConfiguredPlan)
        XCTAssertNil(zeroROI.roiMultiplier)

        // 2. Sanitization of NaN / negative / extreme inputs
        let sanitizedPlans = SubscriptionPlanCosts(
            claudeMonthlyUSD: .nan,
            codexMonthlyUSD: -42.0,
            antigravityMonthlyUSD: 999_999.0
        )
        XCTAssertEqual(sanitizedPlans.claudeMonthlyUSD, 0)
        XCTAssertEqual(sanitizedPlans.codexMonthlyUSD, 0)
        XCTAssertEqual(sanitizedPlans.antigravityMonthlyUSD, SubscriptionPlanCosts.maxMonthlyUSD)

        // 3. Mixed configured & unconfigured plans (Claude $20/mo, Codex $0/mo unconfigured, Antigravity $100/mo)
        //    Subscribed API value = $600 + $300 = $900 on $120/mo -> 7.5x (Codex's $150 MUST NOT inflate numerator!)
        let plans = SubscriptionPlanCosts(claudeMonthlyUSD: 20.0, codexMonthlyUSD: 0.0, antigravityMonthlyUSD: 100.0)
        let roi30 = SubscriptionROISummary.compute(
            snapshot: snapshot,
            rangeDays: 30,
            providerFilter: .all,
            plans: plans
        )
        XCTAssertTrue(roi30.hasConfiguredPlan)
        XCTAssertEqual(roi30.configuredMonthlyUSD, 120.0, accuracy: 0.001)
        XCTAssertEqual(roi30.periodSubscriptionUSD, 120.0, accuracy: 0.001)
        XCTAssertEqual(roi30.subscribedAPIEquivalentUSD, 900.0, accuracy: 0.001)
        XCTAssertEqual(roi30.unconfiguredAPIEquivalentUSD, 150.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(roi30.roiMultiplier), 7.5, accuracy: 0.001)
        XCTAssertEqual(roi30.netValueExtractedUSD, 780.0, accuracy: 0.001)
        XCTAssertEqual(roi30.breakEvenProgress, 1.0, accuracy: 0.001)

        // 4. 7D proration: periodSubscriptionUSD = 120 * (7 / 30) = $28.00; subscribed API = 7 * ($20 + $10) = $210 -> 7.5x
        let roi7 = SubscriptionROISummary.compute(
            snapshot: snapshot,
            rangeDays: 7,
            providerFilter: .all,
            plans: plans
        )
        XCTAssertEqual(roi7.periodSubscriptionUSD, 28.0, accuracy: 0.001)
        XCTAssertEqual(roi7.subscribedAPIEquivalentUSD, 210.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(roi7.roiMultiplier), 7.5, accuracy: 0.001)

        // 5. Single-provider filter (.claude): $600 / $20 = 30.0x
        let claudeOnlyROI = SubscriptionROISummary.compute(
            snapshot: snapshot,
            rangeDays: 30,
            providerFilter: .claude,
            plans: plans
        )
        XCTAssertEqual(claudeOnlyROI.periodSubscriptionUSD, 20.0, accuracy: 0.001)
        XCTAssertEqual(claudeOnlyROI.subscribedAPIEquivalentUSD, 600.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(claudeOnlyROI.roiMultiplier), 30.0, accuracy: 0.001)

        // 6. Sub-break-even negative net value
        let expensivePlans = SubscriptionPlanCosts(claudeMonthlyUSD: 1_000.0, codexMonthlyUSD: 0, antigravityMonthlyUSD: 0)
        let subBreakEven = SubscriptionROISummary.compute(
            snapshot: snapshot,
            rangeDays: 30,
            providerFilter: .claude,
            plans: expensivePlans
        )
        XCTAssertEqual(try XCTUnwrap(subBreakEven.roiMultiplier), 0.6, accuracy: 0.001)
        XCTAssertEqual(subBreakEven.netValueExtractedUSD, -400.0, accuracy: 0.001)
        XCTAssertEqual(subBreakEven.breakEvenProgress, 0.6, accuracy: 0.001)
        XCTAssertEqual(NumberFormatting.signedCompactUSD(-400.0), "-$400")
        XCTAssertEqual(NumberFormatting.formatMultiplier(0.6), "0.6×")

        // 7. Share summary text must NEVER leak private project names
        let summaryText = roi30.shareSummaryText(timeRangeLabel: "30D", currentStreakDays: 14)
        XCTAssertTrue(summaryText.contains("7.5×"))
        XCTAssertFalse(summaryText.contains("secret-private-client-repo"), "Share summary must not leak private project names")

        // 8. Headless 2× Retina PNG Share Card rendering (1200×640 px, valid PNG signature, zero windows spawned)
        let pngData = try XCTUnwrap(
            MilkingROIShareCardRenderer.renderPNGData(
                roi: roi30,
                timeRangeLabel: "30D",
                currentStreakDays: 14,
                dailyCosts: series.map(\.costUSD),
                scale: 2.0
            )
        )
        let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        XCTAssertEqual(Array(pngData.prefix(8)), pngMagic)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: pngData))
        XCTAssertEqual(rep.pixelsWide, 1200)
        XCTAssertEqual(rep.pixelsHigh, 640)
    }

    // MARK: - PricingCatalog Fingerprinting, Offline pricing_overrides.json, Dynamic FSEvents & Cold Compaction

    func testPricingOverridesValidationAndRollupStoreFingerprintAutoReindex() async throws {
        defer { PricingCatalog.resetOverrides() }
        PricingCatalog.resetOverrides()

        let baseFP = PricingCatalog.builtInCatalogFingerprint
        XCTAssertTrue(baseFP.hasPrefix("v1-"))
        XCTAssertEqual(PricingCatalog.currentFingerprint, baseFP)

        try await withClearedQuotaEnvAsync {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("milkit-pricing-fp-\(UUID().uuidString)", isDirectory: true)
            let claudeProjDir = tmpDir
                .appendingPathComponent(".claude/projects/-Users-alice-Developer-milkit", isDirectory: true)
            try FileManager.default.createDirectory(at: claudeProjDir, withIntermediateDirectories: true)
            defer {
                PricingCatalog.resetOverrides()
                try? FileManager.default.removeItem(at: tmpDir)
            }

            let now = Date()
            let isoFormatter = ISO8601DateFormatter()
            let tsStr = isoFormatter.string(from: now)
            let jsonlURL = claudeProjDir.appendingPathComponent("sess-1.jsonl")
            // 1M input tokens on claude-sonnet-4-5 -> built-in $3.00
            let line = """
            {"type":"assistant","requestId":"r1","sessionId":"s1","timestamp":"\(tsStr)","message":{"id":"m1","model":"claude-sonnet-4-5","usage":{"input_tokens":1000000,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}
            """ + "\n"
            try line.write(to: jsonlURL, atomically: true, encoding: .utf8)

            let appSupportDir = tmpDir.appendingPathComponent("AppSupport", isDirectory: true)
            try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
            let dbURL = appSupportDir.appendingPathComponent("usage_rollup.sqlite")
            let overridesURL = appSupportDir.appendingPathComponent("pricing_overrides.json")

            let engine = try UsageEngine(home: tmpDir, dbURL: dbURL, overridesURL: overridesURL)
            await engine.refreshNow()
            let rawSnap1 = await engine.updateQuery(provider: .all, rangeDays: 7, generation: 1)
            let snap1 = try XCTUnwrap(rawSnap1)
            XCTAssertEqual(snap1.snapshot.today.costUSD, 3.00, accuracy: 0.001)

            // Write pricing_overrides.json with valid rule ($9.50/1M for claude-sonnet-4-5) + malformed entries (bool/negative) that must be ignored
            let overridesJSON = """
            {
              "models": {
                "claude-sonnet-4-5": {
                  "inputPerMillion": 9.5,
                  "outputPerMillion": 30.0,
                  "cacheReadPerMillion": 0.95,
                  "cacheCreatePerMillion": 11.0,
                  "isEstimated": false
                },
                "bad-bool-model": {
                  "inputPerMillion": true,
                  "outputPerMillion": 10.0
                },
                "bad-neg-model": {
                  "inputPerMillion": -5.0,
                  "outputPerMillion": 10.0
                }
              }
            }
            """
            try overridesJSON.write(to: overridesURL, atomically: true, encoding: .utf8)

            // Refresh must detect changed PricingCatalog fingerprint, wipe stale $3.00 rollup, and re-index to $9.50!
            await engine.refreshNow()
            XCTAssertEqual(PricingCatalog.activeOverrideCount, 1)
            XCTAssertNotEqual(PricingCatalog.currentFingerprint, baseFP)
            let rawSnap2 = await engine.updateQuery(provider: .all, rangeDays: 7, generation: 2)
            let snap2 = try XCTUnwrap(rawSnap2)
            XCTAssertEqual(snap2.snapshot.today.costUSD, 9.50, accuracy: 0.001)

            // Removing pricing_overrides.json must revert fingerprint to built-in and re-index back to $3.00!
            try FileManager.default.removeItem(at: overridesURL)
            await engine.refreshNow()
            XCTAssertEqual(PricingCatalog.activeOverrideCount, 0)
            XCTAssertEqual(PricingCatalog.currentFingerprint, baseFP)
            let rawSnap3 = await engine.updateQuery(provider: .all, rangeDays: 7, generation: 3)
            let snap3 = try XCTUnwrap(rawSnap3)
            XCTAssertEqual(snap3.snapshot.today.costUSD, 3.00, accuracy: 0.001)
        }
    }

    func testDynamicFSEventsWatchPathRearmAndCustomDataDirectories() async throws {
        defer { PricingCatalog.resetOverrides() }
        try await withClearedQuotaEnvAsync {
            let tmpRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("milkit-dynwatch-\(UUID().uuidString)", isDirectory: true)
            let homeDir = tmpRoot.appendingPathComponent("home", isDirectory: true)
            let extraDir = tmpRoot.appendingPathComponent("external-archive", isDirectory: true)
            let dbDir = tmpRoot.appendingPathComponent("db", isDirectory: true)
            try FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: extraDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpRoot) }

            // Safety validation: reject /, /Users, /System, /tmp, and home root itself; accept valid subfolder
            XCTAssertNil(UsageEngine.validateCustomDataDirectory(URL(fileURLWithPath: "/"), home: homeDir))
            XCTAssertNil(UsageEngine.validateCustomDataDirectory(URL(fileURLWithPath: "/Users"), home: homeDir))
            XCTAssertNil(UsageEngine.validateCustomDataDirectory(URL(fileURLWithPath: "/System"), home: homeDir))
            XCTAssertNil(UsageEngine.validateCustomDataDirectory(homeDir, home: homeDir))
            XCTAssertNotNil(UsageEngine.validateCustomDataDirectory(extraDir, home: homeDir))

            let dbURL = dbDir.appendingPathComponent("usage.sqlite")
            let engine = try UsageEngine(home: homeDir, dbURL: dbURL)
            await engine.start { _, _, _, _, _ in }

            // Initially no provider folders exist inside homeDir
            let initialWatched = await engine.watchedPathsForTesting()
            XCTAssertTrue(initialWatched.isEmpty)

            // Create provider & profile directories AFTER launch
            let claudeProjects = homeDir.appendingPathComponent(".claude/projects", isDirectory: true)
            let codexSessions = homeDir.appendingPathComponent(".codex/sessions", isDirectory: true)
            let agyProfile = homeDir.appendingPathComponent("AntigravityProfiles/Profile2/home/.gemini/antigravity/conversations", isDirectory: true)
            try FileManager.default.createDirectory(at: claudeProjects, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: codexSessions, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: agyProfile, withIntermediateDirectories: true)

            await engine.refreshNow()
            let rearmedWatched = await engine.watchedPathsForTesting()
            let canonicalHome = homeDir.resolvingSymlinksInPath().standardizedFileURL.path
            XCTAssertTrue(rearmedWatched.contains(where: { $0.hasPrefix(canonicalHome + "/.claude") }))
            XCTAssertTrue(rearmedWatched.contains(where: { $0.hasPrefix(canonicalHome + "/.codex") }))
            XCTAssertTrue(rearmedWatched.contains(where: { $0.hasPrefix(canonicalHome + "/AntigravityProfiles") }))

            // Populate flat custom archive folder with both a Claude log and a Codex log
            let iso = ISO8601DateFormatter().string(from: Date())
            let customClaude = extraDir.appendingPathComponent("archived-claude.jsonl")
            try """
            {"type":"assistant","requestId":"ext-r1","sessionId":"ext-s1","cwd":"/Users/alice/Developer/archive-app","timestamp":"\(iso)","message":{"id":"ext-m1","model":"claude-sonnet-4-5","usage":{"input_tokens":1000000,"output_tokens":0}}}
            """.appending("\n").write(to: customClaude, atomically: true, encoding: .utf8)

            let customCodex = extraDir.appendingPathComponent("archived-codex.jsonl")
            try """
            {"timestamp":"\(iso)","type":"session_meta","payload":{"id":"ext-cx-1","cwd":"/Users/alice/Developer/archive-app"}}
            {"timestamp":"\(iso)","type":"turn_context","payload":{"model":"gpt-5.3-codex"}}
            {"timestamp":"\(iso)","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":0},"total_token_usage":{"total_tokens":1000000}}}}
            """.appending("\n").write(to: customCodex, atomically: true, encoding: .utf8)

            await engine.setCustomDataDirectories([extraDir])
            let withExtraWatched = await engine.watchedPathsForTesting()
            let canonicalExtra = extraDir.resolvingSymlinksInPath().standardizedFileURL.path
            XCTAssertTrue(withExtraWatched.contains(canonicalExtra))

            let rawSnapWithExtra = await engine.updateQuery(provider: .all, rangeDays: 7, generation: 10)
            let snapWithExtra = try XCTUnwrap(rawSnapWithExtra)
            // $3.00 (claude-sonnet-4-5 1M in) + $1.25 (gpt-5.3-codex 1M in) = $4.25
            XCTAssertEqual(snapWithExtra.snapshot.today.costUSD, 4.25, accuracy: 0.001)

            // Removing the custom folder rebuilds cleanly without orphaned $4.25
            await engine.setCustomDataDirectories([])
            let rawSnapAfterRemove = await engine.updateQuery(provider: .all, rangeDays: 7, generation: 11)
            let snapAfterRemove = try XCTUnwrap(rawSnapAfterRemove)
            XCTAssertEqual(snapAfterRemove.snapshot.today.costUSD, 0.0, accuracy: 0.001)
        }
    }

    func testColdDedupeStateCompactionPreservesCubeGeneralSessionsAndPreventsInodeResetDoubleCount() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-compact-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(atPath: tmp.path + "-wal")
            try? FileManager.default.removeItem(atPath: tmp.path + "-shm")
        }

        let store = try RollupStore(dbURL: tmp)
        let now = Self.fixedNow
        let cal = Self.localGregorianCalendar
        let todayStart = cal.startOfDay(for: now)
        let coldDate = cal.date(byAdding: .day, value: -75, to: todayStart)!
        let recentDate = cal.date(byAdding: .day, value: -1, to: todayStart)!
        let coldDay = LocalDateFormatting.dayAndHour(from: coldDate).day
        let recentDay = LocalDateFormatting.dayAndHour(from: recentDate).day
        let todayDay = LocalDateFormatting.dayAndHour(from: todayStart).day
        let coldMtimeNs = Int64(coldDate.timeIntervalSince1970) * 1_000_000_000
        let recentMtimeNs = Int64(recentDate.timeIntervalSince1970) * 1_000_000_000

        // 1. Cold untouched JSONL file (2 turns = $10.00) -> MUST be pruned from dedupe_state
        let coldCursor = FileCursor(path: "/tmp/cold.jsonl", inode: 101, byteOffset: 4_096, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: coldMtimeNs)
        let coldRec1 = UsageRecord(
            dedupeKey: "cc:cold:1", day: coldDay, hour: 10,
            provider: "claude", source: "claude-code", model: "claude-opus-4-7",
            project: "milkit", sessionId: "cc:cold-sess",
            inputTokens: 500_000, outputTokens: 100_000, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 5.00, cacheSavedUSD: 0, isEstimated: false
        )
        let coldRec2 = UsageRecord(
            dedupeKey: "cc:cold:2", day: coldDay, hour: 11,
            provider: "claude", source: "claude-code", model: "claude-opus-4-7",
            project: "milkit", sessionId: "cc:cold-sess",
            inputTokens: 500_000, outputTokens: 100_000, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 5.00, cacheSavedUSD: 0, isEstimated: false
        )
        try store.saveBatch(records: [coldRec1, coldRec2], cursor: coldCursor)

        // 2. Cold unattributed 'general' session ($4.00) -> MUST NOT be pruned so reattributeGeneralSessions stays exact
        let genCursor = FileCursor(path: "/tmp/general.db", inode: 102, byteOffset: 0, lastStepIdx: 1, lastGenIdx: 1, mtimeNs: coldMtimeNs)
        let genRec = UsageRecord(
            dedupeKey: "agy:gen:1", day: coldDay, hour: 12,
            provider: "antigravity", source: "agy-default", model: "gemini-3-pro",
            project: "general", sessionId: "agy:unmapped-uuid",
            inputTokens: 400_000, outputTokens: 80_000, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 4.00, cacheSavedUSD: 0, isEstimated: false
        )
        try store.saveBatch(records: [genRec], cursor: genCursor)

        // 3. Cold Antigravity DB with 3 turns ($6.00) -> first 2 pruned, latest watermark row preserved
        let agyCursor = FileCursor(path: "/tmp/cold-agy.db", inode: 103, byteOffset: 0, lastStepIdx: 3, lastGenIdx: 2, mtimeNs: coldMtimeNs)
        let agyTurns = (0..<3).map { idx in
            UsageRecord(
                dedupeKey: "agy:cold:\(idx)", day: coldDay, hour: 14,
                provider: "antigravity", source: "agy-default", model: "gemini-3-pro",
                project: "milkit", sessionId: "agy:cold-conv",
                inputTokens: 200_000, outputTokens: 40_000, cacheReadTokens: 0, cacheCreateTokens: 0,
                costUSD: 2.00, cacheSavedUSD: 0, isEstimated: false
            )
        }
        try store.saveBatch(records: agyTurns, cursor: agyCursor)

        // 4. Cold turn belonging to a session that was resumed yesterday ($3.00 + $2.00) -> MUST NOT be pruned
        let activeCursor = FileCursor(path: "/tmp/resumed.jsonl", inode: 104, byteOffset: 2_048, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: coldMtimeNs)
        let resumedOld = UsageRecord(
            dedupeKey: "cc:resumed:old", day: coldDay, hour: 9,
            provider: "claude", source: "claude-code", model: "claude-sonnet-4-5",
            project: "milkit", sessionId: "cc:long-lived-sess",
            inputTokens: 300_000, outputTokens: 60_000, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 3.00, cacheSavedUSD: 0, isEstimated: false
        )
        try store.saveBatch(records: [resumedOld], cursor: activeCursor)
        let resumedRecentCursor = FileCursor(path: "/tmp/resumed-part2.jsonl", inode: 105, byteOffset: 1_024, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: recentMtimeNs)
        let resumedNew = UsageRecord(
            dedupeKey: "cc:resumed:new", day: recentDay, hour: 16,
            provider: "claude", source: "claude-code", model: "claude-sonnet-4-5",
            project: "milkit", sessionId: "cc:long-lived-sess",
            inputTokens: 200_000, outputTokens: 40_000, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 2.00, cacheSavedUSD: 0, isEstimated: false
        )
        try store.saveBatch(records: [resumedNew], cursor: resumedRecentCursor)

        XCTAssertEqual(store.dedupeRowCount(), 8)
        let preSnap = store.buildSnapshot(providerFilter: .all, rangeDays: 365, quotas: [], ingestion: .idle, now: now)
        let preTotal = preSnap.dailySeries.reduce(0.0) { $0 + $1.costUSD }
        XCTAssertEqual(preTotal, 25.00, accuracy: 0.0001)

        // Execute cold compaction (45-day retention):
        // Pruned: coldRec1, coldRec2 (2) + agyTurns[0], agyTurns[1] (2) = 4 rows deleted; 4 rows retained!
        let deleted = try store.compactColdDedupeState(now: now, retentionDays: 45)
        XCTAssertEqual(deleted, 4)
        XCTAssertEqual(store.dedupeRowCount(), 4)

        // hourly_cube 365d total must remain 100% intact ($25.00)
        let postSnap = store.buildSnapshot(providerFilter: .all, rangeDays: 365, quotas: [], ingestion: .idle, now: now)
        let postTotal = postSnap.dailySeries.reduce(0.0) { $0 + $1.costUSD }
        XCTAssertEqual(postTotal, 25.00, accuracy: 0.0001)

        // Attack 1: Re-saving cold records with identical cursor MUST NOT double-count!
        let deltaSame = try store.saveBatch(records: [coldRec1, coldRec2], cursor: coldCursor)
        XCTAssertTrue(deltaSame.isEmpty)
        let afterSameTotal = store.buildSnapshot(providerFilter: .all, rangeDays: 365, quotas: [], ingestion: .idle, now: now)
            .dailySeries.reduce(0.0) { $0 + $1.costUSD }
        XCTAssertEqual(afterSameTotal, 25.00, accuracy: 0.0001)

        // Re-compact before testing inode replacement
        _ = try store.compactColdDedupeState(now: now, retentionDays: 45)

        // Attack 2: Multi-flush cp -R / rsync restore gives /tmp/cold.jsonl a NEW inode (999) across 2 FSEvents flushes
        // plus a brand-new turn today ($1.50). Neither flush 1 nor flush 2 may double-count old $10.00 -> $26.50 exact!
        let brandNewToday = UsageRecord(
            dedupeKey: "cc:cold:today-new", day: todayDay, hour: 15,
            provider: "claude", source: "claude-code", model: "claude-opus-4-7",
            project: "milkit", sessionId: "cc:cold-sess",
            inputTokens: 150_000, outputTokens: 30_000, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 1.50, cacheSavedUSD: 0, isEstimated: false
        )
        let flush1Cursor = FileCursor(
            path: "/tmp/cold.jsonl",
            inode: 999,
            byteOffset: 2_048,
            lastStepIdx: -1,
            lastGenIdx: -1,
            mtimeNs: Int64(now.timeIntervalSince1970) * 1_000_000_000
        )
        let deltaFlush1 = try store.saveBatch(records: [coldRec1], cursor: flush1Cursor)
        XCTAssertTrue(deltaFlush1.isEmpty)

        let flush2Cursor = FileCursor(
            path: "/tmp/cold.jsonl",
            inode: 999,
            byteOffset: 5_120,
            lastStepIdx: -1,
            lastGenIdx: -1,
            mtimeNs: Int64(now.timeIntervalSince1970) * 1_000_000_000
        )
        let deltaNewInode = try store.saveBatch(records: [coldRec2, brandNewToday], cursor: flush2Cursor)
        XCTAssertEqual(deltaNewInode.costUSD, 1.50, accuracy: 0.0001)
        let afterNewInodeSnap = store.buildSnapshot(providerFilter: .all, rangeDays: 365, quotas: [], ingestion: .idle, now: now)
        let afterNewInodeTotal = afterNewInodeSnap.dailySeries.reduce(0.0) { $0 + $1.costUSD }
        XCTAssertEqual(afterNewInodeTotal, 26.50, accuracy: 0.0001)

        // Attack 3: Late project map resolution for 75-day-old 'general' session still re-attributes cleanly!
        let moved = try store.reattributeGeneralSessions(["unmapped-uuid": "resolved-workspace"])
        XCTAssertEqual(moved, 1)
        let reattrSnap = store.buildSnapshot(providerFilter: .all, rangeDays: 365, quotas: [], ingestion: .idle, now: now)
        XCTAssertNil(reattrSnap.projects.first(where: { $0.project == "general" }))
        let resolvedProj = try XCTUnwrap(reattrSnap.projects.first(where: { $0.project == "resolved-workspace" }))
        XCTAssertEqual(resolvedProj.costUSD, 4.00, accuracy: 0.0001)
    }

    // MARK: - Extracted 3D Isometric Camera Rig, Projection & 360° Hit-Testing Suite

    @MainActor
    func testHeatmapOrbitRigPhysicsBoundsAnchorZoomAndSpringReset() {
        let rig = HeatmapOrbitRig()
        XCTAssertFalse(rig.isOffsetFromRest)
        XCTAssertEqual(rig.zoomPercent, 100)

        // NaN deltas must be ignored safely
        rig.applyDelta(dx: .nan, dy: .infinity)
        XCTAssertEqual(rig.targetYaw, 0.0)
        XCTAssertEqual(rig.targetPitchAdd, 0.0)

        // Extreme orbit deltas clamp to bounds
        rig.applyDelta(dx: 100_000, dy: 100_000)
        XCTAssertEqual(rig.targetYaw, HeatmapOrbitRig.maxYaw, accuracy: 0.0001)
        XCTAssertEqual(rig.targetPitchAdd, HeatmapOrbitRig.maxPitchAdd, accuracy: 0.0001)
        XCTAssertTrue(rig.isOffsetFromRest)

        // Pan is ignored when zoom <= 1.01
        let canvas = CGSize(width: 600, height: 300)
        rig.applyPan(dx: 50, dy: 40, canvasSize: canvas)
        XCTAssertEqual(rig.targetPanX, 0.0)
        XCTAssertEqual(rig.targetPanY, 0.0)

        // Anchor zoom shifts pan toward cursor and clamps zoom within [0.65, 2.60]
        rig.applyZoom(factor: 10.0, anchor: CGPoint(x: 150, y: 80), canvasSize: canvas, continuous: true)
        XCTAssertEqual(rig.targetZoom, HeatmapOrbitRig.maxZoom, accuracy: 0.0001)
        XCTAssertNotEqual(rig.targetPanX, 0.0)
        XCTAssertNotEqual(rig.targetPanY, 0.0)
        rig.finishInteraction()

        // Step exponential follow until parked at target
        var t = Self.fixedNow
        var settled = false
        for _ in 0..<240 {
            t = t.addingTimeInterval(1.0 / 60.0)
            if rig.step(to: t) {
                settled = true
                break
            }
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(rig.yaw, HeatmapOrbitRig.maxYaw, accuracy: 0.001)
        XCTAssertEqual(rig.zoom, HeatmapOrbitRig.maxZoom, accuracy: 0.001)

        // Critically-damped spring reset back to exact rest origin (0, 0, 1.0, 0, 0)
        rig.resetToOrigin()
        var resetSettled = false
        for _ in 0..<360 {
            t = t.addingTimeInterval(1.0 / 60.0)
            if rig.step(to: t) {
                resetSettled = true
                break
            }
        }
        XCTAssertTrue(resetSettled)
        XCTAssertFalse(rig.isOffsetFromRest)
        XCTAssertEqual(rig.yaw, 0.0, accuracy: 0.0001)
        XCTAssertEqual(rig.pitchAdd, 0.0, accuracy: 0.0001)
        XCTAssertEqual(rig.zoom, 1.0, accuracy: 0.0001)
        XCTAssertEqual(rig.panX, 0.0, accuracy: 0.0001)
        XCTAssertEqual(rig.panY, 0.0, accuracy: 0.0001)
    }

    func testHeatmapProjectionCellTiersMicroLabelsPainterDepthAnd360HitTesting() throws {
        let now = Self.fixedNow
        let cal = Self.localGregorianCalendar
        let todayStart = cal.startOfDay(for: now)

        // 1. Micro-label formatting across USD, Tokens, and Sessions
        func sampleDay(cost: Double, tokens: Int64, sessions: Int) -> DayActivity {
            DayActivity(
                day: "2026-11-26", date: todayStart,
                inputTokens: tokens, outputTokens: 0, cacheReadTokens: 0, cacheCreateTokens: 0,
                costUSD: cost, cacheSavedUSD: 0, claudeCostUSD: cost, codexCostUSD: 0, agyCostUSD: 0,
                sessions: sessions, topProject: "milkit", isEstimated: false
            )
        }
        XCTAssertEqual(HeatmapProjection.formatMicroLabel(activity: sampleDay(cost: 0.0, tokens: 0, sessions: 0), metric: .usd), "")
        XCTAssertEqual(HeatmapProjection.formatMicroLabel(activity: sampleDay(cost: 0.42, tokens: 0, sessions: 1), metric: .usd), "<1")
        XCTAssertEqual(HeatmapProjection.formatMicroLabel(activity: sampleDay(cost: 4.2, tokens: 0, sessions: 1), metric: .usd), "4.2")
        XCTAssertEqual(HeatmapProjection.formatMicroLabel(activity: sampleDay(cost: 5.0, tokens: 0, sessions: 1), metric: .usd), "5")
        XCTAssertEqual(HeatmapProjection.formatMicroLabel(activity: sampleDay(cost: 84.6, tokens: 0, sessions: 1), metric: .usd), "85")
        XCTAssertEqual(HeatmapProjection.formatMicroLabel(activity: sampleDay(cost: 1_240, tokens: 0, sessions: 1), metric: .usd), "1.2K")
        XCTAssertEqual(HeatmapProjection.formatMicroLabel(activity: sampleDay(cost: 0, tokens: 42_000, sessions: 1), metric: .tokens), "42K")
        XCTAssertEqual(HeatmapProjection.formatMicroLabel(activity: sampleDay(cost: 0, tokens: 2_400_000, sessions: 1), metric: .tokens), "2.4M")
        XCTAssertEqual(HeatmapProjection.formatMicroLabel(activity: sampleDay(cost: 0, tokens: 0, sessions: 12), metric: .sessions), "12")

        // 2. Build 10-week grid with known high tower on today
        var days: [DayActivity] = []
        for offset in 0..<30 {
            let d = cal.date(byAdding: .day, value: -offset, to: todayStart)!
            let key = LocalDateFormatting.dayAndHour(from: d).day
            let cost = (offset == 0) ? 120.0 : (offset % 3 == 0 ? 15.0 : 0.0)
            days.append(DayActivity(
                day: key, date: d,
                inputTokens: cost > 0 ? 500_000 : 0, outputTokens: 0, cacheReadTokens: 0, cacheCreateTokens: 0,
                costUSD: cost, cacheSavedUSD: 0, claudeCostUSD: cost, codexCostUSD: 0, agyCostUSD: 0,
                sessions: cost > 0 ? 2 : 0, topProject: "milkit", isEstimated: false
            ))
        }
        let cells = HeatmapProjection.buildCells(days: days, weekCount: 10, metric: .usd, now: now, calendar: cal)
        XCTAssertFalse(cells.isEmpty)
        let todayCell = try XCTUnwrap(cells.first(where: { $0.isToday }))
        XCTAssertEqual(todayCell.tier, 4)
        XCTAssertEqual(todayCell.microLabel, "120")

        // 3. Verify Riff 05 resting side-wall shading calibration (~0.78 left face, ~0.60 right face)
        let canvasSize = CGSize(width: 720, height: 300)
        let restGeom = HeatmapLayoutGeometry(
            size: canvasSize,
            weekCount: 10,
            compact: false,
            cells: cells,
            yaw: 0.0,
            pitchAdd: 0.0,
            zoom: 1.0,
            pan: .zero
        )
        let c0 = restGeom.isoCenter(week: todayCell.week, day: todayCell.dayOfWeek)
        let verts = restGeom.diamondVertices(at: c0) // [N(0), E(1), S(2), W(3)]
        // Edge E->S (1->2) is right front wall; Edge S->W (2->3) is left front wall
        let rightShade = HeatmapProjection.sideShadeFactor(edgeDX: verts[2].x - verts[1].x, edgeDY: verts[2].y - verts[1].y)
        let leftShade = HeatmapProjection.sideShadeFactor(edgeDX: verts[3].x - verts[2].x, edgeDY: verts[3].y - verts[2].y)
        XCTAssertEqual(leftShade, 0.78, accuracy: 0.015)
        XCTAssertEqual(rightShade, 0.60, accuracy: 0.015)

        // 4. Exact 2D hit-testing (progress = 0.0)
        let flatPt = restGeom.flatCenter(week: todayCell.week, day: todayCell.dayOfWeek)
        let hit2D = HeatmapProjection.hitTest(
            point: flatPt,
            cells: cells,
            size: canvasSize,
            weekCount: 10,
            compact: false,
            progress: 0.0,
            yaw: 0.0,
            pitchAdd: 0.0,
            zoom: 1.0,
            pan: .zero
        )
        XCTAssertEqual(hit2D?.id, todayCell.id)

        // 5. Exact 3D roof & front-wall hit-testing at rest AND rotated + zoomed (yaw = 2.1, zoom = 1.6)
        let hToday = restGeom.tierHeight(todayCell.tier)
        let roofCenterRest = CGPoint(x: c0.x, y: c0.y - hToday)
        let hit3DRoof = HeatmapProjection.hitTest(
            point: roofCenterRest,
            cells: cells,
            size: canvasSize,
            weekCount: 10,
            compact: false,
            progress: 1.0,
            yaw: 0.0,
            pitchAdd: 0.0,
            zoom: 1.0,
            pan: .zero
        )
        XCTAssertEqual(hit3DRoof?.id, todayCell.id)

        // Midpoint on today's front wall (since today is frontmost corner at yaw=0, nothing occludes it)
        let wallMidPt = CGPoint(x: c0.x, y: c0.y - hToday * 0.5)
        let hit3DWall = HeatmapProjection.hitTest(
            point: wallMidPt,
            cells: cells,
            size: canvasSize,
            weekCount: 10,
            compact: false,
            progress: 1.0,
            yaw: 0.0,
            pitchAdd: 0.0,
            zoom: 1.0,
            pan: .zero
        )
        XCTAssertEqual(hit3DWall?.id, todayCell.id)

        // Rotated 3D camera (yaw = +2.1 rad, pitchAdd = +0.18, zoom = 1.6, pan = (24, -12)): hit frontmost cell's roof
        let yawRot = 2.1
        let pitchRot = 0.18
        let zoomRot: CGFloat = 1.6
        let panRot = CGPoint(x: 24, y: -12)
        let rotGeom = HeatmapLayoutGeometry(
            size: canvasSize,
            weekCount: 10,
            compact: false,
            cells: cells,
            yaw: yawRot,
            pitchAdd: pitchRot,
            zoom: zoomRot,
            pan: panRot
        )
        let frontMost = try XCTUnwrap(cells.max(by: {
            rotGeom.rotatedDepth(week: $0.week, day: $0.dayOfWeek) < rotGeom.rotatedDepth(week: $1.week, day: $1.dayOfWeek)
        }))
        let frontBase = rotGeom.isoCenter(week: frontMost.week, day: frontMost.dayOfWeek)
        let frontRoof = CGPoint(x: frontBase.x, y: frontBase.y - rotGeom.tierHeight(frontMost.tier))
        let hitRotated = HeatmapProjection.hitTest(
            point: frontRoof,
            cells: cells,
            size: canvasSize,
            weekCount: 10,
            compact: false,
            progress: 1.0,
            yaw: yawRot,
            pitchAdd: pitchRot,
            zoom: zoomRot,
            pan: panRot
        )
        XCTAssertEqual(hitRotated?.id, frontMost.id)

        // Out-of-bounds / NaN hit queries safely return nil
        XCTAssertNil(HeatmapProjection.hitTest(
            point: CGPoint(x: -500, y: -500),
            cells: cells,
            size: canvasSize,
            weekCount: 10,
            compact: false,
            progress: 1.0,
            yaw: 0,
            pitchAdd: 0,
            zoom: 1.0,
            pan: .zero
        ))
        XCTAssertNil(HeatmapProjection.hitTest(
            point: CGPoint(x: CGFloat.nan, y: 100),
            cells: cells,
            size: canvasSize,
            weekCount: 10,
            compact: false,
            progress: 1.0,
            yaw: 0,
            pitchAdd: 0,
            zoom: 1.0,
            pan: .zero
        ))
    }

    // MARK: - Adversarial Reviewer Regression Suite (Wildcards, Hard-Cap Compaction, Currency Parser, TCC Guards)

    func testPricingCatalogWildcardGlobPrecedenceAndInvalidJSONRecovery() async throws {
        defer { PricingCatalog.resetOverrides() }
        PricingCatalog.resetOverrides()

        let wildcardJSON = """
        {
          "models": {
            "*": { "inputPerMillion": 1.0, "outputPerMillion": 2.0 },
            "claude-*": { "inputPerMillion": 2.5, "outputPerMillion": 10.0 },
            "claude-sonnet-*": { "inputPerMillion": 4.0, "outputPerMillion": 20.0 },
            "claude-sonnet-4-5": { "inputPerMillion": 9.5, "outputPerMillion": 35.0 },
            "*-flash": { "inputPerMillion": 0.4, "outputPerMillion": 2.2 },
            "gemini-*-pro": { "inputPerMillion": 2.75, "outputPerMillion": 14.0 },
            "*haiku*": { "inputPerMillion": 0.75, "outputPerMillion": 3.5 }
          }
        }
        """
        let parsed = try XCTUnwrap(PricingCatalog.parseOverridesData(Data(wildcardJSON.utf8)))
        PricingCatalog.applyParsedOverrides(parsed)

        // 1. Exact non-wildcard beats prefix wildcard
        XCTAssertEqual(PricingCatalog.pricing(for: "claude-sonnet-4-5-20250929").inputPerMillion, 9.5, accuracy: 0.0001)
        // 2. Specific prefix wildcard ("claude-sonnet-*") beats broader ("claude-*") and catch-all ("*")
        XCTAssertEqual(PricingCatalog.pricing(for: "claude-sonnet-4-7").inputPerMillion, 4.0, accuracy: 0.0001)
        // 3. Substring wildcard ("*haiku*") has 5 literal chars vs "claude-*" (7 literal chars); verify non-claude haiku slug & claude-opus
        XCTAssertEqual(PricingCatalog.pricing(for: "anthropic-haiku-next").inputPerMillion, 0.75, accuracy: 0.0001)
        XCTAssertEqual(PricingCatalog.pricing(for: "claude-opus-4-7").inputPerMillion, 2.5, accuracy: 0.0001)
        // 4. Suffix wildcard ("*-flash") matches "gemini-3-flash" but NOT "gemini-3-flash-lite"
        XCTAssertEqual(PricingCatalog.pricing(for: "gemini-3-flash").inputPerMillion, 0.4, accuracy: 0.0001)
        XCTAssertEqual(PricingCatalog.pricing(for: "gemini-3-flash-lite").inputPerMillion, 1.0, accuracy: 0.0001)
        // 5. Infix wildcard ("gemini-*-pro")
        XCTAssertEqual(PricingCatalog.pricing(for: "models/gemini-4-pro").inputPerMillion, 2.75, accuracy: 0.0001)
        // 6. Synthetic placeholder always remains $0.00 even under "*" catch-all
        XCTAssertEqual(PricingCatalog.pricing(for: "<synthetic>").inputPerMillion, 0.0, accuracy: 0.0001)

        PricingCatalog.resetOverrides()

        // 7. Rapid valid override -> corrupt/invalid JSON + concurrent new JSONL turn -> clean revert & re-index
        try await withClearedQuotaEnvAsync {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("milkit-ov-corrupt-\(UUID().uuidString)", isDirectory: true)
            let projDir = tmpDir.appendingPathComponent(".claude/projects/-Users-alice-Developer-milkit", isDirectory: true)
            let appSupport = tmpDir.appendingPathComponent("AppSupport", isDirectory: true)
            try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
            defer {
                PricingCatalog.resetOverrides()
                try? FileManager.default.removeItem(at: tmpDir)
            }

            let iso = ISO8601DateFormatter().string(from: Date())
            let jsonlURL = projDir.appendingPathComponent("live.jsonl")
            let turn1 = """
            {"type":"assistant","requestId":"r1","sessionId":"s1","timestamp":"\(iso)","message":{"id":"m1","model":"claude-sonnet-4-7","usage":{"input_tokens":1000000,"output_tokens":0}}}
            """ + "\n"
            try turn1.write(to: jsonlURL, atomically: true, encoding: .utf8)

            let overridesURL = appSupport.appendingPathComponent("pricing_overrides.json")
            try """
            {"models":{"claude-sonnet-*":{"inputPerMillion":8.0,"outputPerMillion":20.0}}}
            """.write(to: overridesURL, atomically: true, encoding: .utf8)

            let engine = try UsageEngine(home: tmpDir, dbURL: appSupport.appendingPathComponent("usage.sqlite"), overridesURL: overridesURL)
            await engine.refreshNow()
            let rawS1 = await engine.updateQuery(provider: .all, rangeDays: 7, generation: 1)
            let s1 = try XCTUnwrap(rawS1)
            XCTAssertEqual(s1.snapshot.today.costUSD, 8.0, accuracy: 0.001)

            // Overwrite pricing_overrides.json with corrupt mid-save JSON AND append a 2nd 1M input turn
            try "{ broken json".write(to: overridesURL, atomically: true, encoding: .utf8)
            let turn2 = """
            {"type":"assistant","requestId":"r2","sessionId":"s1","timestamp":"\(iso)","message":{"id":"m2","model":"claude-sonnet-4-7","usage":{"input_tokens":1000000,"output_tokens":0}}}
            """ + "\n"
            try (turn1 + turn2).write(to: jsonlURL, atomically: true, encoding: .utf8)

            await engine.refreshNow()
            XCTAssertEqual(PricingCatalog.activeOverrideCount, 0)
            let rawS2 = await engine.updateQuery(provider: .all, rangeDays: 7, generation: 2)
            let s2 = try XCTUnwrap(rawS2)
            // Built-in claude-sonnet rate is $3.00/1M -> 2 turns * 1M = $6.00 exact (zero $8.00 + $3.00 mixing!)
            XCTAssertEqual(s2.snapshot.today.costUSD, 6.0, accuracy: 0.001)
        }
    }

    func testColdDedupeCompactionSecondaryHardCapProtectsActiveStreamingFilesAndPreservesCube() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("milkit-hardcap-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(atPath: tmp.path + "-wal")
            try? FileManager.default.removeItem(atPath: tmp.path + "-shm")
        }

        let store = try RollupStore(dbURL: tmp)
        let now = Self.fixedNow
        let cal = Self.localGregorianCalendar
        let todayStart = cal.startOfDay(for: now)

        // 15 days old: newer than 45-day primary retention (so step 1 deletes 0), older than 7-day hard-cap guard!
        let day15Date = cal.date(byAdding: .day, value: -15, to: todayStart)!
        let day15Key = LocalDateFormatting.dayAndHour(from: day15Date).day
        let day15MtimeNs = Int64(day15Date.timeIntervalSince1970) * 1_000_000_000

        let day10Date = cal.date(byAdding: .day, value: -10, to: todayStart)!
        let day10Key = LocalDateFormatting.dayAndHour(from: day10Date).day
        let todayMtimeNs = Int64(todayStart.timeIntervalSince1970) * 1_000_000_000

        // A. 1,050 turns in a cold file untouched for 15 days ($1.00 each = $1,050.00)
        let coldCursor = FileCursor(path: "/tmp/bulk-cold.jsonl", inode: 501, byteOffset: 90_000, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: day15MtimeNs)
        let coldRecords = (0..<1_050).map { i in
            UsageRecord(
                dedupeKey: "cc:bulk:\(i)", day: day15Key, hour: 10,
                provider: "claude", source: "claude-code", model: "claude-sonnet-4-5",
                project: "milkit", sessionId: "cc:bulk-cold-sess",
                inputTokens: 100_000, outputTokens: 20_000, cacheReadTokens: 0, cacheCreateTokens: 0,
                costUSD: 1.00, cacheSavedUSD: 0, isEstimated: false
            )
        }
        try store.saveBatch(records: coldRecords, cursor: coldCursor)

        // B. Active file modified TODAY containing a 10-day-old turn ($3.00) that will receive a streaming update ($5.00)
        let activeFileCursor = FileCursor(path: "/tmp/active-today.jsonl", inode: 502, byteOffset: 4_000, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: todayMtimeNs)
        let activeOldTurnChunk1 = UsageRecord(
            dedupeKey: "cc:active-file:stream1", day: day10Key, hour: 12,
            provider: "claude", source: "claude-code", model: "claude-opus-4-7",
            project: "milkit", sessionId: "cc:older-subsession",
            inputTokens: 200_000, outputTokens: 40_000, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 3.00, cacheSavedUSD: 0, isEstimated: false
        )
        try store.saveBatch(records: [activeOldTurnChunk1], cursor: activeFileCursor)

        XCTAssertEqual(store.dedupeRowCount(), 1_051)
        let preTotal = store.buildSnapshot(providerFilter: .all, rangeDays: 365, quotas: [], ingestion: .idle, now: now)
            .dailySeries.reduce(0.0) { $0 + $1.costUSD }
        XCTAssertEqual(preTotal, 1_053.00, accuracy: 0.001)

        // Trigger secondary hard-cap (retentionDays = 45 deletes 0; maxRetainedRows = 1_000 triggers secondary cap!)
        let deleted = try store.compactColdDedupeState(now: now, retentionDays: 45, maxRetainedRows: 1_000)
        XCTAssertEqual(deleted, 1_050)
        XCTAssertEqual(store.dedupeRowCount(), 1, "Active file's row must be preserved across secondary hard-cap compaction")
        XCTAssertEqual(store.cursor(for: "/tmp/bulk-cold.jsonl")?.prunedThroughDay, day15Key)
        XCTAssertEqual(store.cursor(for: "/tmp/active-today.jsonl")?.prunedThroughDay, "")

        // Streaming chunk 2 on active file (+$2.00 delta) MUST NOT be dropped!
        let activeOldTurnChunk2 = UsageRecord(
            dedupeKey: "cc:active-file:stream1", day: day10Key, hour: 12,
            provider: "claude", source: "claude-code", model: "claude-opus-4-7",
            project: "milkit", sessionId: "cc:older-subsession",
            inputTokens: 200_000, outputTokens: 120_000, cacheReadTokens: 0, cacheCreateTokens: 0,
            costUSD: 5.00, cacheSavedUSD: 0, isEstimated: false
        )
        let streamDelta = try store.saveBatch(records: [activeOldTurnChunk2], cursor: activeFileCursor)
        XCTAssertEqual(streamDelta.costUSD, 2.00, accuracy: 0.0001)

        // Inode reset re-read on cold file must not double-count any of the 1,050 pruned turns
        let copiedColdCursor = FileCursor(path: "/tmp/bulk-cold.jsonl", inode: 999, byteOffset: 90_000, lastStepIdx: -1, lastGenIdx: -1, mtimeNs: todayMtimeNs)
        let copyDelta = try store.saveBatch(records: coldRecords, cursor: copiedColdCursor)
        XCTAssertTrue(copyDelta.isEmpty)

        let postTotal = store.buildSnapshot(providerFilter: .all, rangeDays: 365, quotas: [], ingestion: .idle, now: now)
            .dailySeries.reduce(0.0) { $0 + $1.costUSD }
        XCTAssertEqual(postTotal, 1_055.00, accuracy: 0.001)
    }

    @MainActor
    func testSubscriptionPlanCurrencyParserEmptySnapshotAndHotKeyRecordingPause() {
        // 1. Currency parser edge cases (US thousands commas, European decimals, symbols, invalid strings)
        XCTAssertEqual(SubscriptionPlanCosts.parseUserAmount(""), 0.0)
        XCTAssertEqual(SubscriptionPlanCosts.parseUserAmount("  $  "), 0.0)
        XCTAssertEqual(SubscriptionPlanCosts.parseUserAmount("$200"), 200.0)
        XCTAssertEqual(SubscriptionPlanCosts.parseUserAmount("1,000"), 1_000.0)
        XCTAssertEqual(SubscriptionPlanCosts.parseUserAmount("$1,200.50"), 1_200.50)
        XCTAssertEqual(SubscriptionPlanCosts.parseUserAmount("1.200,50"), 1_200.50)
        XCTAssertEqual(SubscriptionPlanCosts.parseUserAmount("19,99"), 19.99)
        XCTAssertNil(SubscriptionPlanCosts.parseUserAmount("not-a-number"))

        // 2. Empty snapshot & partial-provider filter isolation
        let partialPlans = SubscriptionPlanCosts(claudeMonthlyUSD: 200, codexMonthlyUSD: 0, antigravityMonthlyUSD: 0)
        let emptyAllROI = SubscriptionROISummary.compute(
            snapshot: .empty,
            rangeDays: 30,
            providerFilter: .all,
            plans: partialPlans
        )
        XCTAssertTrue(emptyAllROI.hasConfiguredPlan)
        XCTAssertEqual(emptyAllROI.roiMultiplier, 0.0)
        XCTAssertEqual(emptyAllROI.netValueExtractedUSD, -200.0)
        XCTAssertEqual(emptyAllROI.breakEvenProgress, 0.0)

        let unconfiguredCodexFilterROI = SubscriptionROISummary.compute(
            snapshot: .empty,
            rangeDays: 30,
            providerFilter: .codex,
            plans: partialPlans
        )
        XCTAssertFalse(unconfiguredCodexFilterROI.hasConfiguredPlan)
        XCTAssertNil(unconfiguredCodexFilterROI.roiMultiplier)

        // 3. Hotkey recording pause flag triggers AppDelegate re-evaluation callback cleanly
        let suiteName = "io.github.stankela16.milkit.tests.hkrec.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }
        let state = AppState(userDefaults: ud, launchAtLoginController: MockLaunchAtLoginController())
        var callbacks = 0
        state.onGlobalHotKeyChanged = { callbacks += 1 }
        state.isRecordingGlobalHotKey = true
        XCTAssertEqual(callbacks, 1)
        state.isRecordingGlobalHotKey = false
        XCTAssertEqual(callbacks, 2)
    }

    func testCustomFolderLibraryTCCGuardsAndWatchRootReconciliation() async throws {
        try await withClearedQuotaEnvAsync {
            let tmpRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("milkit-tcc-guard-\(UUID().uuidString)", isDirectory: true)
            let homeDir = tmpRoot.appendingPathComponent("home", isDirectory: true)
            let libDir = homeDir.appendingPathComponent("Library", isDirectory: true)
            let appSupDir = libDir.appendingPathComponent("Application Support", isDirectory: true)
            let milkitDir = appSupDir.appendingPathComponent("Milkit", isDirectory: true)
            let milkitSubDir = milkitDir.appendingPathComponent("nested", isDirectory: true)
            let docsArchiveDir = homeDir.appendingPathComponent("Documents/ai-logs-backup", isDirectory: true)
            try FileManager.default.createDirectory(at: milkitSubDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: docsArchiveDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpRoot) }

            XCTAssertNil(UsageEngine.validateCustomDataDirectory(libDir, home: homeDir))
            XCTAssertNil(UsageEngine.validateCustomDataDirectory(appSupDir, home: homeDir))
            XCTAssertNil(UsageEngine.validateCustomDataDirectory(milkitDir, home: homeDir))
            XCTAssertNil(UsageEngine.validateCustomDataDirectory(milkitSubDir, home: homeDir))
            XCTAssertNotNil(UsageEngine.validateCustomDataDirectory(docsArchiveDir, home: homeDir))

            // Verify reconcileWatchPathsIfNeeded() auto-discovers & scans newly installed tool dirs
            let engine = try UsageEngine(home: homeDir, dbURL: milkitDir.appendingPathComponent("usage.sqlite"))
            await engine.start { _, _, _, _, _ in }
            let initialWatched = await engine.watchedPathsForTesting()
            XCTAssertTrue(initialWatched.isEmpty)

            let claudeProj = homeDir.appendingPathComponent(".claude/projects/-Users-alice-Developer-milkit", isDirectory: true)
            try FileManager.default.createDirectory(at: claudeProj, withIntermediateDirectories: true)
            let iso = ISO8601DateFormatter().string(from: Date())
            try """
            {"type":"assistant","requestId":"rec-1","sessionId":"rec-s1","timestamp":"\(iso)","message":{"id":"m1","model":"claude-sonnet-4-5","usage":{"input_tokens":1000000,"output_tokens":0}}}
            """.appending("\n").write(to: claudeProj.appendingPathComponent("s.jsonl"), atomically: true, encoding: .utf8)

            await engine.reconcileWatchPathsIfNeeded()
            let updatedWatched = await engine.watchedPathsForTesting()
            XCTAssertFalse(updatedWatched.isEmpty)
            let rawSnap = await engine.updateQuery(provider: .all, rangeDays: 7, generation: 1)
            let snap = try XCTUnwrap(rawSnap)
            XCTAssertEqual(snap.snapshot.today.costUSD, 3.00, accuracy: 0.001)
        }
    }
}
