import Foundation

/// Passive, zero-CPU read-only reader for Claude Code, OpenAI Codex CLI, and Antigravity local quota caches.
/// Never polls remote APIs or spawns processes — preserves true cache timestamps so `QuotaItem.health(at:)`
/// accurately distinguishes live, recently reset, stale, and inactive (>48h) quota caches.
public enum QuotaReader {
    private static let codexTailScanWindows: [UInt64] = [131_072, 524_288, 2_097_152] // 128 KB -> 512 KB -> 2 MB
    private static let antigravitySubdirs = ["antigravity", "antigravity-ide", "antigravity-cli"]

    public static func readAll(home: URL) -> [QuotaItem] {
        var items: [QuotaItem] = []
        items.append(contentsOf: readClaudeQuotas(home: home))
        items.append(contentsOf: readCodexQuotas(home: home))
        items.append(contentsOf: readAntigravityQuotas(home: home))
        return items
    }

    public static func readCodexQuotas(home: URL) -> [QuotaItem] {
        let codexHome: URL = {
            if let override = ProcessInfo.processInfo.environment["CODEX_HOME"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !override.isEmpty {
                let expanded = (override as NSString).expandingTildeInPath
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
            return home.appendingPathComponent(".codex", isDirectory: true)
        }()
        let sessionsDir = codexHome.appendingPathComponent("sessions", isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionsDir.path) else { return [] }

        let candidates = recentCodexSessionFiles(in: sessionsDir, limit: 5, fileManager: fm)
        for candidate in candidates {
            if let items = extractCodexRateLimits(from: candidate.url, fallbackFetchedAt: candidate.mtime) {
                return items
            }
        }
        return []
    }

    /// Inspects `YYYY/MM/DD` subdirectories in descending order first so we never deeply walk
    /// months of historical rollout logs; falls back to an enumerator only for non-standard layouts.
    private static func recentCodexSessionFiles(
        in sessionsDir: URL,
        limit: Int,
        fileManager fm: FileManager
    ) -> [(url: URL, mtime: Date)] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey]
        guard let topEntries = try? fm.contentsOfDirectory(
            at: sessionsDir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var collected: [(url: URL, mtime: Date)] = []
        var yearDirs: [URL] = []

        for entry in topEntries {
            let vals = try? entry.resourceValues(forKeys: Set(keys))
            if vals?.isRegularFile == true, entry.pathExtension == "jsonl" {
                collected.append((entry, vals?.contentModificationDate ?? .distantPast))
            } else if vals?.isDirectory == true {
                let name = entry.lastPathComponent
                if name.count == 4, name.allSatisfy(\.isASCII), name.allSatisfy(\.isNumber) {
                    yearDirs.append(entry)
                }
            }
        }

        yearDirs.sort { $0.lastPathComponent > $1.lastPathComponent }
        var populatedDayDirs = 0

        outerYear: for yearDir in yearDirs {
            guard let monthEntries = try? fm.contentsOfDirectory(
                at: yearDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            let monthDirs = monthEntries
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }

            for monthDir in monthDirs {
                guard let dayEntries = try? fm.contentsOfDirectory(
                    at: monthDir,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }
                let dayDirs = dayEntries
                    .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                    .sorted { $0.lastPathComponent > $1.lastPathComponent }

                for dayDir in dayDirs {
                    guard let files = try? fm.contentsOfDirectory(
                        at: dayDir,
                        includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                        options: [.skipsHiddenFiles]
                    ) else { continue }

                    var foundInDay = false
                    for file in files where file.pathExtension == "jsonl" {
                        let vals = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
                        guard vals?.isRegularFile == true else { continue }
                        collected.append((file, vals?.contentModificationDate ?? .distantPast))
                        foundInDay = true
                    }
                    if foundInDay {
                        populatedDayDirs += 1
                        // Scan up to 14 populated day directories so resumed multi-day sessions
                        // stored under older creation-date folders still win by file mtime.
                        if collected.count >= max(limit, 14) && populatedDayDirs >= 14 {
                            break outerYear
                        }
                    }
                }
            }
        }

        // Fallback for non-YYYY/MM/DD session layouts
        if collected.isEmpty,
           let enumerator = fm.enumerator(
               at: sessionsDir,
               includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
               options: [.skipsHiddenFiles]
           ) {
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard vals?.isRegularFile == true else { continue }
                collected.append((url, vals?.contentModificationDate ?? .distantPast))
            }
        }

        collected.sort { $0.mtime > $1.mtime }
        return Array(collected.prefix(limit))
    }

    private static func extractCodexRateLimits(from fileURL: URL, fallbackFetchedAt: Date) -> [QuotaItem]? {
        guard let fh = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? fh.close() }

        let size = (try? fh.seekToEnd()) ?? 0
        guard size > 0 else { return nil }

        for windowBytes in codexTailScanWindows {
            let readStart = size > windowBytes ? (size - windowBytes) : 0
            do {
                try fh.seek(toOffset: readStart)
            } catch {
                return nil
            }
            guard let tailData = try? fh.readToEnd(), !tailData.isEmpty else { return nil }

            // If seeking mid-file, skip the partial first line so we never split a multi-byte UTF-8 sequence.
            let text: String
            if readStart > 0 {
                guard let firstNewline = tailData.firstIndex(of: 0x0A) else {
                    continue // Single trailing line exceeds current window; expand tail window
                }
                let nextIdx = tailData.index(after: firstNewline)
                text = String(decoding: tailData[nextIdx...], as: UTF8.self)
            } else {
                text = String(decoding: tailData, as: UTF8.self)
            }

            for line in text.split(separator: "\n").reversed() {
                guard line.contains("\"rate_limits\""),
                      let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let payload = obj["payload"] as? [String: Any],
                      let rl = payload["rate_limits"] as? [String: Any] else { continue }

                let fetchedAt = (obj["timestamp"] as? String).flatMap(LocalDateFormatting.parseISO8601) ?? fallbackFetchedAt

                var out: [QuotaItem] = []
                if let primary = rl["primary"] as? [String: Any],
                   let used = numericDouble(primary["used_percent"]) {
                    let reset = parseTimestamp(primary["resets_at"])
                    out.append(QuotaItem(
                        id: "codex-5h",
                        label: "Codex 5h",
                        sublabel: "Session window",
                        provider: .codex,
                        usedFraction: min(1, max(0, used / 100.0)),
                        resetsAt: reset,
                        fetchedAt: fetchedAt,
                        isAvailable: true
                    ))
                }
                if let secondary = rl["secondary"] as? [String: Any],
                   let used = numericDouble(secondary["used_percent"]) {
                    let reset = parseTimestamp(secondary["resets_at"])
                    out.append(QuotaItem(
                        id: "codex-7d",
                        label: "Codex 7d",
                        sublabel: "Weekly window",
                        provider: .codex,
                        usedFraction: min(1, max(0, used / 100.0)),
                        resetsAt: reset,
                        fetchedAt: fetchedAt,
                        isAvailable: true
                    ))
                }
                if !out.isEmpty { return out }
            }

            if readStart == 0 {
                break
            }
        }
        return nil
    }

    public static func readClaudeQuotas(home: URL) -> [QuotaItem] {
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            candidates.append(URL(fileURLWithPath: expanded, isDirectory: true).appendingPathComponent(".claude.json"))
        }
        candidates.append(home.appendingPathComponent(".claude.json"))

        let fm = FileManager.default
        for url in candidates {
            guard fm.fileExists(atPath: url.path),
                  let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cached = json["cachedUsageUtilization"] as? [String: Any],
                  let util = cached["utilization"] as? [String: Any] else {
                continue
            }

            // Preserve exact fetchedAtMs so QuotaItem.health(at:) honestly identifies ancient caches as .inactive
            let fetchedAt: Date? = {
                if let d = parseTimestamp(cached["fetchedAtMs"]) {
                    return d
                }
                return (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
            }()

            var out: [QuotaItem] = []

            if let five = util["five_hour"] as? [String: Any],
               let pct = numericDouble(five["utilization"]) {
                let reset = parseTimestamp(five["resets_at"])
                out.append(QuotaItem(
                    id: "claude-5h",
                    label: "Claude 5h",
                    sublabel: "Session window",
                    provider: .claude,
                    usedFraction: min(1, max(0, pct / 100.0)),
                    resetsAt: reset,
                    fetchedAt: fetchedAt,
                    isAvailable: true
                ))
            }

            if let seven = util["seven_day"] as? [String: Any],
               let pct = numericDouble(seven["utilization"]) {
                let reset = parseTimestamp(seven["resets_at"])
                out.append(QuotaItem(
                    id: "claude-7d",
                    label: "Claude 7d",
                    sublabel: "Weekly window",
                    provider: .claude,
                    usedFraction: min(1, max(0, pct / 100.0)),
                    resetsAt: reset,
                    fetchedAt: fetchedAt,
                    isAvailable: true
                ))
            }

            if !out.isEmpty {
                return out
            }
        }

        return []
    }

    public static func readAntigravityQuotas(home: URL, now: Date = Date()) -> [QuotaItem] {
        let fm = FileManager.default
        var cacheFiles: [(url: URL, id: String, label: String)] = []
        var seenPaths = Set<String>()

        func appendCaches(in directory: URL, fallbackId: String, fallbackLabel: String) {
            guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
                return
            }
            let matches = entries
                .filter { $0.lastPathComponent.hasPrefix(".quota_cache") && $0.pathExtension == "json" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for url in matches {
                let canonicalPath = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard seenPaths.insert(canonicalPath).inserted else { continue }
                let stem = url.deletingPathExtension().lastPathComponent
                let suffix = stem
                    .replacingOccurrences(of: ".quota_cache_", with: "")
                    .replacingOccurrences(of: ".quota_cache", with: "")
                let itemId = suffix.isEmpty ? fallbackId : "agy-\(suffix.lowercased())"
                let itemLabel = suffix.isEmpty ? fallbackLabel : "Antigravity · \(suffix.uppercased())"
                cacheFiles.append((url: url, id: itemId, label: itemLabel))
            }
        }

        // 1. Standard single-profile directories (antigravity, antigravity-ide, antigravity-cli)
        for sub in antigravitySubdirs {
            appendCaches(
                in: home.appendingPathComponent(".gemini/\(sub)", isDirectory: true),
                fallbackId: "agy-default",
                fallbackLabel: "Antigravity"
            )
        }

        // 2. Multi-profile root & sorted Profile* directories
        let profilesDir = home.appendingPathComponent("AntigravityProfiles", isDirectory: true)
        appendCaches(in: profilesDir, fallbackId: "agy-profile", fallbackLabel: "Antigravity")

        if let profileEntries = try? fm.contentsOfDirectory(at: profilesDir, includingPropertiesForKeys: nil) {
            let sortedProfiles = profileEntries
                .filter { $0.lastPathComponent.hasPrefix("Profile") }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for prof in sortedProfiles {
                let pname = prof.lastPathComponent
                let fid = "agy-\(pname.lowercased())"
                let flabel = "Antigravity · \(pname)"
                appendCaches(in: prof, fallbackId: fid, fallbackLabel: flabel)
                for sub in antigravitySubdirs {
                    appendCaches(
                        in: prof.appendingPathComponent("home/.gemini/\(sub)", isDirectory: true),
                        fallbackId: fid,
                        fallbackLabel: flabel
                    )
                }
            }
        }

        var out: [QuotaItem] = []
        var idToIndex: [String: Int] = [:]

        for entry in cacheFiles {
            guard let data = try? Data(contentsOf: entry.url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            let tier = (json["tier"] as? String) ?? "Standard"
            let updated: Date? = {
                for key in ["updated", "fetchedAtMs", "fetchedAt", "fetched_at"] {
                    if let d = parseTimestamp(json[key]) {
                        return d
                    }
                }
                return (try? fm.attributesOfItem(atPath: entry.url.path)[.modificationDate] as? Date)
            }()

            // In .quota_cache*.json, g5_pct / gw_pct / c5_pct / cw_pct represent REMAINING percent (100 = full remaining)
            let g5Opt = numericDouble(json["g5_pct"])
            let gwOpt = numericDouble(json["gw_pct"])
            let c5Opt = numericDouble(json["c5_pct"])
            let cwOpt = numericDouble(json["cw_pct"])

            let hasGemini = g5Opt != nil || gwOpt != nil
            let hasClaude = c5Opt != nil || cwOpt != nil

            let g5Rem = g5Opt ?? 100
            let gwRem = gwOpt ?? 100
            let g5Reset = parseTimestamp(json["g5_reset"]) ?? parseTimestamp(json["g5_time"])
            let gwReset = parseTimestamp(json["gw_reset"]) ?? parseTimestamp(json["gw_time"])

            let c5Rem = c5Opt ?? 100
            let cwRem = cwOpt ?? 100
            let c5Reset = parseTimestamp(json["c5_reset"]) ?? parseTimestamp(json["c5_time"])
            let cwReset = parseTimestamp(json["cw_reset"]) ?? parseTimestamp(json["cw_time"])

            struct WindowSample {
                let rawUsed: Double
                let resetsAt: Date?
                let isExpired: Bool
                let liveUsed: Double
                let effectiveRemPct: Int
            }

            func makeWindow(rem: Double, reset: Date?) -> WindowSample {
                let clampedRem = min(100, max(0, rem))
                let rawUsed = max(0, min(1, (100.0 - clampedRem) / 100.0))
                let expired = reset.map { $0 <= now } ?? false
                let liveUsed = expired ? 0.0 : rawUsed
                let effRem = expired ? 100 : Int(clampedRem.rounded())
                return WindowSample(
                    rawUsed: rawUsed,
                    resetsAt: reset,
                    isExpired: expired,
                    liveUsed: liveUsed,
                    effectiveRemPct: effRem
                )
            }

            let g5 = makeWindow(rem: g5Rem, reset: g5Reset)
            let gw = makeWindow(rem: gwRem, reset: gwReset)
            let c5 = makeWindow(rem: c5Rem, reset: c5Reset)
            let cw = makeWindow(rem: cwRem, reset: cwReset)

            var windows: [WindowSample] = []
            if hasGemini || !hasClaude {
                windows.append(g5)
                windows.append(gw)
            }
            if hasClaude {
                windows.append(c5)
                windows.append(cw)
            }

            // Pick the true active bottleneck across all live windows so an expired 5h window
            // NEVER falsely resets an active weekly window (or live Claude pool) to 0% Ready.
            let liveNonZero = windows.filter { !$0.isExpired && $0.liveUsed > 0.0001 }

            let primaryUsed: Double
            let primaryReset: Date?
            let secondaryUsed: Double?
            let secondaryReset: Date?

            if let bottleneck = liveNonZero.max(by: { a, b in
                if abs(a.liveUsed - b.liveUsed) > 0.0001 {
                    return a.liveUsed < b.liveUsed
                }
                switch (a.resetsAt, b.resetsAt) {
                case let (ra?, rb?): return ra > rb // Prefer sooner reset on tie
                case (nil, _?): return true
                case (_?, nil): return false
                case (nil, nil): return false
                }
            }) {
                primaryUsed = bottleneck.liveUsed
                primaryReset = bottleneck.resetsAt

                // Retain the highest-utilization window that outlives primaryReset so live
                // TimelineView ticks past a 5h reset transition directly to the active weekly pool.
                if let pReset = primaryReset {
                    let fallbackWindow = liveNonZero
                        .filter { w in
                            guard let r = w.resetsAt else { return true }
                            return r > pReset
                        }
                        .max(by: { $0.liveUsed < $1.liveUsed })
                    secondaryUsed = fallbackWindow?.liveUsed
                    secondaryReset = fallbackWindow?.resetsAt
                } else {
                    secondaryUsed = nil
                    secondaryReset = nil
                }
            } else {
                // No live non-zero usage; preserve the most recent expired reset timestamp if present
                let expiredWindows = windows.filter { $0.isExpired }
                if let latestExpired = expiredWindows.max(by: {
                    ($0.resetsAt ?? .distantPast) < ($1.resetsAt ?? .distantPast)
                }) {
                    primaryUsed = latestExpired.rawUsed
                    primaryReset = latestExpired.resetsAt
                } else {
                    primaryUsed = 0
                    primaryReset = nil
                }
                secondaryUsed = nil
                secondaryReset = nil
            }

            let sublabel: String
            if hasClaude && hasGemini {
                sublabel = "\(tier) · Gem \(g5.effectiveRemPct)%/\(gw.effectiveRemPct)% · Claude \(c5.effectiveRemPct)%/\(cw.effectiveRemPct)%"
            } else if hasClaude {
                sublabel = "\(tier) · Claude \(c5.effectiveRemPct)% 5h / \(cw.effectiveRemPct)% wk"
            } else {
                sublabel = "\(tier) · Gemini \(g5.effectiveRemPct)% 5h / \(gw.effectiveRemPct)% wk"
            }

            let item = QuotaItem(
                id: entry.id,
                label: entry.label,
                sublabel: sublabel,
                provider: .antigravity,
                usedFraction: primaryUsed,
                resetsAt: primaryReset,
                fetchedAt: updated,
                isAvailable: true,
                secondaryUsedFraction: secondaryUsed,
                secondaryResetsAt: secondaryReset
            )

            if let existingIdx = idToIndex[item.id] {
                let existingDate = out[existingIdx].fetchedAt ?? .distantPast
                let newDate = item.fetchedAt ?? .distantPast
                if newDate > existingDate {
                    out[existingIdx] = item
                }
            } else {
                idToIndex[item.id] = out.count
                out.append(item)
            }
        }

        return out
    }

    private static func numericDouble(_ value: Any?) -> Double? {
        guard let num = value as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }

    private static func parseTimestamp(_ value: Any?) -> Date? {
        guard let value, !(value is NSNull) else { return nil }
        if let num = numericDouble(value) {
            if num > 1_000_000_000_000 {
                return Date(timeIntervalSince1970: num / 1000.0)
            }
            if num > 1_600_000_000 {
                return Date(timeIntervalSince1970: num)
            }
            return nil
        }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let iso = LocalDateFormatting.parseISO8601(trimmed) {
                return iso
            }
            if let num = Double(trimmed), num.isFinite {
                if num > 1_000_000_000_000 {
                    return Date(timeIntervalSince1970: num / 1000.0)
                }
                if num > 1_600_000_000 {
                    return Date(timeIntervalSince1970: num)
                }
            }
        }
        return nil
    }
}
