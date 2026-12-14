import CoreFoundation
import Foundation
import os

public struct ModelPricing: Sendable, Hashable {
    public let canonicalName: String
    /// USD per 1,000,000 tokens
    public let inputPerMillion: Double
    public let outputPerMillion: Double
    public let cacheReadPerMillion: Double
    public let cacheCreatePerMillion: Double
    public let isEstimated: Bool

    public init(
        canonicalName: String,
        inputPerMillion: Double,
        outputPerMillion: Double,
        cacheReadPerMillion: Double,
        cacheCreatePerMillion: Double,
        isEstimated: Bool
    ) {
        self.canonicalName = canonicalName
        self.inputPerMillion = inputPerMillion
        self.outputPerMillion = outputPerMillion
        self.cacheReadPerMillion = cacheReadPerMillion
        self.cacheCreatePerMillion = cacheCreatePerMillion
        self.isEstimated = isEstimated
    }

    public func computeCost(
        input: Int64,
        output: Int64,
        cacheRead: Int64,
        cacheCreate: Int64,
        cacheCreate1h: Int64 = 0
    ) -> (costUSD: Double, cacheSavedUSD: Double) {
        let m = 1_000_000.0
        let inCost = Double(max(0, input)) / m * inputPerMillion
        let outCost = Double(max(0, output)) / m * outputPerMillion
        let crCost = Double(max(0, cacheRead)) / m * cacheReadPerMillion
        let cc5mCost = Double(max(0, cacheCreate)) / m * cacheCreatePerMillion
        // 1-hour ephemeral cache creation is 2.0x input price (vs 1.25x for 5m)
        let cc1hCost = Double(max(0, cacheCreate1h)) / m * (inputPerMillion * 2.0)
        let saved = Double(max(0, cacheRead)) / m * max(0, inputPerMillion - cacheReadPerMillion)
        return (inCost + outCost + crCost + cc5mCost + cc1hCost, saved)
    }
}

public struct ModelPricingOverride: Sendable, Equatable, Hashable {
    public let rawPattern: String
    public let normalizedPattern: String
    public let inputPerMillion: Double
    public let outputPerMillion: Double
    public let cacheReadPerMillion: Double
    public let cacheCreatePerMillion: Double
    public let isEstimated: Bool
    public let exactMatchOnly: Bool

    public var hasWildcard: Bool {
        rawPattern.contains("*") || normalizedPattern.contains("*")
    }

    internal var literalLength: Int {
        normalizedPattern.utf8.reduce(0) { $0 + ($1 == UInt8(ascii: "*") ? 0 : 1) }
    }

    public init(
        rawPattern: String,
        normalizedPattern: String,
        inputPerMillion: Double,
        outputPerMillion: Double,
        cacheReadPerMillion: Double,
        cacheCreatePerMillion: Double,
        isEstimated: Bool = false,
        exactMatchOnly: Bool = false
    ) {
        self.rawPattern = rawPattern
        self.normalizedPattern = normalizedPattern
        self.inputPerMillion = inputPerMillion
        self.outputPerMillion = outputPerMillion
        self.cacheReadPerMillion = cacheReadPerMillion
        self.cacheCreatePerMillion = cacheCreatePerMillion
        self.isEstimated = isEstimated
        self.exactMatchOnly = exactMatchOnly
    }
}

public enum PricingCatalog {
    public static let catalogVersion: Int = 1
    private static let maxOverridesFileBytes: Int64 = 1_048_576

    private struct OverrideState: Sendable {
        var rules: [ModelPricingOverride] = []
        var overridesHashHex: String? = nil
    }

    private static let overrideStateLock = OSAllocatedUnfairLock<OverrideState>(initialState: OverrideState())

    /// Deterministic fingerprint of all built-in catalog tiers & rates.
    /// Changing any built-in rate or `catalogVersion` automatically alters this fingerprint so `RollupStore` re-indexes cleanly.
    public static let builtInCatalogFingerprint: String = computeBuiltInFingerprint()

    /// Active pricing fingerprint combining built-in catalog rates + any loaded `pricing_overrides.json` rules.
    public static var currentFingerprint: String {
        let ovHex = overrideStateLock.withLock { $0.overridesHashHex }
        if let ovHex {
            return "\(builtInCatalogFingerprint)+ov-\(ovHex)"
        }
        return builtInCatalogFingerprint
    }

    public static var activeOverrides: [ModelPricingOverride] {
        overrideStateLock.withLock { $0.rules }
    }

    public static var activeOverrideCount: Int {
        overrideStateLock.withLock { $0.rules.count }
    }

    public static func defaultOverridesURL(home: URL = RealHomeResolver.homeDirectory) -> URL {
        home
            .appendingPathComponent("Library/Application Support/Milkit", isDirectory: true)
            .appendingPathComponent("pricing_overrides.json")
    }

    /// Resets any loaded custom overrides back to the built-in offline catalog.
    public static func resetOverrides() {
        overrideStateLock.withLock { state in
            state.rules = []
            state.overridesHashHex = nil
        }
    }

    /// Loads offline custom model pricing overrides from `pricing_overrides.json` (read-only, regular file <= 1 MB).
    /// If `url` is nil or absent on disk, resets overrides to empty and returns `0`.
    @discardableResult
    public static func reloadOverrides(from url: URL?) -> Int {
        guard let url else {
            resetOverrides()
            return 0
        }
        let path = url.path
        var st = stat()
        guard stat(path, &st) == 0 else {
            resetOverrides()
            return 0
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              Int64(st.st_size) <= maxOverridesFileBytes,
              let data = try? Data(contentsOf: url),
              data.count <= Int(maxOverridesFileBytes),
              let parsed = parseOverridesData(data) else {
            // If file exists as invalid/corrupt JSON or non-regular file, preserve clean state (empty overrides) without crashing.
            resetOverrides()
            return 0
        }

        applyParsedOverrides(parsed)
        return parsed.count
    }

    internal static func parseOverridesData(_ data: Data) -> [ModelPricingOverride]? {
        guard let rootObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let modelsDict: [String: Any]
        if let nested = rootObj["models"] as? [String: Any] {
            modelsDict = nested
        } else {
            modelsDict = rootObj
        }

        func strictFiniteRate(_ any: Any?) -> Double? {
            guard let num = any as? NSNumber else { return nil }
            guard CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
            let d = num.doubleValue
            guard d.isFinite, d >= 0.0, d <= 100_000.0 else { return nil }
            return d
        }

        func strictBool(_ any: Any?) -> Bool? {
            guard let num = any as? NSNumber else { return nil }
            guard CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
            return num.boolValue
        }

        var rules: [ModelPricingOverride] = []
        for (rawKey, rawEntry) in modelsDict {
            let trimmedKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmedKey.isEmpty,
                  let dict = rawEntry as? [String: Any] else { continue }
            guard let inRate = strictFiniteRate(dict["inputPerMillion"] ?? dict["input"]),
                  let outRate = strictFiniteRate(dict["outputPerMillion"] ?? dict["output"]) else {
                continue
            }
            let crRate = strictFiniteRate(dict["cacheReadPerMillion"] ?? dict["cacheRead"]) ?? 0.0
            let ccRate = strictFiniteRate(dict["cacheCreatePerMillion"] ?? dict["cacheCreate"]) ?? inRate
            let isEst = strictBool(dict["isEstimated"] ?? dict["estimated"]) ?? false
            let exactOnly = strictBool(dict["exactMatchOnly"] ?? dict["exact"]) ?? false
            let normKey = normalizeModelName(trimmedKey)
            guard !normKey.isEmpty, normKey != "unknown" else { continue }

            rules.append(ModelPricingOverride(
                rawPattern: trimmedKey,
                normalizedPattern: normKey,
                inputPerMillion: inRate,
                outputPerMillion: outRate,
                cacheReadPerMillion: crRate,
                cacheCreatePerMillion: ccRate,
                isEstimated: isEst,
                exactMatchOnly: exactOnly
            ))
        }

        rules.sort { a, b in
            if a.literalLength != b.literalLength {
                return a.literalLength > b.literalLength
            }
            if a.normalizedPattern.count != b.normalizedPattern.count {
                return a.normalizedPattern.count > b.normalizedPattern.count
            }
            if a.rawPattern != b.rawPattern {
                return a.rawPattern < b.rawPattern
            }
            return a.exactMatchOnly && !b.exactMatchOnly
        }
        return rules
    }

    internal static func applyParsedOverrides(_ rules: [ModelPricingOverride]) {
        let ovHex: String?
        if rules.isEmpty {
            ovHex = nil
        } else {
            var h: UInt64 = 14_695_981_039_346_656_037
            for rule in rules {
                fnvMixString(&h, rule.rawPattern)
                fnvMixString(&h, rule.normalizedPattern)
                fnvMixUInt64(&h, rule.inputPerMillion.bitPattern)
                fnvMixUInt64(&h, rule.outputPerMillion.bitPattern)
                fnvMixUInt64(&h, rule.cacheReadPerMillion.bitPattern)
                fnvMixUInt64(&h, rule.cacheCreatePerMillion.bitPattern)
                fnvMixUInt64(&h, rule.isEstimated ? 1 : 0)
                fnvMixUInt64(&h, rule.exactMatchOnly ? 1 : 0)
            }
            ovHex = String(format: "%016llx", h)
        }
        overrideStateLock.withLock { state in
            state.rules = rules
            state.overridesHashHex = ovHex
        }
    }

    /// Normalize Antigravity/Claude/Codex model variants to clean display + pricing names.
    public static func normalizeModelName(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "unknown" }

        var cleaned = s.lowercased()
        if cleaned == "<synthetic>" || cleaned == "synthetic" {
            return "<synthetic>"
        }
        if cleaned.hasPrefix("models/") {
            cleaned = String(cleaned.dropFirst("models/".count))
        }

        // Strip trailing Vertex/deployment version tags (e.g. "claude-sonnet-4-5@20250929")
        if let atIdx = cleaned.firstIndex(of: "@"), atIdx > cleaned.startIndex {
            cleaned = String(cleaned[..<atIdx])
        }

        // Strip known date tags (-YYYYMMDD / -YYYY-MM-DD) and explicit effort/thinking suffixes
        // in a fixed-point loop without blindly clipping arbitrary "-n" / "-d" segments.
        let explicitSuffixes = [":thinking", "-xhigh", "-high", "-medium", "-low"]
        var didStrip = true
        while didStrip {
            didStrip = false
            if let range = cleaned.range(of: #"-\d{8}$"#, options: .regularExpression) {
                cleaned.removeSubrange(range)
                didStrip = true
            }
            if let range = cleaned.range(of: #"-\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) {
                cleaned.removeSubrange(range)
                didStrip = true
            }
            for suffix in explicitSuffixes where cleaned.hasSuffix(suffix) {
                cleaned = String(cleaned.dropLast(suffix.count))
                didStrip = true
            }
        }
        return cleaned.isEmpty ? raw : cleaned
    }

    public static func pricing(for rawModel: String) -> ModelPricing {
        let trimmedRaw = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedRaw.isEmpty {
            return ModelPricing(
                canonicalName: "<synthetic>",
                inputPerMillion: 0,
                outputPerMillion: 0,
                cacheReadPerMillion: 0,
                cacheCreatePerMillion: 0,
                isEstimated: false
            )
        }

        let m = normalizeModelName(trimmedRaw)

        // Synthetic / error placeholder turns carry $0.00 cost
        if m == "<synthetic>" || m == "synthetic" || m == "error" || m == "<error>" || m.hasPrefix("<synthetic") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 0,
                outputPerMillion: 0,
                cacheReadPerMillion: 0,
                cacheCreatePerMillion: 0,
                isEstimated: false
            )
        }

        let overrides = overrideStateLock.withLock { $0.rules }
        if !overrides.isEmpty {
            let lowerRaw = trimmedRaw.lowercased()
            // 1. Exact non-wildcard match takes highest precedence
            if let exact = overrides.first(where: {
                !$0.hasWildcard && ($0.normalizedPattern == m || $0.rawPattern == lowerRaw)
            }) {
                return ModelPricing(
                    canonicalName: m,
                    inputPerMillion: exact.inputPerMillion,
                    outputPerMillion: exact.outputPerMillion,
                    cacheReadPerMillion: exact.cacheReadPerMillion,
                    cacheCreatePerMillion: exact.cacheCreatePerMillion,
                    isEstimated: exact.isEstimated
                )
            }
            // 2. Glob `*` wildcard match (prefix / suffix / infix / catch-all, ordered by literal specificity)
            if let wildcard = overrides.first(where: {
                $0.hasWildcard && (
                    wildcardMatches(pattern: $0.normalizedPattern, candidate: m)
                    || wildcardMatches(pattern: $0.rawPattern, candidate: lowerRaw)
                )
            }) {
                return ModelPricing(
                    canonicalName: m,
                    inputPerMillion: wildcard.inputPerMillion,
                    outputPerMillion: wildcard.outputPerMillion,
                    cacheReadPerMillion: wildcard.cacheReadPerMillion,
                    cacheCreatePerMillion: wildcard.cacheCreatePerMillion,
                    isEstimated: wildcard.isEstimated
                )
            }
            // 3. Non-wildcard substring match (when exactMatchOnly is false, longest pattern first)
            if let substringMatch = overrides.first(where: {
                !$0.hasWildcard && !$0.exactMatchOnly && m.contains($0.normalizedPattern)
            }) {
                return ModelPricing(
                    canonicalName: m,
                    inputPerMillion: substringMatch.inputPerMillion,
                    outputPerMillion: substringMatch.outputPerMillion,
                    cacheReadPerMillion: substringMatch.cacheReadPerMillion,
                    cacheCreatePerMillion: substringMatch.cacheCreatePerMillion,
                    isEstimated: substringMatch.isEstimated
                )
            }
        }

        return builtInPricing(forNormalized: m)
    }

    internal static func builtInPricing(forNormalized m: String) -> ModelPricing {

        // Anthropic Claude family (public API list prices per 1M tokens)
        if m.contains("claude-opus-5")
            || m.contains("claude-opus-4-7") || m.contains("claude-opus-4.7")
            || m.contains("claude-opus-4-6") || m.contains("claude-opus-4.6")
            || m.contains("claude-opus-4-5") || m.contains("claude-opus-4.5") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 5.0,
                outputPerMillion: 25.0,
                cacheReadPerMillion: 0.50,
                cacheCreatePerMillion: 6.25,
                isEstimated: false
            )
        }
        if m.contains("claude-opus-4") || m.contains("claude-3-opus") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 15.0,
                outputPerMillion: 75.0,
                cacheReadPerMillion: 1.50,
                cacheCreatePerMillion: 18.75,
                isEstimated: false
            )
        }
        if m.contains("claude-sonnet")
            || m.contains("claude-3-5-sonnet") || m.contains("claude-3.5-sonnet")
            || m.contains("claude-3-7-sonnet") || m.contains("claude-3.7-sonnet") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 3.0,
                outputPerMillion: 15.0,
                cacheReadPerMillion: 0.30,
                cacheCreatePerMillion: 3.75,
                isEstimated: false
            )
        }
        if m.contains("claude-3-5-haiku") || m.contains("claude-3.5-haiku") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 0.80,
                outputPerMillion: 4.0,
                cacheReadPerMillion: 0.08,
                cacheCreatePerMillion: 1.00,
                isEstimated: false
            )
        }
        if m.contains("claude-haiku-5") || m.contains("claude-haiku-4") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 1.0,
                outputPerMillion: 5.0,
                cacheReadPerMillion: 0.10,
                cacheCreatePerMillion: 1.25,
                isEstimated: false
            )
        }
        if m.contains("claude-3-haiku") || m.contains("claude-3.0-haiku") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 0.25,
                outputPerMillion: 1.25,
                cacheReadPerMillion: 0.03,
                cacheCreatePerMillion: 0.30,
                isEstimated: false
            )
        }

        // Google Gemini family (preview/internal Gemini 4 slugs strictly before generic flash-lite/generation prefixes)
        // Preview / internal Antigravity Gemini 4 & worker/orchestrator slugs (transparently marked estimated)
        if m.contains("gemini-flash-worker-agy")
            || m.contains("gemini-4-hydrogen")
            || (m.contains("gemini-4") && m.contains("flash")) {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 0.50,
                outputPerMillion: 3.0,
                cacheReadPerMillion: 0.05,
                cacheCreatePerMillion: 0.50,
                isEstimated: true
            )
        }
        if m.contains("gemini-4-carbon") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 1.25,
                outputPerMillion: 10.0,
                cacheReadPerMillion: 0.125,
                cacheCreatePerMillion: 1.25,
                isEstimated: true
            )
        }
        if m.contains("gemini-4-neon")
            || m.contains("gemini-pro-orchestrator-neon")
            || m.contains("gemini-4") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 2.0,
                outputPerMillion: 12.0,
                cacheReadPerMillion: 0.20,
                cacheCreatePerMillion: 2.0,
                isEstimated: true
            )
        }
        if m.contains("flash-lite") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 0.10,
                outputPerMillion: 0.40,
                cacheReadPerMillion: 0.025,
                cacheCreatePerMillion: 0.10,
                isEstimated: false
            )
        }
        // Gemini 3 public API rates (exact)
        if m.contains("gemini-3") && m.contains("flash") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 0.50,
                outputPerMillion: 3.0,
                cacheReadPerMillion: 0.05,
                cacheCreatePerMillion: 0.50,
                isEstimated: false
            )
        }
        if m.contains("gemini-3") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 2.0,
                outputPerMillion: 12.0,
                cacheReadPerMillion: 0.20,
                cacheCreatePerMillion: 2.0,
                isEstimated: false
            )
        }
        // Gemini 2.5 / earlier public API rates (exact)
        if m.contains("gemini") && m.contains("flash") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 0.30,
                outputPerMillion: 2.50,
                cacheReadPerMillion: 0.03,
                cacheCreatePerMillion: 0.30,
                isEstimated: false
            )
        }
        if m.contains("gemini-2.5") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 1.25,
                outputPerMillion: 10.0,
                cacheReadPerMillion: 0.125,
                cacheCreatePerMillion: 1.25,
                isEstimated: false
            )
        }

        // OpenAI / Codex CLI family (specific tiers strictly before generic prefixes)
        if m.contains("gpt-5") && m.contains("nano") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 0.05,
                outputPerMillion: 0.40,
                cacheReadPerMillion: 0.005,
                cacheCreatePerMillion: 0.05,
                isEstimated: false
            )
        }
        if m.contains("gpt-5") && m.contains("mini") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 0.25,
                outputPerMillion: 2.0,
                cacheReadPerMillion: 0.025,
                cacheCreatePerMillion: 0.25,
                isEstimated: false
            )
        }
        if m.contains("gpt-5") && m.contains("pro") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 15.0,
                outputPerMillion: 120.0,
                cacheReadPerMillion: 1.50,
                cacheCreatePerMillion: 15.0,
                isEstimated: false
            )
        }
        if m.contains("gpt-5.2") || m.contains("gpt-5.4") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 1.75,
                outputPerMillion: 14.0,
                cacheReadPerMillion: 0.175,
                cacheCreatePerMillion: 1.75,
                isEstimated: false
            )
        }
        if m.contains("gpt-5") || m.contains("codex") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 1.25,
                outputPerMillion: 10.0,
                cacheReadPerMillion: 0.125,
                cacheCreatePerMillion: 1.25,
                isEstimated: false
            )
        }
        if m.contains("o3-pro") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 20.0,
                outputPerMillion: 80.0,
                cacheReadPerMillion: 5.0,
                cacheCreatePerMillion: 20.0,
                isEstimated: false
            )
        }
        if m.contains("o4-mini") || m.contains("o3-mini") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 1.10,
                outputPerMillion: 4.40,
                cacheReadPerMillion: 0.275,
                cacheCreatePerMillion: 1.10,
                isEstimated: false
            )
        }
        if matchesModelToken(m, token: "o3") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 2.0,
                outputPerMillion: 8.0,
                cacheReadPerMillion: 0.50,
                cacheCreatePerMillion: 2.0,
                isEstimated: false
            )
        }
        if m.contains("gpt-4.1-nano") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 0.10,
                outputPerMillion: 0.40,
                cacheReadPerMillion: 0.025,
                cacheCreatePerMillion: 0.10,
                isEstimated: false
            )
        }
        if m.contains("gpt-4.1-mini") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 0.40,
                outputPerMillion: 1.60,
                cacheReadPerMillion: 0.10,
                cacheCreatePerMillion: 0.40,
                isEstimated: false
            )
        }
        if m.contains("gpt-4.1") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 2.0,
                outputPerMillion: 8.0,
                cacheReadPerMillion: 0.50,
                cacheCreatePerMillion: 2.0,
                isEstimated: false
            )
        }
        if m.contains("gpt-4o-mini") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 0.15,
                outputPerMillion: 0.60,
                cacheReadPerMillion: 0.075,
                cacheCreatePerMillion: 0.15,
                isEstimated: false
            )
        }
        if m.contains("gpt-4o") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 2.50,
                outputPerMillion: 10.0,
                cacheReadPerMillion: 1.25,
                cacheCreatePerMillion: 2.50,
                isEstimated: false
            )
        }

        // Family fallback (never silently $0.00 for real unknown models — marks isEstimated = true)
        if m.contains("claude") {
            return ModelPricing(
                canonicalName: m,
                inputPerMillion: 3.0,
                outputPerMillion: 15.0,
                cacheReadPerMillion: 0.30,
                cacheCreatePerMillion: 3.75,
                isEstimated: true
            )
        }
        return ModelPricing(
            canonicalName: m,
            inputPerMillion: 1.25,
            outputPerMillion: 10.0,
            cacheReadPerMillion: 0.125,
            cacheCreatePerMillion: 1.25,
            isEstimated: true
        )
    }

    public static func modelSlug(forEnum value: UInt64) -> String {
        "model-\(value)"
    }

    /// Linear-time two-pointer `*` glob matcher over UTF-8 bytes (zero regex compilation or backtracking blowup).
    internal static func wildcardMatches(pattern: String, candidate: String) -> Bool {
        let pBytes = Array(pattern.utf8)
        let cBytes = Array(candidate.utf8)
        let star = UInt8(ascii: "*")
        var pIdx = 0
        var cIdx = 0
        var starIdx: Int? = nil
        var matchIdx = 0

        while cIdx < cBytes.count {
            if pIdx < pBytes.count && pBytes[pIdx] == cBytes[cIdx] {
                pIdx += 1
                cIdx += 1
            } else if pIdx < pBytes.count && pBytes[pIdx] == star {
                starIdx = pIdx
                matchIdx = cIdx
                pIdx += 1
            } else if let sIdx = starIdx {
                pIdx = sIdx + 1
                matchIdx += 1
                cIdx = matchIdx
            } else {
                return false
            }
        }
        while pIdx < pBytes.count && pBytes[pIdx] == star {
            pIdx += 1
        }
        return pIdx == pBytes.count
    }

    private static func matchesModelToken(_ model: String, token: String) -> Bool {
        var searchStart = model.startIndex
        while let range = model.range(of: token, range: searchStart..<model.endIndex) {
            let beforeOK: Bool
            if range.lowerBound == model.startIndex {
                beforeOK = true
            } else {
                let prev = model[model.index(before: range.lowerBound)]
                beforeOK = !(prev.isLetter || prev.isNumber)
            }
            let afterOK: Bool
            if range.upperBound == model.endIndex {
                afterOK = true
            } else {
                let next = model[range.upperBound]
                afterOK = !(next.isLetter || next.isNumber)
            }
            if beforeOK && afterOK {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    @inline(__always)
    private static func fnvMixUInt64(_ hash: inout UInt64, _ value: UInt64) {
        var v = value
        for _ in 0..<8 {
            hash ^= (v & 0xFF)
            hash &*= 1_099_511_628_211
            v >>= 8
        }
    }

    @inline(__always)
    private static func fnvMixString(_ hash: inout UInt64, _ str: String) {
        for b in str.utf8 {
            hash ^= UInt64(b)
            hash &*= 1_099_511_628_211
        }
        hash ^= 0xFF
        hash &*= 1_099_511_628_211
    }

    private static func computeBuiltInFingerprint() -> String {
        let probes = [
            "claude-opus-5",
            "claude-opus-4-7",
            "claude-opus-4",
            "claude-sonnet-4-5",
            "claude-3-5-haiku",
            "claude-haiku-5",
            "claude-3-haiku",
            "gemini-4-flash",
            "gemini-4-carbon",
            "gemini-4-neon",
            "gemini-2.5-flash-lite",
            "gemini-3-flash",
            "gemini-3-pro",
            "gemini-2.5-flash",
            "gemini-2.5-pro",
            "gpt-5-nano",
            "gpt-5-mini",
            "gpt-5-pro",
            "gpt-5.2",
            "gpt-5.4",
            "gpt-5-codex",
            "o3-pro",
            "o4-mini",
            "o3-mini",
            "o3",
            "gpt-4.1-nano",
            "gpt-4.1-mini",
            "gpt-4.1",
            "gpt-4o-mini",
            "gpt-4o",
            "claude-future-fallback",
            "generic-future-fallback"
        ]
        var h: UInt64 = 14_695_981_039_346_656_037
        fnvMixUInt64(&h, UInt64(catalogVersion))
        for slug in probes {
            let norm = normalizeModelName(slug)
            let p = builtInPricing(forNormalized: norm)
            fnvMixString(&h, norm)
            fnvMixUInt64(&h, p.inputPerMillion.bitPattern)
            fnvMixUInt64(&h, p.outputPerMillion.bitPattern)
            fnvMixUInt64(&h, p.cacheReadPerMillion.bitPattern)
            fnvMixUInt64(&h, p.cacheCreatePerMillion.bitPattern)
            fnvMixUInt64(&h, p.isEstimated ? 1 : 0)
        }
        return String(format: "v%d-%016llx", catalogVersion, h)
    }
}
