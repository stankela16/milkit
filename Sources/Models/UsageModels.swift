import Foundation

public enum ProviderKind: String, Sendable, CaseIterable, Identifiable, Codable {
    case claude = "claude"
    case codex = "codex"
    case antigravity = "antigravity"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex CLI"
        case .antigravity: "Antigravity"
        }
    }

    public var shortName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }
}

public enum ProviderFilter: String, Sendable, CaseIterable, Identifiable {
    case all = "All"
    case claude = "Claude"
    case codex = "Codex"
    case antigravity = "Antigravity"

    public var id: String { rawValue }

    public var providerRawValue: String? {
        switch self {
        case .all: nil
        case .claude: ProviderKind.claude.rawValue
        case .codex: ProviderKind.codex.rawValue
        case .antigravity: ProviderKind.antigravity.rawValue
        }
    }

    public func matches(_ provider: String) -> Bool {
        guard let raw = providerRawValue else { return true }
        return provider == raw
    }
}

public enum HeatmapMetric: String, Sendable, CaseIterable, Identifiable, Codable {
    case usd = "USD"
    case tokens = "Tokens"
    case sessions = "Sessions"

    public var id: String { rawValue }

    public var symbolName: String {
        switch self {
        case .usd: "dollarsign.circle"
        case .tokens: "cpu"
        case .sessions: "bolt.horizontal.circle"
        }
    }
}

public enum TimeRangeFilter: String, Sendable, CaseIterable, Identifiable {
    case days7 = "7D"
    case days30 = "30D"
    case days90 = "90D"
    case year1 = "1Y"

    public var id: String { rawValue }

    public var dayCount: Int {
        switch self {
        case .days7: 7
        case .days30: 30
        case .days90: 90
        case .year1: 365
        }
    }
}

public enum DashboardTab: String, Sendable, CaseIterable, Identifiable {
    case overview = "Overview"
    case projects = "Projects"
    case models = "Models"
    case insights = "Insights"

    public var id: String { rawValue }

    public var symbolName: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .projects: "folder"
        case .models: "cpu"
        case .insights: "chart.xyaxis.line"
        }
    }
}

public enum AppearanceOverride: String, Sendable, CaseIterable, Identifiable, Codable {
    case system = "System"
    case dark = "Dark"
    case light = "Light"

    public var id: String { rawValue }
}

public enum WidgetSizePreset: String, Sendable, CaseIterable, Identifiable {
    case compact = "Compact"
    case standard = "Standard"
    case large = "Large"

    public var id: String { rawValue }

    public var dimensions: CGSize {
        switch self {
        case .compact: CGSize(width: 360, height: 224)
        case .standard: CGSize(width: 424, height: 260)
        case .large: CGSize(width: 540, height: 336)
        }
    }
}

public enum VelocityMetric: String, Sendable, CaseIterable, Identifiable {
    case apiCost = "API Equivalent"
    case totalTokens = "Total Tokens"
    case cacheSaved = "Cache Saved"
    case sessions = "Sessions"

    public var id: String { rawValue }
}

public struct DayActivity: Sendable, Identifiable, Hashable {
    public let day: String // YYYY-MM-DD (local timezone)
    public let date: Date
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheCreateTokens: Int64
    public let costUSD: Double
    public let cacheSavedUSD: Double
    public let claudeCostUSD: Double
    public let codexCostUSD: Double
    public let agyCostUSD: Double
    public let sessions: Int
    public let topProject: String
    public let isEstimated: Bool

    public init(
        day: String,
        date: Date,
        inputTokens: Int64,
        outputTokens: Int64,
        cacheReadTokens: Int64,
        cacheCreateTokens: Int64,
        costUSD: Double,
        cacheSavedUSD: Double,
        claudeCostUSD: Double,
        codexCostUSD: Double = 0,
        agyCostUSD: Double,
        sessions: Int,
        topProject: String,
        isEstimated: Bool
    ) {
        self.day = day
        self.date = date
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreateTokens = cacheCreateTokens
        self.costUSD = costUSD
        self.cacheSavedUSD = cacheSavedUSD
        self.claudeCostUSD = claudeCostUSD
        self.codexCostUSD = codexCostUSD
        self.agyCostUSD = agyCostUSD
        self.sessions = sessions
        self.topProject = topProject
        self.isEstimated = isEstimated
    }

    public var id: String { day }

    public var totalTokens: Int64 {
        inputTokens + outputTokens + cacheReadTokens + cacheCreateTokens
    }

    public var activeTokens: Int64 {
        inputTokens + outputTokens
    }

    public func value(for metric: HeatmapMetric) -> Double {
        switch metric {
        case .usd: costUSD
        case .tokens: Double(totalTokens)
        case .sessions: Double(sessions)
        }
    }

    public static func empty(day: String, date: Date) -> DayActivity {
        DayActivity(
            day: day,
            date: date,
            inputTokens: 0,
            outputTokens: 0,
            cacheReadTokens: 0,
            cacheCreateTokens: 0,
            costUSD: 0,
            cacheSavedUSD: 0,
            claudeCostUSD: 0,
            agyCostUSD: 0,
            sessions: 0,
            topProject: "",
            isEstimated: false
        )
    }
}

public struct DayDetailBreakdown: Sendable, Hashable {
    public let day: DayActivity
    public let projects: [ProjectStat]
    public let models: [ModelStat]

    public init(day: DayActivity, projects: [ProjectStat], models: [ModelStat]) {
        self.day = day
        self.projects = projects
        self.models = models
    }
}

public struct ProjectStat: Sendable, Identifiable, Hashable {
    public let project: String
    public let totalTokens: Int64
    public let costUSD: Double
    public let cacheSavedUSD: Double
    public let claudeCostUSD: Double
    public let codexCostUSD: Double
    public let agyCostUSD: Double
    public let sessions: Int
    public var turns: Int64
    public var cacheHitRate: Double
    public var lastActiveDay: String?
    public var dailyCosts: [Double]

    public init(
        project: String,
        totalTokens: Int64,
        costUSD: Double,
        cacheSavedUSD: Double,
        claudeCostUSD: Double,
        codexCostUSD: Double = 0,
        agyCostUSD: Double,
        sessions: Int,
        turns: Int64 = 0,
        cacheHitRate: Double = 0,
        lastActiveDay: String? = nil,
        dailyCosts: [Double] = []
    ) {
        self.project = project
        self.totalTokens = totalTokens
        self.costUSD = costUSD
        self.cacheSavedUSD = cacheSavedUSD
        self.claudeCostUSD = claudeCostUSD
        self.codexCostUSD = codexCostUSD
        self.agyCostUSD = agyCostUSD
        self.sessions = sessions
        self.turns = turns
        self.cacheHitRate = cacheHitRate
        self.lastActiveDay = lastActiveDay
        self.dailyCosts = dailyCosts
    }

    public var id: String { project }

    public var claudeShare: Double {
        guard costUSD > 0 else { return 0 }
        return min(1, max(0, claudeCostUSD / costUSD))
    }

    public var codexShare: Double {
        guard costUSD > 0 else { return 0 }
        return min(1, max(0, codexCostUSD / costUSD))
    }

    public var agyShare: Double {
        guard costUSD > 0 else { return 0 }
        return min(1, max(0, agyCostUSD / costUSD))
    }
}

public struct ModelStat: Sendable, Identifiable, Hashable {
    public let model: String
    public let provider: String
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheCreateTokens: Int64
    public let costUSD: Double
    public let isEstimated: Bool
    public var turns: Int64
    public var cacheSavedUSD: Double
    public var cacheHitRate: Double

    public init(
        model: String,
        provider: String,
        inputTokens: Int64,
        outputTokens: Int64,
        cacheReadTokens: Int64,
        cacheCreateTokens: Int64,
        costUSD: Double,
        isEstimated: Bool,
        turns: Int64 = 0,
        cacheSavedUSD: Double = 0,
        cacheHitRate: Double = 0
    ) {
        self.model = model
        self.provider = provider
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreateTokens = cacheCreateTokens
        self.costUSD = costUSD
        self.isEstimated = isEstimated
        self.turns = turns
        self.cacheSavedUSD = cacheSavedUSD
        self.cacheHitRate = cacheHitRate
    }

    public var id: String { "\(provider):\(model)" }

    public var totalTokens: Int64 {
        inputTokens + outputTokens + cacheReadTokens + cacheCreateTokens
    }
}

public struct ProjectDayPoint: Sendable, Equatable, Hashable, Identifiable {
    public let dayKey: String
    public let costUSD: Double
    public let tokens: Int64
    public let turns: Int64

    public init(dayKey: String, costUSD: Double, tokens: Int64, turns: Int64 = 0) {
        self.dayKey = dayKey
        self.costUSD = costUSD
        self.tokens = tokens
        self.turns = turns
    }

    public var id: String { dayKey }
}

public struct ProjectDetailBreakdown: Sendable, Equatable, Hashable {
    public let project: String
    public let totalCostUSD: Double
    public let totalTokens: Int64
    public let cacheSavedUSD: Double
    public let turns: Int64
    public let sessions: Int
    public let cacheHitRate: Double
    public let lastActiveDay: String?
    public let claudeCostUSD: Double
    public let codexCostUSD: Double
    public let agyCostUSD: Double
    public let dailySeries: [ProjectDayPoint]
    public let topModels: [ModelStat]
    public let hourlyCosts: [Double]

    public init(
        project: String,
        totalCostUSD: Double,
        totalTokens: Int64,
        cacheSavedUSD: Double,
        turns: Int64,
        sessions: Int,
        cacheHitRate: Double,
        lastActiveDay: String?,
        claudeCostUSD: Double,
        codexCostUSD: Double,
        agyCostUSD: Double,
        dailySeries: [ProjectDayPoint],
        topModels: [ModelStat],
        hourlyCosts: [Double] = Array(repeating: 0, count: 24)
    ) {
        self.project = project
        self.totalCostUSD = totalCostUSD
        self.totalTokens = totalTokens
        self.cacheSavedUSD = cacheSavedUSD
        self.turns = turns
        self.sessions = sessions
        self.cacheHitRate = cacheHitRate
        self.lastActiveDay = lastActiveDay
        self.claudeCostUSD = claudeCostUSD
        self.codexCostUSD = codexCostUSD
        self.agyCostUSD = agyCostUSD
        self.dailySeries = dailySeries
        self.topModels = topModels
        self.hourlyCosts = hourlyCosts
    }
}

public enum QuotaHealth: String, Sendable, Equatable, Hashable {
    case active
    case ready
    case stale
    case inactive
}

public struct QuotaItem: Sendable, Identifiable, Hashable {
    public let id: String
    public let label: String
    public let sublabel: String
    public let provider: ProviderKind
    /// 0.0...1.0 utilization USED (0.0 = fresh/ready, 1.0 = exhausted)
    public let usedFraction: Double
    public let resetsAt: Date?
    public let fetchedAt: Date?
    public let isAvailable: Bool
    public var secondaryUsedFraction: Double?
    public var secondaryResetsAt: Date?

    private static let staleThresholdSeconds: TimeInterval = 3600
    private static let inactiveThresholdSeconds: TimeInterval = 48 * 3600

    public init(
        id: String,
        label: String,
        sublabel: String,
        provider: ProviderKind,
        usedFraction: Double,
        resetsAt: Date?,
        fetchedAt: Date?,
        isAvailable: Bool,
        secondaryUsedFraction: Double? = nil,
        secondaryResetsAt: Date? = nil
    ) {
        self.id = id
        self.label = label
        self.sublabel = sublabel
        self.provider = provider
        self.usedFraction = usedFraction
        self.resetsAt = resetsAt
        self.fetchedAt = fetchedAt
        self.isAvailable = isAvailable
        self.secondaryUsedFraction = secondaryUsedFraction
        self.secondaryResetsAt = secondaryResetsAt
    }

    private func hasLiveSecondaryWindow(at now: Date) -> Bool {
        guard let secUsed = secondaryUsedFraction, secUsed.isFinite, secUsed > 0.0001 else { return false }
        guard let secReset = secondaryResetsAt else { return true }
        return secReset > now
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        guard let resetsAt else { return false }
        guard resetsAt <= now else { return false }
        return !hasLiveSecondaryWindow(at: now)
    }

    public var isExpired: Bool {
        isExpired(at: Date())
    }

    public func effectiveResetsAt(at now: Date = Date()) -> Date? {
        if let resetsAt, resetsAt <= now, hasLiveSecondaryWindow(at: now) {
            return secondaryResetsAt
        }
        return resetsAt
    }

    public var effectiveResetsAt: Date? {
        effectiveResetsAt(at: Date())
    }

    public func effectiveUsedFraction(at now: Date = Date()) -> Double {
        if !isAvailable { return 0 }
        if let resetsAt, resetsAt <= now {
            if hasLiveSecondaryWindow(at: now), let secUsed = secondaryUsedFraction, secUsed.isFinite {
                return min(1, max(0, secUsed))
            }
            return 0
        }
        guard usedFraction.isFinite else { return 0 }
        return min(1, max(0, usedFraction))
    }

    public var effectiveUsedFraction: Double {
        effectiveUsedFraction(at: Date())
    }

    public func effectiveUsedPercent(at now: Date = Date()) -> Int {
        Int((effectiveUsedFraction(at: now) * 100).rounded())
    }

    public var effectiveUsedPercent: Int {
        effectiveUsedPercent(at: Date())
    }

    public func ageMinutes(at now: Date = Date()) -> Int? {
        guard let fetchedAt else { return nil }
        return max(0, Int(now.timeIntervalSince(fetchedAt) / 60))
    }

    public var ageMinutes: Int? {
        ageMinutes(at: Date())
    }

    public func health(at now: Date = Date()) -> QuotaHealth {
        guard isAvailable else { return .inactive }
        let age = fetchedAt.map { max(0, now.timeIntervalSince($0)) }
        if let age, age >= Self.inactiveThresholdSeconds {
            return .inactive
        }
        if isExpired(at: now) {
            return .ready
        }
        if resetsAt == nil && usedFraction <= 0.001 {
            if let age, age < Self.inactiveThresholdSeconds {
                return .ready
            }
            return .inactive
        }
        if let age, age >= Self.staleThresholdSeconds {
            return .stale
        }
        return .active
    }

    public var health: QuotaHealth {
        health(at: Date())
    }

    public func isStale(at now: Date = Date()) -> Bool {
        guard let fetchedAt else { return false }
        let age = max(0, now.timeIntervalSince(fetchedAt))
        if age >= Self.inactiveThresholdSeconds { return true }
        return age >= Self.staleThresholdSeconds && health(at: now) != .ready
    }

    public var isStale: Bool {
        isStale(at: Date())
    }

    public func staleLabel(at now: Date = Date()) -> String? {
        guard let fetchedAt else { return nil }
        let age = max(0, now.timeIntervalSince(fetchedAt))
        guard age >= Self.inactiveThresholdSeconds
            || (age >= Self.staleThresholdSeconds && health(at: now) != .ready) else {
            return nil
        }
        let ageMins = Int(age / 60)
        if ageMins < 120 { return "\(ageMins)m ago" }
        let hrs = ageMins / 60
        if hrs < 48 { return "\(hrs)h ago" }
        return "\(hrs / 24)d ago"
    }

    public var staleLabel: String? {
        staleLabel(at: Date())
    }

    public func isRelevantForWidget(at now: Date = Date(), providerLastActiveDay: String? = nil) -> Bool {
        let currentHealth = health(at: now)
        guard isAvailable, currentHealth != .inactive else { return false }
        if currentHealth == .ready,
           let dayKey = providerLastActiveDay,
           let daysAgo = Self.daysSinceDayKey(dayKey, relativeTo: now),
           daysAgo > 7 {
            return false
        }
        return true
    }

    public func statusText(at now: Date = Date(), compact: Bool = false) -> String {
        switch health(at: now) {
        case .inactive:
            return compact ? "" : "Inactive"
        case .ready:
            return compact ? "Ready" : "Ready (0%)"
        case .active, .stale:
            return "\(effectiveUsedPercent(at: now))%"
        }
    }

    private static func daysSinceDayKey(_ dayKey: String, relativeTo now: Date) -> Int? {
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        guard let dayDate = calendar.date(from: DateComponents(year: year, month: month, day: day)) else {
            return nil
        }
        let todayStart = calendar.startOfDay(for: now)
        return calendar.dateComponents([.day], from: dayDate, to: todayStart).day
    }
}

public struct SpendDeltaEvent: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let costUSD: Double
    public let tokens: Int64
    public let cacheSavedUSD: Double
    public let turns: Int64
    public let byProvider: [ProviderKind: Double]
    public let byProject: [String: Double]
    public let topProvider: ProviderKind?
    public let topProject: String?
    public let topModel: String?
    public let isPreview: Bool

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        costUSD: Double,
        tokens: Int64 = 0,
        cacheSavedUSD: Double = 0,
        turns: Int64 = 0,
        byProvider: [ProviderKind: Double] = [:],
        byProject: [String: Double] = [:],
        topProvider: ProviderKind? = nil,
        topProject: String? = nil,
        topModel: String? = nil,
        isPreview: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.costUSD = max(0, costUSD)
        self.tokens = max(0, tokens)
        self.cacheSavedUSD = max(0, cacheSavedUSD)
        self.turns = max(0, turns)
        self.byProvider = byProvider
        self.byProject = byProject
        self.topProvider = topProvider ?? byProvider
            .filter { $0.value > 0 }
            .max(by: { a, b in
                if a.value == b.value { return a.key.rawValue > b.key.rawValue }
                return a.value < b.value
            })?.key
        self.topProject = topProject ?? byProject
            .filter { $0.value > 0 && !$0.key.isEmpty }
            .max(by: { a, b in
                if a.value == b.value { return a.key > b.key }
                return a.value < b.value
            })?.key
        self.topModel = topModel
        self.isPreview = isPreview
    }

    /// Smoothly maps spend magnitude (or token volume when $0) into `0.25...1.0`:
    /// `$0.01 -> ~0.35`, `$0.10 -> ~0.67`, `$0.50+ -> 1.0`.
    public var intensity: Double {
        let normalized: Double
        if costUSD > 0 {
            normalized = min(1.0, max(0.0, log10(1.0 + costUSD * 60.0) / log10(31.0)))
        } else if tokens > 0 {
            normalized = min(1.0, max(0.0, log10(1.0 + Double(tokens) / 5_000.0) / log10(101.0)))
        } else {
            normalized = 0.0
        }
        return 0.25 + 0.75 * normalized
    }
}

public struct HourlyBucket: Sendable, Equatable, Hashable, Identifiable {
    public let hour: Int
    public let costUSD: Double
    public let tokens: Int64
    public let turns: Int64

    public init(hour: Int, costUSD: Double = 0, tokens: Int64 = 0, turns: Int64 = 0) {
        self.hour = hour
        self.costUSD = costUSD
        self.tokens = tokens
        self.turns = turns
    }

    public var id: Int { hour }
}

public struct WeekdayBucket: Sendable, Equatable, Hashable, Identifiable {
    public static let shortLabels = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

    /// `0...6` corresponding to Monday...Sunday
    public let weekday: Int
    public let shortLabel: String
    public let costUSD: Double
    public let tokens: Int64
    public let turns: Int64
    public let activeDays: Int
    public let avgDailyCostUSD: Double

    public init(
        weekday: Int,
        shortLabel: String,
        costUSD: Double = 0,
        tokens: Int64 = 0,
        turns: Int64 = 0,
        activeDays: Int = 0,
        avgDailyCostUSD: Double = 0
    ) {
        self.weekday = weekday
        self.shortLabel = shortLabel
        self.costUSD = costUSD
        self.tokens = tokens
        self.turns = turns
        self.activeDays = activeDays
        self.avgDailyCostUSD = avgDailyCostUSD
    }

    public var id: Int { weekday }
}

public struct PeriodDelta: Sendable, Equatable, Hashable {
    public let costChangeRatio: Double?
    public let tokensChangeRatio: Double?
    public let turnsChangeRatio: Double?
    public let sessionsChangeRatio: Double?
    public let previousCostUSD: Double
    public let previousTokens: Int64
    public let previousTurns: Int64
    public let previousSessions: Int

    public init(
        costChangeRatio: Double? = nil,
        tokensChangeRatio: Double? = nil,
        turnsChangeRatio: Double? = nil,
        sessionsChangeRatio: Double? = nil,
        previousCostUSD: Double = 0,
        previousTokens: Int64 = 0,
        previousTurns: Int64 = 0,
        previousSessions: Int = 0
    ) {
        self.costChangeRatio = costChangeRatio
        self.tokensChangeRatio = tokensChangeRatio
        self.turnsChangeRatio = turnsChangeRatio
        self.sessionsChangeRatio = sessionsChangeRatio
        self.previousCostUSD = previousCostUSD
        self.previousTokens = previousTokens
        self.previousTurns = previousTurns
        self.previousSessions = previousSessions
    }

    public static let empty = PeriodDelta()
}

public struct BurnRateSummary: Sendable, Equatable, Hashable {
    public let todayElapsedHours: Double
    public let todayHourlyRateUSD: Double
    public let projectedTodayUSD: Double
    public let avgActiveDayCostUSD: Double
    public let avgCalendarDayCostUSD: Double
    public let projectedMonthlyUSD: Double
    public let peakDayKey: String?
    public let peakDayCostUSD: Double

    public init(
        todayElapsedHours: Double = 0,
        todayHourlyRateUSD: Double = 0,
        projectedTodayUSD: Double = 0,
        avgActiveDayCostUSD: Double = 0,
        avgCalendarDayCostUSD: Double = 0,
        projectedMonthlyUSD: Double = 0,
        peakDayKey: String? = nil,
        peakDayCostUSD: Double = 0
    ) {
        self.todayElapsedHours = todayElapsedHours
        self.todayHourlyRateUSD = todayHourlyRateUSD
        self.projectedTodayUSD = projectedTodayUSD
        self.avgActiveDayCostUSD = avgActiveDayCostUSD
        self.avgCalendarDayCostUSD = avgCalendarDayCostUSD
        self.projectedMonthlyUSD = projectedMonthlyUSD
        self.peakDayKey = peakDayKey
        self.peakDayCostUSD = peakDayCostUSD
    }

    public static let empty = BurnRateSummary()
}

public struct EfficiencySummary: Sendable, Equatable, Hashable {
    public let totalTurns: Int64
    public let costPerTurn: Double
    public let tokensPerTurn: Double
    public let turnsPerSession: Double
    public let costPerSession: Double
    public let costPerMillionTokens: Double
    public let cacheHitRate: Double
    public let effectiveCacheDiscount: Double
    public let grossAPIEquivalentUSD: Double
    public let outputToInputRatio: Double
    public let estimatedCostShare: Double
    public let cacheReadTokens: Int64
    public let cacheCreateTokens: Int64

    public init(
        totalTurns: Int64 = 0,
        costPerTurn: Double = 0,
        tokensPerTurn: Double = 0,
        turnsPerSession: Double = 0,
        costPerSession: Double = 0,
        costPerMillionTokens: Double = 0,
        cacheHitRate: Double = 0,
        effectiveCacheDiscount: Double = 0,
        grossAPIEquivalentUSD: Double = 0,
        outputToInputRatio: Double = 0,
        estimatedCostShare: Double = 0,
        cacheReadTokens: Int64 = 0,
        cacheCreateTokens: Int64 = 0
    ) {
        self.totalTurns = totalTurns
        self.costPerTurn = costPerTurn
        self.tokensPerTurn = tokensPerTurn
        self.turnsPerSession = turnsPerSession
        self.costPerSession = costPerSession
        self.costPerMillionTokens = costPerMillionTokens
        self.cacheHitRate = cacheHitRate
        self.effectiveCacheDiscount = effectiveCacheDiscount
        self.grossAPIEquivalentUSD = grossAPIEquivalentUSD
        self.outputToInputRatio = outputToInputRatio
        self.estimatedCostShare = estimatedCostShare
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreateTokens = cacheCreateTokens
    }

    public static let empty = EfficiencySummary()
}

public struct ProviderSummary: Sendable, Equatable, Hashable, Identifiable {
    public let provider: ProviderKind
    public let costUSD: Double
    public let costShare: Double
    public let tokens: Int64
    public let turns: Int64
    public let sessions: Int
    public let cacheSavedUSD: Double
    public let cacheHitRate: Double
    public let avgCostPerTurn: Double
    public let lastActiveDay: String?

    public init(
        provider: ProviderKind,
        costUSD: Double,
        costShare: Double,
        tokens: Int64,
        turns: Int64,
        sessions: Int,
        cacheSavedUSD: Double,
        cacheHitRate: Double,
        avgCostPerTurn: Double,
        lastActiveDay: String? = nil
    ) {
        self.provider = provider
        self.costUSD = costUSD
        self.costShare = costShare
        self.tokens = tokens
        self.turns = turns
        self.sessions = sessions
        self.cacheSavedUSD = cacheSavedUSD
        self.cacheHitRate = cacheHitRate
        self.avgCostPerTurn = avgCostPerTurn
        self.lastActiveDay = lastActiveDay
    }

    public var id: ProviderKind { provider }
}

public struct AnalyticsSummary: Sendable, Equatable {
    public let hourlyRhythm: [HourlyBucket]
    public let weekdayBreakdown: [WeekdayBucket]
    public let activityCostMatrix: [[Double]]
    public let activityTurnsMatrix: [[Int64]]
    public let peakHour: Int?
    public let peakWeekday: Int?
    public let periodDelta: PeriodDelta
    public let burnRate: BurnRateSummary
    public let efficiency: EfficiencySummary
    public let providerSummaries: [ProviderSummary]
    public let dominantProvider: ProviderKind?

    public init(
        hourlyRhythm: [HourlyBucket],
        weekdayBreakdown: [WeekdayBucket],
        activityCostMatrix: [[Double]],
        activityTurnsMatrix: [[Int64]],
        peakHour: Int?,
        peakWeekday: Int?,
        periodDelta: PeriodDelta,
        burnRate: BurnRateSummary,
        efficiency: EfficiencySummary,
        providerSummaries: [ProviderSummary],
        dominantProvider: ProviderKind?
    ) {
        self.hourlyRhythm = hourlyRhythm
        self.weekdayBreakdown = weekdayBreakdown
        self.activityCostMatrix = activityCostMatrix
        self.activityTurnsMatrix = activityTurnsMatrix
        self.peakHour = peakHour
        self.peakWeekday = peakWeekday
        self.periodDelta = periodDelta
        self.burnRate = burnRate
        self.efficiency = efficiency
        self.providerSummaries = providerSummaries
        self.dominantProvider = dominantProvider
    }

    public static let empty = AnalyticsSummary(
        hourlyRhythm: (0..<24).map { HourlyBucket(hour: $0) },
        weekdayBreakdown: (0..<7).map { WeekdayBucket(weekday: $0, shortLabel: WeekdayBucket.shortLabels[$0]) },
        activityCostMatrix: Array(repeating: Array(repeating: 0.0, count: 24), count: 7),
        activityTurnsMatrix: Array(repeating: Array(repeating: Int64(0), count: 24), count: 7),
        peakHour: nil,
        peakWeekday: nil,
        periodDelta: .empty,
        burnRate: .empty,
        efficiency: .empty,
        providerSummaries: [],
        dominantProvider: nil
    )
}

public struct IngestionStatus: Sendable, Hashable {
    public let isBackfilling: Bool
    public let filesProcessed: Int
    public let filesTotal: Int
    public let claudeFileCount: Int
    public let codexFileCount: Int
    public let agyDBCount: Int
    public let lastDeltaMs: Double?
    public let lastUpdated: Date?

    public init(
        isBackfilling: Bool,
        filesProcessed: Int,
        filesTotal: Int,
        claudeFileCount: Int,
        codexFileCount: Int = 0,
        agyDBCount: Int,
        lastDeltaMs: Double?,
        lastUpdated: Date?
    ) {
        self.isBackfilling = isBackfilling
        self.filesProcessed = filesProcessed
        self.filesTotal = filesTotal
        self.claudeFileCount = claudeFileCount
        self.codexFileCount = codexFileCount
        self.agyDBCount = agyDBCount
        self.lastDeltaMs = lastDeltaMs
        self.lastUpdated = lastUpdated
    }

    public static let idle = IngestionStatus(
        isBackfilling: false,
        filesProcessed: 0,
        filesTotal: 0,
        claudeFileCount: 0,
        codexFileCount: 0,
        agyDBCount: 0,
        lastDeltaMs: nil,
        lastUpdated: nil
    )
}

public struct UsageSnapshot: Sendable {
    public let generatedAt: Date
    public let dailySeries: [DayActivity] // Last 365 days ordered oldest -> newest
    public let today: DayActivity
    public let currentStreakDays: Int
    public let longestStreakDays: Int
    public let projects: [ProjectStat]
    public let models: [ModelStat]
    public let quotas: [QuotaItem]
    public let ingestion: IngestionStatus
    public var analytics: AnalyticsSummary

    public init(
        generatedAt: Date,
        dailySeries: [DayActivity],
        today: DayActivity,
        currentStreakDays: Int,
        longestStreakDays: Int,
        projects: [ProjectStat],
        models: [ModelStat],
        quotas: [QuotaItem],
        ingestion: IngestionStatus,
        analytics: AnalyticsSummary = .empty
    ) {
        self.generatedAt = generatedAt
        self.dailySeries = dailySeries
        self.today = today
        self.currentStreakDays = currentStreakDays
        self.longestStreakDays = longestStreakDays
        self.projects = projects
        self.models = models
        self.quotas = quotas
        self.ingestion = ingestion
        self.analytics = analytics
    }

    public static let empty = UsageSnapshot(
        generatedAt: Date(),
        dailySeries: [],
        today: .empty(day: "", date: Date()),
        currentStreakDays: 0,
        longestStreakDays: 0,
        projects: [],
        models: [],
        quotas: [],
        ingestion: .idle,
        analytics: .empty
    )
}

public enum NumberFormatting {
    public static func splitUSD(_ value: Double) -> (major: String, subCents: String) {
        guard value.isFinite else { return ("$0.00", "") }
        let clamped = max(0, value)
        if clamped >= 100 {
            let formatted = String(format: "%.2f", clamped)
            let parts = formatted.split(separator: ".")
            let intStr = String(parts.first ?? "0")
            let fracStr = parts.count > 1 ? String(parts[1]) : "00"
            if let intVal = Int(intStr), intVal >= 1000 {
                let grouped = intVal.formatted(.number)
                return ("$\(grouped).\(fracStr)", "")
            }
            return ("$\(intStr).\(fracStr)", "")
        }
        let s = String(format: "%.4f", clamped)
        let parts = s.split(separator: ".")
        let intPart = String(parts.first ?? "0")
        let frac = parts.count > 1 ? String(parts[1]) : "0000"
        let cents = String(frac.prefix(2))
        let sub = String(frac.dropFirst(2).prefix(2))
        return ("$\(intPart).\(cents)", intPart.count < 3 ? sub : "")
    }

    public static func compactUSD(_ value: Double) -> String {
        guard value.isFinite else { return "$0.00" }
        let v = max(0, value)
        if v >= 999.5 { return String(format: "$%.1fK", v / 1000) }
        if v >= 100 { return String(format: "$%.0f", v) }
        if v >= 10 { return String(format: "$%.1f", v) }
        return String(format: "$%.2f", v)
    }

    public static func compactTokens(_ count: Int64) -> String {
        let clamped = max(0, count)
        let d = Double(clamped)
        if d >= 999_950_000 { return String(format: "%.2fB", d / 1_000_000_000) }
        if d >= 999_950 { return String(format: "%.1fM", d / 1_000_000) }
        if d >= 1_000 { return String(format: "%.1fK", d / 1_000) }
        return "\(clamped)"
    }
}
