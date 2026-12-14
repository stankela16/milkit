import AppKit
import SwiftUI

/// Fluidly resizable macOS 27 Desktop Widget embedded inside a single `NSGlassEffectView`.
/// Supports free drag-to-resize from the bottom-right corner (340×220 … 720×460), quick size presets,
/// hold-to-drag repositioning, tactile UI sound effects, and an unfiltered `widgetSnapshot`.
public struct DesktopWidgetView: View {
    @Bindable var state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var hoveredDay: DayActivity?
    @State private var isHoveringWidget = false
    @State private var isHoveringHero = false
    @State private var isHoveringExpand = false

    // Tactile Spend-Reaction burst accumulator & finite choreography state (0.0% idle CPU when settled)
    @State private var burstUSD: Double = 0
    @State private var burstTokens: Int64 = 0
    @State private var burstTurns: Int64 = 0
    @State private var burstSessions: Int = 0
    @State private var burstProvider: ProviderKind?
    @State private var burstProject: String?
    @State private var burstIntensity: Double = 0
    @State private var isShowingSpendBurst = false
    @State private var burstTick: Int = 0
    @State private var burstBounceActive = false
    @State private var heroPopActive = false
    @State private var heroGlowOpacity: Double = 0
    @State private var rimPulseOpacity: Double = 0
    @State private var motesStartDate: Date?
    @State private var burstClearTask: Task<Void, Never>?
    @State private var burstBounceTask: Task<Void, Never>?
    @State private var heroPopTask: Task<Void, Never>?
    @State private var rimPulseTask: Task<Void, Never>?
    @State private var motesStopTask: Task<Void, Never>?

    public init(state: AppState) {
        self.state = state
    }

    private var snap: UsageSnapshot { state.widgetSnapshot }

    /// Explicit future quota reset & health-threshold dates so `TimelineView(.explicit)` transitions cleanly at 0% idle CPU.
    private var quotaWakeDates: [Date] {
        let now = Date()
        var dates: [Date] = []
        dates.reserveCapacity(snap.quotas.count * 5)
        for q in snap.quotas {
            if let r = q.resetsAt, r > now {
                dates.append(r.addingTimeInterval(1))
            }
            if let sr = q.secondaryResetsAt, sr > now {
                dates.append(sr.addingTimeInterval(1))
            }
            if let fetched = q.fetchedAt {
                for offset in [3_601.0, 172_801.0, 604_801.0] {
                    let wake = fetched.addingTimeInterval(offset)
                    if wake > now {
                        dates.append(wake)
                    }
                }
            }
        }
        return dates.sorted()
    }

    private func providerAccent(for provider: ProviderKind?) -> Color {
        switch provider {
        case .claude: CoralPalette.claudeAccent(for: colorScheme)
        case .codex: CoralPalette.codexAccent(for: colorScheme)
        case .antigravity: CoralPalette.agyAccent(for: colorScheme)
        case nil: CoralPalette.primaryAccent(for: colorScheme)
        }
    }

    private var activeBurstColor: Color {
        providerAccent(for: burstProvider ?? state.activeSpendReaction?.topProvider)
    }

    private var activeStatusProvider: ProviderKind? {
        if let live = state.lastSpendDelta, !live.isPreview, let provider = live.topProvider {
            return provider
        }
        if let dominant = snap.analytics.dominantProvider {
            return dominant
        }
        let today = snap.today
        let candidates: [(ProviderKind, Double)] = [
            (.claude, today.claudeCostUSD),
            (.codex, today.codexCostUSD),
            (.antigravity, today.agyCostUSD)
        ]
        if let best = candidates.max(by: { $0.1 < $1.1 }), best.1 > 0 {
            return best.0
        }
        return nil
    }

    public var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let isCompact = w < 385
            let isLarge = w >= 500
            let pad: CGFloat = isCompact ? 12 : 16

            ZStack(alignment: .bottomTrailing) {
                VStack(spacing: isCompact ? 4 : 8) {
                    topHeaderRow(isCompact: isCompact, isLarge: isLarge)

                    Coral3DHeatmapView(
                        days: snap.dailySeries,
                        weekCount: state.widgetWeeks,
                        metric: state.heatmapMetric,
                        is3D: state.widgetIs3D,
                        compact: true,
                        spendPulseID: state.activeSpendReaction?.id,
                        spendPulseIntensity: state.activeSpendReaction?.intensity ?? 0,
                        spendPulseColor: providerAccent(for: state.activeSpendReaction?.topProvider ?? burstProvider),
                        onHoverDay: { day in hoveredDay = day },
                        onSelectDay: { day in state.openDashboard(focusing: day) }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .topTrailing) {
                        if isShowingSpendBurst {
                            spendDeltaPill(isCompact: isCompact)
                                .padding(.top, 4)
                                .transition(
                                    reduceMotion
                                        ? .opacity
                                        : .asymmetric(
                                            insertion: .move(edge: .bottom)
                                                .combined(with: .opacity)
                                                .combined(with: .scale(scale: 0.88)),
                                            removal: .move(edge: .top).combined(with: .opacity)
                                        )
                                )
                                .allowsHitTesting(false)
                        }
                    }

                    bottomStatusBar(isCompact: isCompact)
                }
                .padding(pad)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Subtle macOS corner drag-to-resize grip (visible on hover when unlocked)
                if !state.widgetLockPosition {
                    WidgetResizeHandle(isWidgetHovered: isHoveringWidget)
                        .frame(width: 18, height: 18)
                        .padding(6)
                }
            }
            .overlay {
                // Finite 1.2s coral light motes drifting upward on live spend (omitted under Reduce Motion)
                if !reduceMotion {
                    SpendMotesOverlay(
                        startDate: motesStartDate,
                        seed: burstTick,
                        tint: activeBurstColor,
                        intensity: burstIntensity,
                        isCompact: isCompact
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                // Inner 26pt glass rim energy shimmer fading over 1.3s (never touches NSGlassEffectView.layer)
                if rimPulseOpacity > 0.005 {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    activeBurstColor.opacity(rimPulseOpacity * 0.92),
                                    CoralPalette.c300.color.opacity(rimPulseOpacity * 0.65),
                                    CoralPalette.c200.color.opacity(rimPulseOpacity * 0.22),
                                    Color.clear
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.5
                        )
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(
            minWidth: DesktopPanelController.minWidgetSize.width,
            maxWidth: .infinity,
            minHeight: DesktopPanelController.minWidgetSize.height,
            maxHeight: .infinity
        )
        .contentShape(Rectangle())
        .onChange(of: state.lastSpendDelta?.id) { _, _ in
            guard let delta = state.lastSpendDelta else { return }
            triggerSpendReaction(delta)
        }
        .onChange(of: state.lastSpendPreview?.id) { _, _ in
            guard let preview = state.lastSpendPreview else { return }
            triggerSpendReaction(preview)
        }
        .onHover { hovering in
            withAnimation(reduceMotion ? .none : .easeOut(duration: 0.16)) {
                isHoveringWidget = hovering
            }
        }
        .onTapGesture(count: 2) {
            SoundEngine.shared.play(.click)
            state.openDashboard()
        }
        .onDisappear {
            burstClearTask?.cancel()
            burstBounceTask?.cancel()
            heroPopTask?.cancel()
            rimPulseTask?.cancel()
            motesStopTask?.cancel()
            isShowingSpendBurst = false
            burstUSD = 0
            burstTokens = 0
            burstTurns = 0
            burstSessions = 0
            burstProvider = nil
            burstProject = nil
            burstIntensity = 0
            motesStartDate = nil
            rimPulseOpacity = 0
            heroGlowOpacity = 0
            heroPopActive = false
            burstBounceActive = false
        }
        .contextMenu {
            widgetContextMenu
        }
        .preferredColorScheme(state.preferredColorScheme)
    }

    // MARK: - Spend-Reaction Choreography (Finite, 0.0% Idle CPU)

    private func triggerSpendReaction(_ delta: SpendDeltaEvent) {
        let wasShowing = isShowingSpendBurst
        if wasShowing {
            burstUSD += delta.costUSD
            burstTokens += delta.tokens
            burstTurns += max(1, delta.turns)
            burstSessions += 1
            if let provider = delta.topProvider {
                burstProvider = provider
            }
            if let project = delta.topProject, !project.isEmpty {
                burstProject = project
            }
        } else {
            burstUSD = delta.costUSD
            burstTokens = delta.tokens
            burstTurns = max(1, delta.turns)
            burstSessions = 1
            burstProvider = delta.topProvider
            burstProject = delta.topProject
        }
        burstIntensity = delta.intensity
        burstTick &+= 1

        // A. Floating Spend Delta Pill insertion or tactile accumulation bounce
        if !wasShowing {
            withAnimation(reduceMotion ? .easeOut(duration: 0.16) : .snappy(duration: 0.28, extraBounce: 0.12)) {
                isShowingSpendBurst = true
            }
        } else if !reduceMotion {
            burstBounceTask?.cancel()
            withAnimation(.snappy(duration: 0.14, extraBounce: 0.24)) {
                burstBounceActive = true
            }
            burstBounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                withAnimation(.snappy(duration: 0.24)) {
                    burstBounceActive = false
                }
            }
        }

        // Single cancellable quiet timer (~2.6s) to clear pill and reset accumulator
        burstClearTask?.cancel()
        burstClearTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2600))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .smooth(duration: 0.30)) {
                isShowingSpendBurst = false
            }
            try? await Task.sleep(for: .milliseconds(340))
            guard !Task.isCancelled, !isShowingSpendBurst else { return }
            burstUSD = 0
            burstTokens = 0
            burstTurns = 0
            burstSessions = 0
            burstProvider = nil
            burstProject = nil
            burstIntensity = 0
        }

        // B. Hero micro-pop + brief warm coral glow
        heroPopTask?.cancel()
        if !reduceMotion {
            withAnimation(.snappy(duration: 0.16, extraBounce: 0.14)) {
                heroPopActive = true
                heroGlowOpacity = min(1.0, 0.55 + delta.intensity * 0.45)
            }
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                heroGlowOpacity = 0.55
            }
        }
        heroPopTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(170))
            guard !Task.isCancelled else { return }
            if !reduceMotion {
                withAnimation(.snappy(duration: 0.32, extraBounce: 0.06)) {
                    heroPopActive = false
                }
            }
            withAnimation(.easeOut(duration: 1.05)) {
                heroGlowOpacity = 0
            }
        }

        // C1. Inner 26pt glass rim shimmer fading gracefully over ~1.3s
        rimPulseTask?.cancel()
        withAnimation(.easeOut(duration: 0.14)) {
            rimPulseOpacity = min(1.0, 0.52 + delta.intensity * 0.48)
        }
        rimPulseTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 1.15)) {
                rimPulseOpacity = 0
            }
        }

        // C2. Subtle upward coral light motes (finite 1.2s, completely skipped under Reduce Motion)
        motesStopTask?.cancel()
        if !reduceMotion {
            motesStartDate = Date()
            motesStopTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1260))
                guard !Task.isCancelled else { return }
                motesStartDate = nil
            }
        } else {
            motesStartDate = nil
        }
    }

    private func spendDeltaPill(isCompact: Bool) -> some View {
        let tint = activeBurstColor
        let deltaLabel = formattedBurstDeltaText()
        let showProject: Bool = {
            guard !isCompact, let proj = burstProject, !proj.isEmpty else { return false }
            return proj.lowercased() != "general"
        }()

        let highContrast = colorSchemeContrast == .increased
        return HStack(spacing: 4) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)

            Text(deltaLabel)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .contentTransition(.numericText(value: burstNumericTransitionValue))
                .animation(reduceMotion ? .none : .snappy(duration: 0.22), value: burstTick)

            if showProject, let proj = burstProject {
                Text("·")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(proj)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 112, alignment: .leading)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background {
            Capsule()
                .fill(
                    colorScheme == .dark
                        ? Color(red: 0.14, green: 0.11, blue: 0.11).opacity(highContrast ? 0.96 : 0.84)
                        : Color.white.opacity(highContrast ? 0.98 : 0.90)
                )
                .overlay(
                    Capsule()
                        .fill(tint.opacity(colorScheme == .dark ? 0.18 : 0.10))
                )
        }
        .overlay {
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            tint.opacity(highContrast ? 0.95 : 0.78),
                            CoralPalette.c300.color.opacity(highContrast ? 0.75 : 0.45)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: highContrast ? 1.25 : 1
                )
        }
        .shadow(
            color: tint.opacity(colorScheme == .dark ? 0.32 : 0.16),
            radius: 6,
            x: 0,
            y: 2
        )
        .scaleEffect(burstBounceActive && !reduceMotion ? 1.07 : 1.0, anchor: .trailing)
    }

    private var burstNumericTransitionValue: Double {
        switch state.heatmapMetric {
        case .usd: burstUSD
        case .tokens: Double(burstTokens)
        case .sessions: Double(burstTurns)
        }
    }

    private func formattedDeltaUSD(_ value: Double) -> String {
        let v = max(0, value)
        if v >= 100 { return String(format: "+$%.1f", v) }
        if v >= 0.01 { return String(format: "+$%.2f", v) }
        if v >= 0.001 { return String(format: "+$%.3f", v) }
        if v > 0 { return String(format: "+$%.4f", v) }
        return "+$0.00"
    }

    private func formattedBurstDeltaText() -> String {
        switch state.heatmapMetric {
        case .usd:
            if burstUSD > 0 {
                return formattedDeltaUSD(burstUSD)
            }
            if burstTokens > 0 {
                return "+\(NumberFormatting.compactTokens(burstTokens))"
            }
            return "+$0.00"
        case .tokens:
            if burstTokens > 0 {
                return "+\(NumberFormatting.compactTokens(burstTokens))"
            }
            if burstUSD > 0 {
                return formattedDeltaUSD(burstUSD)
            }
            return "+1 turn"
        case .sessions:
            let turns = max(1, Int(burstTurns))
            if burstTurns > 0 {
                return "+\(turns) \(turns == 1 ? "turn" : "turns")"
            }
            return burstUSD > 0 ? formattedDeltaUSD(burstUSD) : "+1 turn"
        }
    }

    // MARK: - Header Row (Hero Metric + Streak + 2D|3D Pill + Drag Handle + Open Dashboard)

    private func topHeaderRow(isCompact: Bool, isLarge: Bool) -> some View {
        let heroSize: CGFloat = isLarge ? 24 : (isCompact ? 18 : 20)

        return HStack(alignment: .center, spacing: isCompact ? 4 : 8) {
            // Left: Live dot + clickable metric hero readout
            Button {
                SoundEngine.shared.play(.metricPop)
                withAnimation(reduceMotion ? .none : .snappy(duration: 0.25)) {
                    state.cycleMetric()
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    ZStack {
                        if !reduceMotion {
                            Circle()
                                .stroke(activeBurstColor, lineWidth: 1.4)
                                .frame(width: 7, height: 7)
                                .keyframeAnimator(initialValue: DotRippleValues(), trigger: burstTick) { content, value in
                                    content
                                        .scaleEffect(value.scale)
                                        .opacity(value.opacity)
                                } keyframes: { _ in
                                    KeyframeTrack(\.scale) {
                                        MoveKeyframe(1.0)
                                        CubicKeyframe(3.2, duration: 0.88)
                                    }
                                    KeyframeTrack(\.opacity) {
                                        MoveKeyframe(0.85)
                                        CubicKeyframe(0.38, duration: 0.36)
                                        CubicKeyframe(0.0, duration: 0.52)
                                    }
                                }
                                .allowsHitTesting(false)
                        }

                        Image(systemName: "circle.fill")
                            .font(.system(size: 7))
                            .foregroundStyle(isShowingSpendBurst ? activeBurstColor : CoralPalette.primaryAccent(for: colorScheme))
                            .symbolEffect(.pulse, value: state.livePulseCount)
                            .symbolEffectsRemoved(reduceMotion)
                    }
                    .frame(width: 8, height: 8)
                    .offset(y: -2)

                    heroMetricValue(fontSize: heroSize)
                        .scaleEffect(heroPopActive && !reduceMotion ? 1.035 : 1.0, anchor: .leading)
                        .shadow(
                            color: activeBurstColor.opacity(heroGlowOpacity * (colorScheme == .dark ? 0.58 : 0.34)),
                            radius: heroGlowOpacity > 0.01 ? 8 : 0,
                            x: 0,
                            y: 0
                        )

                    if !isCompact {
                        Text(todayBadgeLabel)
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(
                                Color.primary.opacity(isHoveringHero ? 0.13 : 0.07),
                                in: Capsule()
                            )
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringHero = $0 }
            .help("Click to cycle metric (USD / Tokens / Sessions)")
            .accessibilityLabel("Today's usage")
            .accessibilityValue(heroAccessibilityValue)
            .accessibilityHint("Click to switch between USD, Tokens, and Sessions")

            Spacer(minLength: 4)

            // Streak pill
            if snap.currentStreakDays > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "flame.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(CoralPalette.primaryAccent(for: colorScheme))
                    Text("\(snap.currentStreakDays)d")
                        .font(AppTypography.monoCaption(11))
                        .monospacedDigit()
                        .foregroundStyle(.primary.opacity(0.9))
                }
                .padding(.horizontal, isCompact ? 6 : 8)
                .padding(.vertical, 4)
                .background(CoralPalette.primaryAccent(for: colorScheme).opacity(0.14), in: Capsule())
                .fixedSize(horizontal: true, vertical: false)
                .help("Active streak: \(snap.currentStreakDays) days (best: \(snap.longestStreakDays)d)")
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Active streak: \(snap.currentStreakDays) days")
            }

            // Native compact 2D | 3D switcher pill + drag handle + expand action
            HStack(spacing: 4) {
                HStack(spacing: 2) {
                    perspectiveButton("2D", active: !state.widgetIs3D) {
                        withAnimation(reduceMotion ? .none : .snappy(duration: 0.2)) {
                            state.widgetIs3D = false
                        }
                    }
                    perspectiveButton("3D", active: state.widgetIs3D) {
                        withAnimation(reduceMotion ? .none : .snappy(duration: 0.2)) {
                            state.widgetIs3D = true
                        }
                    }
                }
                .padding(2)
                .background(Color.primary.opacity(0.08), in: Capsule())

                // Hold & drag handle to reposition the widget anywhere on screen (hidden when locked)
                if !state.widgetLockPosition {
                    WidgetDragHandle(isWidgetHovered: isHoveringWidget)
                        .frame(width: 24, height: 24)
                }

                // Expand to Dashboard button
                Button {
                    SoundEngine.shared.play(.click)
                    state.openDashboard()
                } label: {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary.opacity(isHoveringExpand ? 1.0 : (isHoveringWidget ? 0.90 : 0.65)))
                        .frame(width: 24, height: 24)
                        .background(
                            Color.primary.opacity(isHoveringExpand ? 0.18 : (isHoveringWidget ? 0.12 : 0.06)),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .onHover { isHoveringExpand = $0 }
                .help("Open Analytics Dashboard (⌃⌥T)")
                .accessibilityLabel("Open Dashboard")
            }
        }
    }

    @ViewBuilder
    private func heroMetricValue(fontSize: CGFloat) -> some View {
        let today = snap.today
        switch state.heatmapMetric {
        case .usd:
            let parts = NumberFormatting.splitUSD(today.costUSD)
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(parts.major)
                    .font(AppTypography.heroNumber(fontSize))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(.numericText(value: today.costUSD))
                    .animation(reduceMotion ? .none : .snappy(duration: 0.3), value: today.costUSD)
                if !parts.subCents.isEmpty {
                    Text(parts.subCents)
                        .font(AppTypography.monoCaption(max(10.5, fontSize * 0.54)))
                        .foregroundStyle(.secondary.opacity(0.85))
                        .monospacedDigit()
                        .lineLimit(1)
                        .contentTransition(.numericText(value: today.costUSD))
                        .animation(reduceMotion ? .none : .snappy(duration: 0.3), value: today.costUSD)
                }
            }
        case .tokens:
            Text(NumberFormatting.compactTokens(today.totalTokens))
                .font(AppTypography.heroNumber(fontSize))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .contentTransition(.numericText(value: Double(today.totalTokens)))
                .animation(reduceMotion ? .none : .snappy(duration: 0.3), value: today.totalTokens)
        case .sessions:
            Text("\(today.sessions)")
                .font(AppTypography.heroNumber(fontSize))
                .monospacedDigit()
                .lineLimit(1)
                .contentTransition(.numericText(value: Double(today.sessions)))
                .animation(reduceMotion ? .none : .snappy(duration: 0.3), value: today.sessions)
        }
    }

    private var heroAccessibilityValue: String {
        let today = snap.today
        switch state.heatmapMetric {
        case .usd:
            return String(format: "$%.2f API equivalent today", today.costUSD)
        case .tokens:
            return "\(NumberFormatting.compactTokens(today.totalTokens)) tokens today"
        case .sessions:
            return "\(today.sessions) sessions today"
        }
    }

    private var todayBadgeLabel: String {
        switch state.heatmapMetric {
        case .usd: "TODAY · USD"
        case .tokens: "TODAY · TOK"
        case .sessions: "TODAY · SESS"
        }
    }

    private func perspectiveButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(active ? Color.white : .secondary)
                .frame(minWidth: 26, minHeight: 18)
                .padding(.horizontal, 4)
                .background(
                    active ? CoralPalette.prominentButtonFill(for: colorScheme) : Color.clear,
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Switch heatmap to \(title) view")
        .accessibilityLabel("\(title) view")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: - Bottom Bar (Hover Day Inspector OR Compact Honest Quotas)

    private func bottomStatusBar(isCompact: Bool) -> some View {
        HStack(spacing: 8) {
            if let day = hoveredDay {
                HStack(spacing: 4) {
                    Circle()
                        .fill(CoralPalette.primaryAccent(for: colorScheme))
                        .frame(width: 6, height: 6)
                    Text(shortDate(day.date))
                        .font(.system(size: 11, weight: .semibold))
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text(NumberFormatting.compactUSD(day.costUSD))
                        .font(AppTypography.monoCaption(11))
                        .monospacedDigit()
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text("\(NumberFormatting.compactTokens(day.totalTokens)) tok")
                        .font(AppTypography.monoCaption(11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    if !isCompact && !day.topProject.isEmpty {
                        Text("·")
                            .foregroundStyle(.secondary)
                        Text(day.topProject)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            } else if snap.ingestion.isBackfilling {
                let ing = snap.ingestion
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Indexing local logs (\(ing.filesProcessed)/\(ing.filesTotal))…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            } else {
                TimelineView(.explicit(quotaWakeDates)) { timeline in
                    compactQuotaStrip(at: max(timeline.date, Date()), isCompact: isCompact)
                }
                Spacer(minLength: 4)
                Text("\(state.widgetWeeks)w")
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.trailing, state.widgetLockPosition ? 0 : 12)
            }
        }
        .frame(height: 18)
    }

    @ViewBuilder
    private func compactQuotaStrip(at now: Date, isCompact: Bool) -> some View {
        let relevantQuotas = state.relevantWidgetQuotas(at: now)

        if !relevantQuotas.isEmpty {
            let hideStale = isCompact && relevantQuotas.count > 1
            HStack(spacing: isCompact ? 8 : 12) {
                ForEach(relevantQuotas) { quota in
                    quotaInlineBadge(
                        quota,
                        tint: providerAccent(for: quota.provider),
                        at: now,
                        hideStale: hideStale
                    )
                }
            }
            .lineLimit(1)
        } else {
            liveProviderContextStrip(isCompact: isCompact)
        }
    }

    private func liveProviderContextStrip(isCompact: Bool) -> some View {
        let provider = activeStatusProvider
        let tint = providerAccent(for: provider)
        let activeProj: String? = {
            guard let proj = state.lastActiveProject, !proj.isEmpty, proj.lowercased() != "general" else {
                return nil
            }
            return proj
        }()
        let cacheHitRate = snap.analytics.efficiency.cacheHitRate
        let cachePct = Int((cacheHitRate * 100).rounded())
        let total30d = snap.dailySeries.suffix(30).reduce(0.0) { $0 + $1.costUSD }

        let primaryDetail: String
        let secondaryDetail: String?
        if let activeProj {
            primaryDetail = activeProj
            if !isCompact {
                if cacheHitRate > 0.05 {
                    secondaryDetail = "\(cachePct)% cache"
                } else if total30d > 0 {
                    secondaryDetail = "30d \(NumberFormatting.compactUSD(total30d))"
                } else {
                    secondaryDetail = nil
                }
            } else {
                secondaryDetail = nil
            }
        } else if snap.today.totalTokens > 0 {
            primaryDetail = "\(NumberFormatting.compactTokens(snap.today.totalTokens)) today"
            secondaryDetail = (!isCompact && cacheHitRate > 0.05) ? "\(cachePct)% cache" : nil
        } else {
            primaryDetail = "30d \(NumberFormatting.compactUSD(total30d))"
            secondaryDetail = nil
        }

        let providerTitle = provider?.shortName ?? "Local"

        return HStack(spacing: 4) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)
            Text(providerTitle)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.88))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Text("·")
                .foregroundStyle(.secondary)
            Text(primaryDetail)
                .font(activeProj != nil ? .system(size: 10.5, weight: .medium) : AppTypography.monoCaption(10.5))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.tail)
            if let secondaryDetail {
                Text("·")
                    .foregroundStyle(.secondary)
                Text(secondaryDetail)
                    .font(AppTypography.monoCaption(10))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(providerTitle), \(primaryDetail)\(secondaryDetail.map { ", \($0)" } ?? "")")
    }

    private func quotaInlineBadge(_ q: QuotaItem, tint: Color, at now: Date, hideStale: Bool) -> some View {
        let health = q.health(at: now)
        let pct = q.effectiveUsedPercent(at: now)
        let stale = hideStale ? nil : q.staleLabel(at: now)

        return HStack(spacing: 4) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)
            Text(q.label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if health == .ready {
                Text(q.statusText(at: now, compact: true))
                    .font(AppTypography.monoCaption(10.5))
                    .foregroundStyle(CoralPalette.cacheAccent(for: colorScheme))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Text("\(pct)%")
                    .font(AppTypography.monoCaption(10.5))
                    .foregroundStyle(.primary.opacity(0.9))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if let stale {
                    Text(stale)
                        .font(AppTypography.monoCaption(10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(q.label): \(health == .ready ? "Ready, 0 percent used" : "\(pct) percent used")")
    }

    // MARK: - Context Menu

    @ViewBuilder
    private var widgetContextMenu: some View {
        Button("Open Analytics Dashboard") {
            SoundEngine.shared.play(.click)
            state.openDashboard()
        }
        Divider()
        Menu("Widget Size") {
            ForEach(WidgetSizePreset.allCases) { preset in
                Button("\(preset.rawValue) (\(Int(preset.dimensions.width))×\(Int(preset.dimensions.height)))") {
                    SoundEngine.shared.play(.click)
                    state.onApplyWidgetSizePreset?(preset)
                }
                .disabled(state.widgetLockPosition)
            }
        }
        Menu("Heatmap Span") {
            ForEach([8, 10, 12, 14, 16], id: \.self) { weeks in
                Button {
                    SoundEngine.shared.play(.click)
                    state.widgetWeeks = weeks
                } label: {
                    if state.widgetWeeks == weeks {
                        Label("\(weeks) weeks", systemImage: "checkmark")
                    } else {
                        Text("\(weeks) weeks")
                    }
                }
            }
        }
        Menu("Heatmap Metric") {
            ForEach(HeatmapMetric.allCases) { m in
                Button {
                    SoundEngine.shared.play(.metricPop)
                    state.heatmapMetric = m
                } label: {
                    if state.heatmapMetric == m {
                        Label(m.rawValue, systemImage: "checkmark")
                    } else {
                        Text(m.rawValue)
                    }
                }
            }
        }
        Button(state.widgetIs3D ? "Switch to 2D Flat Grid" : "Switch to 3D Isometric") {
            withAnimation(reduceMotion ? .none : .snappy(duration: 0.2)) {
                state.widgetIs3D.toggle()
            }
        }
        Divider()
        Toggle("Float on Top", isOn: $state.floatOnTop)
        Toggle("Lock Position & Size", isOn: $state.widgetLockPosition)
        Toggle("Sound Effects", isOn: $state.soundEffectsEnabled)
        Button("Hide Desktop Widget") {
            SoundEngine.shared.play(.click)
            state.showDesktopWidget = false
        }
        Menu("Appearance") {
            ForEach(AppearanceOverride.allCases) { mode in
                Button {
                    SoundEngine.shared.play(.click)
                    state.appearanceOverride = mode
                } label: {
                    if state.appearanceOverride == mode {
                        Label(mode.rawValue, systemImage: "checkmark")
                    } else {
                        Text(mode.rawValue)
                    }
                }
            }
        }
        Divider()
        Button("Refresh Local Sources") {
            SoundEngine.shared.play(.click)
            state.refreshNow()
        }
        Button("Settings…") {
            SoundEngine.shared.play(.click)
            state.onOpenSettings?()
        }
        Divider()
        Button("Quit Milkit") {
            NSApp.terminate(nil)
        }
    }

    private func shortDate(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day())
    }
}

// MARK: - Spend-Reaction Visual Effects (Finite, Zero Idle CPU)

private struct DotRippleValues: Sendable {
    var scale: CGFloat = 1.0
    var opacity: Double = 0.0
}

/// Finite 1.2s coral light motes drifting gently upward from the hero/top-left region on spend events.
/// Auto-pauses `TimelineView` when `startDate == nil` for strict 0.0% idle CPU.
private struct SpendMotesOverlay: View {
    let startDate: Date?
    let seed: Int
    let tint: Color
    let intensity: Double
    let isCompact: Bool

    private static let duration: Double = 1.2

    var body: some View {
        let isAnimatingMotes = startDate != nil
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isAnimatingMotes)) { timeline in
            Canvas(opaque: false, rendersAsynchronously: false) { context, size in
                guard let startDate else { return }
                let elapsed = timeline.date.timeIntervalSince(startDate)
                guard elapsed >= 0, elapsed < Self.duration else { return }
                let progress = elapsed / Self.duration
                let count = isCompact ? 5 : 6
                let originMinX: CGFloat = isCompact ? 20 : 26
                let originSpanX: CGFloat = min(size.width * 0.36, isCompact ? 76 : 104)
                let originY: CGFloat = isCompact ? 42 : 50

                for i in 0..<count {
                    let h1 = sin(Double((seed &* 31) &+ (i &* 17) &+ 7) * 12.9898) * 43758.5453
                    let r1 = h1 - floor(h1)
                    let h2 = sin(Double((seed &* 47) &+ (i &* 29) &+ 13) * 78.233) * 43758.5453
                    let r2 = h2 - floor(h2)
                    let h3 = sin(Double((seed &* 19) &+ (i &* 41) &+ 3) * 39.425) * 43758.5453
                    let r3 = h3 - floor(h3)

                    let delay = Double(i) * 0.045
                    let localP = max(0, min(1, (progress - delay) / max(0.25, 1.0 - delay)))
                    guard localP > 0 && localP < 1 else { continue }

                    let easeOut = 1.0 - pow(1.0 - localP, 2.4)
                    let rise = CGFloat(easeOut * (14.0 + r1 * 12.0))
                    let sway = CGFloat(sin(localP * .pi * 1.8 + r2 * .pi * 2.0) * (2.5 + r3 * 3.0))

                    let x = originMinX + CGFloat(r1) * originSpanX + sway
                    let y = originY + CGFloat(r2 * 8.0) - rise

                    guard x >= 14, x <= size.width - 14, y >= 14, y <= size.height - 14 else { continue }

                    let fadeIn = min(1.0, localP / 0.16)
                    let fadeOut = pow(1.0 - localP, 1.65)
                    let alpha = fadeIn * fadeOut * (0.48 + 0.34 * max(0.25, intensity))
                    guard alpha > 0.01 else { continue }

                    let radius = CGFloat(1.35 + r3 * 1.2) * CGFloat(1.0 - localP * 0.25)
                    let rect = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                    let moteColor = (i % 2 == 0) ? tint : CoralPalette.c300.color

                    let haloRect = rect.insetBy(dx: -radius * 0.9, dy: -radius * 0.9)
                    context.fill(Path(ellipseIn: haloRect), with: .color(moteColor.opacity(alpha * 0.28)))
                    context.fill(Path(ellipseIn: rect), with: .color(moteColor.opacity(alpha)))
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Native AppKit Hold-to-Drag Handle

/// Compact 24×24 circular grip button that initiates a native 120Hz macOS `NSWindow.performDrag(with:)`
/// on first mouse-down (even when the desktop panel is inactive).
private struct WidgetDragHandle: View {
    let isWidgetHovered: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHandleHovered = false
    @State private var isDragging = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.primary.opacity(backgroundOpacity))

            // 3×2 tactile grip dots matching macOS HIG precision
            VStack(spacing: 2.2) {
                ForEach(0..<2, id: \.self) { _ in
                    HStack(spacing: 2.2) {
                        ForEach(0..<3, id: \.self) { _ in
                            Circle()
                                .fill(Color.primary.opacity(dotOpacity))
                                .frame(width: 2.2, height: 2.2)
                        }
                    }
                }
            }

            WindowDragEventCatcher(
                isHovered: $isHandleHovered,
                isDragging: $isDragging
            )
        }
        .scaleEffect(isDragging && !reduceMotion ? 0.92 : 1.0)
        .animation(reduceMotion ? .none : .snappy(duration: 0.15), value: isDragging)
        .animation(reduceMotion ? .none : .easeOut(duration: 0.14), value: isHandleHovered)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Move widget")
        .accessibilityHint("Press and drag to reposition the widget on your desktop")
    }

    private var backgroundOpacity: Double {
        if isDragging { return 0.22 }
        if isHandleHovered { return 0.16 }
        return isWidgetHovered ? 0.10 : 0.06
    }

    private var dotOpacity: Double {
        if isDragging || isHandleHovered { return 0.95 }
        return isWidgetHovered ? 0.80 : 0.55
    }
}

private struct WindowDragEventCatcher: NSViewRepresentable {
    @Binding var isHovered: Bool
    @Binding var isDragging: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(isHovered: $isHovered, isDragging: $isDragging)
    }

    func makeNSView(context: Context) -> DragHandleNSView {
        let view = DragHandleNSView()
        view.toolTip = "Hold and drag to move widget"
        view.onHoverChanged = { [weak coordinator = context.coordinator] hovering in
            coordinator?.setHovered(hovering)
        }
        view.onDragStateChanged = { [weak coordinator = context.coordinator] dragging in
            coordinator?.setDragging(dragging)
        }
        return view
    }

    func updateNSView(_ nsView: DragHandleNSView, context: Context) {
        context.coordinator.isHovered = $isHovered
        context.coordinator.isDragging = $isDragging
    }

    @MainActor
    final class Coordinator {
        var isHovered: Binding<Bool>
        var isDragging: Binding<Bool>

        init(isHovered: Binding<Bool>, isDragging: Binding<Bool>) {
            self.isHovered = isHovered
            self.isDragging = isDragging
        }

        func setHovered(_ value: Bool) { isHovered.wrappedValue = value }
        func setDragging(_ value: Bool) { isDragging.wrappedValue = value }
    }
}

private final class DragHandleNSView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    var onDragStateChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    private var isWindowTopmostAtPointer: Bool {
        guard let window else { return false }
        return NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .cursorUpdate, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.trackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        guard isWindowTopmostAtPointer else { return }
        NSCursor.openHand.set()
    }

    override func mouseEntered(with event: NSEvent) {
        guard isWindowTopmostAtPointer else { return }
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        onDragStateChanged?(true)
        NSCursor.closedHand.push()
        defer {
            NSCursor.pop()
            onDragStateChanged?(false)
        }
        window.performDrag(with: event)
    }
}

// MARK: - Native AppKit Bottom-Right Corner Drag-to-Resize Handle

/// Subtle diagonal corner resize grip that appears on hover and smoothly resizes the borderless
/// `NSPanel` at 120Hz (keeping top-left corner anchored and clamping to `340×220 … 720×460`).
private struct WidgetResizeHandle: View {
    let isWidgetHovered: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHandleHovered = false
    @State private var isResizing = false

    var body: some View {
        ZStack {
            // Subtle macOS corner resize grip marks (visible on hover / resize)
            Canvas { context, size in
                let opacity: Double = isResizing ? 0.85 : (isHandleHovered ? 0.70 : (isWidgetHovered ? 0.34 : 0.0))
                guard opacity > 0.01 else { return }
                let color = Color.primary.opacity(opacity)

                var p1 = Path()
                p1.move(to: CGPoint(x: size.width - 11, y: size.height - 3))
                p1.addLine(to: CGPoint(x: size.width - 3, y: size.height - 11))

                var p2 = Path()
                p2.move(to: CGPoint(x: size.width - 7, y: size.height - 3))
                p2.addLine(to: CGPoint(x: size.width - 3, y: size.height - 7))

                let stroke = StrokeStyle(lineWidth: 1.4, lineCap: .round)
                context.stroke(p1, with: .color(color), style: stroke)
                context.stroke(p2, with: .color(color), style: stroke)
            }

            WindowResizeEventCatcher(
                isHovered: $isHandleHovered,
                isResizing: $isResizing
            )
        }
        .animation(reduceMotion ? .none : .easeOut(duration: 0.14), value: isWidgetHovered)
        .animation(reduceMotion ? .none : .easeOut(duration: 0.12), value: isHandleHovered)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Resize widget")
        .accessibilityHint("Press and drag from bottom-right corner to resize the widget")
    }
}

private struct WindowResizeEventCatcher: NSViewRepresentable {
    @Binding var isHovered: Bool
    @Binding var isResizing: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(isHovered: $isHovered, isResizing: $isResizing)
    }

    func makeNSView(context: Context) -> ResizeHandleNSView {
        let view = ResizeHandleNSView()
        view.toolTip = "Drag corner to resize widget"
        view.onHoverChanged = { [weak coordinator = context.coordinator] hovering in
            coordinator?.isHovered.wrappedValue = hovering
        }
        view.onResizeStateChanged = { [weak coordinator = context.coordinator] resizing in
            coordinator?.isResizing.wrappedValue = resizing
        }
        return view
    }

    func updateNSView(_ nsView: ResizeHandleNSView, context: Context) {
        context.coordinator.isHovered = $isHovered
        context.coordinator.isResizing = $isResizing
    }

    @MainActor
    final class Coordinator {
        var isHovered: Binding<Bool>
        var isResizing: Binding<Bool>

        init(isHovered: Binding<Bool>, isResizing: Binding<Bool>) {
            self.isHovered = isHovered
            self.isResizing = isResizing
        }
    }
}

private final class ResizeHandleNSView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    var onResizeStateChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    private static var resizeCursor: NSCursor {
        if #available(macOS 15.0, *) {
            return NSCursor.frameResize(position: .bottomRight, directions: .all)
        }
        return NSCursor.crosshair
    }

    private var isWindowTopmostAtPointer: Bool {
        guard let window else { return false }
        return NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .cursorUpdate, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.trackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        guard isWindowTopmostAtPointer else { return }
        Self.resizeCursor.set()
    }

    override func mouseEntered(with event: NSEvent) {
        guard isWindowTopmostAtPointer else { return }
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let startMouse = NSEvent.mouseLocation
        let startFrame = window.frame
        let minS = DesktopPanelController.minWidgetSize
        let maxS = DesktopPanelController.maxWidgetSize

        onResizeStateChanged?(true)
        Self.resizeCursor.push()
        defer {
            NSCursor.pop()
            onResizeStateChanged?(false)
        }

        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: .greatestFiniteMagnitude,
            mode: .eventTracking
        ) { nextEvent, stop in
            guard let nextEvent else { return }
            if nextEvent.type == .leftMouseUp {
                stop.pointee = true
                return
            }
            let cur = NSEvent.mouseLocation
            let dx = cur.x - startMouse.x
            let dy = startMouse.y - cur.y // Dragging down increases height in AppKit coordinates
            let newW = min(maxS.width, max(minS.width, (startFrame.width + dx).rounded()))
            let newH = min(maxS.height, max(minS.height, (startFrame.height + dy).rounded()))
            let newFrame = NSRect(
                x: startFrame.origin.x,
                y: startFrame.maxY - newH,
                width: newW,
                height: newH
            )
            window.setFrame(newFrame, display: true)
        }
    }
}
