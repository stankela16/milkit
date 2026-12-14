import Foundation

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

public enum PricingCatalog {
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
}
