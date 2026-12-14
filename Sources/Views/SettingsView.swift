import AppKit
import Carbon.HIToolbox
import SwiftUI

public struct SettingsView: View {
    @Bindable var state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @State private var showRebuildConfirm = false
    @State private var folderValidationError: String?

    public init(state: AppState) {
        self.state = state
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { state.launchAtLoginEnabled },
            set: { newValue in
                SoundEngine.shared.play(.click)
                state.setLaunchAtLogin(newValue)
            }
        )
    }

    public var body: some View {
        Form {
            Section("General & Menu Bar") {
                Toggle("Launch Milkit at Login", isOn: launchAtLoginBinding)
                    .help("Automatically start Milkit in the background when you log in to macOS")

                if state.launchAtLoginRequiresApproval || state.launchAtLoginError != nil {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                        Text(state.launchAtLoginError ?? "Approval required in System Settings → General → Login Items.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        if state.launchAtLoginRequiresApproval {
                            Button("Unregister") {
                                SoundEngine.shared.play(.click)
                                state.setLaunchAtLogin(false)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Cancel pending Launch at Login registration")
                        }
                        Button("Login Items…") {
                            state.openLoginItemsSystemSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Open macOS Login Items settings")
                    }
                }

                Toggle("Show Desktop Widget", isOn: $state.showDesktopWidget)
                    .help("Turn off for Menu-Bar-Only mode (keeps background tracking, Menu Bar status, and global hotkey active)")

                Picker("Menu Bar Display", selection: $state.menuBarReadoutMode) {
                    ForEach(MenuBarReadoutMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .help("Choose whether the macOS Menu Bar item displays only the icon or live burn/quota telemetry")

                Picker("Theme", selection: $state.appearanceOverride) {
                    ForEach(AppearanceOverride.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .help("Override system Light or Dark appearance across Widget and Dashboard")

                Toggle("Enable Global Dashboard Hotkey", isOn: $state.globalHotKeyEnabled)
                    .help("Summon the Analytics Dashboard from any app using a system-wide shortcut (no Accessibility permission required)")

                LabeledContent("Dashboard Shortcut") {
                    HStack(spacing: 8) {
                        HotKeyRecorderButton(
                            config: $state.globalHotKeyConfig,
                            isRecording: $state.isRecordingGlobalHotKey,
                            isEnabled: state.globalHotKeyEnabled
                        )
                        if state.globalHotKeyConfig != .defaultConfig {
                            Button("Reset") {
                                SoundEngine.shared.play(.click)
                                state.globalHotKeyConfig = .defaultConfig
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!state.globalHotKeyEnabled)
                            .help("Reset global shortcut back to ⌃⌥T")
                        }
                    }
                }

                if state.globalHotKeyEnabled, let hkErr = state.globalHotKeyRegistrationError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                        Text(hkErr)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Desktop Widget") {
                Picker("Default Metric", selection: $state.heatmapMetric) {
                    ForEach(HeatmapMetric.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .help("Choose the primary metric displayed on the Desktop Widget and 3D Heatmap")

                Picker("Widget Heatmap Span", selection: $state.widgetWeeks) {
                    Text("8 weeks").tag(8)
                    Text("10 weeks").tag(10)
                    Text("12 weeks").tag(12)
                    Text("14 weeks").tag(14)
                    Text("16 weeks").tag(16)
                }
                .help("Number of weeks rendered on the Desktop Widget (8–10w fills the skyline tightly)")

                LabeledContent("Widget Size") {
                    HStack(spacing: 8) {
                        ForEach(WidgetSizePreset.allCases) { preset in
                            Button(preset.rawValue) {
                                SoundEngine.shared.play(.click)
                                state.onApplyWidgetSizePreset?(preset)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(state.widgetLockPosition || !state.showDesktopWidget)
                            .help("Resize widget to \(Int(preset.dimensions.width))×\(Int(preset.dimensions.height)) pt (or drag bottom-right corner freely)")
                        }
                    }
                }

                Toggle("Float Widget on Top of Windows", isOn: $state.floatOnTop)
                    .disabled(!state.showDesktopWidget)
                    .help("Keep the Desktop Widget floating above application windows")

                Toggle("Lock Widget Position & Size", isOn: $state.widgetLockPosition)
                    .disabled(!state.showDesktopWidget)
                    .help("Prevent accidental moving or resizing of the Desktop Widget")
            }

            Section("Subscriptions & ROI (Milking Multiplier)") {
                ProviderSubscriptionPlanRow(
                    provider: .claude,
                    accent: CoralPalette.claudeAccent(for: colorScheme),
                    presets: [0, 20, 100, 200],
                    monthlyUSD: Binding(
                        get: { state.subscriptionPlans.claudeMonthlyUSD },
                        set: { state.subscriptionPlans.claudeMonthlyUSD = $0 }
                    )
                )

                ProviderSubscriptionPlanRow(
                    provider: .codex,
                    accent: CoralPalette.codexAccent(for: colorScheme),
                    presets: [0, 20, 200],
                    monthlyUSD: Binding(
                        get: { state.subscriptionPlans.codexMonthlyUSD },
                        set: { state.subscriptionPlans.codexMonthlyUSD = $0 }
                    )
                )

                ProviderSubscriptionPlanRow(
                    provider: .antigravity,
                    accent: CoralPalette.agyAccent(for: colorScheme),
                    presets: [0, 20, 250],
                    monthlyUSD: Binding(
                        get: { state.subscriptionPlans.antigravityMonthlyUSD },
                        set: { state.subscriptionPlans.antigravityMonthlyUSD = $0 }
                    )
                )

                HStack(spacing: 8) {
                    let totalMonthly = state.subscriptionPlans.totalMonthlyUSD()
                    Text(
                        totalMonthly > 0.0001
                            ? "Total configured spend: \(NumberFormatting.compactUSD(totalMonthly))/mo"
                            : "Optional: enter your monthly plan costs to compute real API ROI in Dashboard & Insights."
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if state.subscriptionPlans.hasAnyConfiguredPlan(),
                       let mult = state.unfiltered30dSubscriptionROI.roiMultiplier {
                        Text("30D: \(NumberFormatting.formatMultiplier(mult))")
                            .font(AppTypography.monoCaption(11))
                            .foregroundStyle(CoralPalette.primaryAccent(for: colorScheme))
                            .monospacedDigit()
                    }
                }
            }

            Section("Sound Effects") {
                Toggle("Play Tactile UI Sounds", isOn: $state.soundEffectsEnabled)
                    .help("Play subtle glass/marimba sounds on click, hover, 2D/3D morph, and live token arrivals")

                HStack(spacing: 8) {
                    let volumePercent = Int((state.soundVolume * 100).rounded())
                    Text("Volume")
                    Slider(value: $state.soundVolume, in: 0.05...1.0)
                        .disabled(!state.soundEffectsEnabled)
                        .help("Adjust UI sound effect volume")
                        .accessibilityLabel("Sound volume")
                        .accessibilityValue("\(volumePercent) percent")
                    Text("\(volumePercent)%")
                        .font(AppTypography.monoCaption(11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .frame(width: 36, alignment: .trailing)
                    Button("Test") {
                        SoundEngine.shared.play(.morph3D, bypassRateLimit: true, ignoreMute: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Preview the 3D morph chime")
                    Button("Preview Spend") {
                        state.triggerSpendPreview()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Trigger a sample spend animation and chime on the desktop widget")
                }
            }

            Section("Data Sources & Index") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Extra Watch / Data Folders")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Button("Add Folder…") {
                            chooseCustomFolder()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Add an archive or secondary folder containing Claude Code, Codex CLI, or Antigravity logs (read-only)")
                    }

                    if state.customDataDirectories.isEmpty {
                        Text("Tracking standard ~/.claude, ~/.codex, ~/.gemini/antigravity, and ~/AntigravityProfiles paths.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.customDataDirectories, id: \.self) { dirPath in
                            HStack(spacing: 8) {
                                Image(systemName: "folder")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Text(abbreviateHome(dirPath))
                                    .font(AppTypography.monoCaption(11))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Button {
                                    SoundEngine.shared.play(.click)
                                    state.removeCustomDataDirectory(dirPath)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Stop watching this custom folder")
                                .accessibilityLabel("Remove custom folder \(abbreviateHome(dirPath))")
                            }
                        }
                    }

                    if let folderValidationError {
                        Text(folderValidationError)
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                    }
                }

                LabeledContent("Pricing Catalog") {
                    let overrideCount = state.activePricingOverrideCount
                    HStack(spacing: 8) {
                        Text(
                            overrideCount > 0
                                ? "\(overrideCount) custom override\(overrideCount == 1 ? "" : "s") active"
                                : "Built-in offline catalog"
                        )
                        .font(AppTypography.monoCaption(11))
                        .foregroundStyle(overrideCount > 0 ? CoralPalette.cacheAccent(for: colorScheme) : .secondary)

                        Button("App Support…") {
                            revealAppSupportDirectory()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Open ~/Library/Application Support/Milkit (place optional pricing_overrides.json here)")
                    }
                }

                LabeledContent("In-App Shortcuts", value: "⌘1–4 · ⌘D · ⌘⌥D · ⌘R · ⌘,")

                HStack(spacing: 12) {
                    Button("Refresh Local Sources") {
                        SoundEngine.shared.play(.click)
                        state.refreshNow()
                    }
                    .help("Scan for newly written logs, newly installed tools, and pricing_overrides.json changes")

                    Spacer()

                    Button("Rebuild SQLite Index", role: .destructive) {
                        showRebuildConfirm = true
                    }
                    .help("Clear local rollup cache and re-index all session logs from scratch")
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 640)
        .preferredColorScheme(state.preferredColorScheme)
        .onAppear {
            state.refreshLaunchAtLoginStatus()
            state.refreshActivePricingOverrideCount()
        }
        .confirmationDialog(
            "Rebuild Local SQLite Index?",
            isPresented: $showRebuildConfirm,
            titleVisibility: .visible
        ) {
            Button("Rebuild Index", role: .destructive) {
                state.rebuildIndex()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears the cached rollup database and re-parses all local Claude Code, Codex CLI, and Antigravity logs from scratch.")
        }
    }

    private func abbreviateHome(_ path: String) -> String {
        let homePrefix = state.homeDirectoryPath
        guard !homePrefix.isEmpty, path.hasPrefix(homePrefix) else { return path }
        let suffix = path.dropFirst(homePrefix.count)
        return suffix.isEmpty ? "~" : "~" + suffix
    }

    private func chooseCustomFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Add Watch Folder"
        panel.message = "Choose a directory containing Claude Code, Codex CLI, or Antigravity session logs (opened strictly read-only)."
        if panel.runModal() == .OK, let url = panel.url {
            if state.addCustomDataDirectory(url) {
                folderValidationError = nil
            } else {
                folderValidationError = "Choose a specific log subfolder rather than your home or system root directory."
            }
        }
    }

    private func revealAppSupportDirectory() {
        let dir = RealHomeResolver.homeDirectory
            .appendingPathComponent("Library/Application Support/Milkit", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        NSWorkspace.shared.open(dir)
    }
}

// MARK: - Per-Provider Monthly Subscription Cost Row

private struct ProviderSubscriptionPlanRow: View {
    let provider: ProviderKind
    let accent: Color
    let presets: [Double]
    @Binding var monthlyUSD: Double

    @State private var textValue: String = ""
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(accent)
                .frame(width: 8, height: 8)
            Text(provider.displayName)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                ForEach(presets, id: \.self) { preset in
                    let isSelected = abs(monthlyUSD - preset) < 0.01
                    Button(preset == 0 ? "Off" : "$\(Int(preset))") {
                        SoundEngine.shared.play(.click)
                        monthlyUSD = preset
                        textValue = Self.formatField(preset)
                        isFieldFocused = false
                    }
                    .buttonStyle(.bordered)
                    .tint(isSelected ? accent : nil)
                    .controlSize(.mini)
                    .help(preset == 0 ? "Mark \(provider.displayName) as unconfigured / $0/mo" : "Set \(provider.displayName) plan to $\(Int(preset))/month")
                }
            }

            HStack(spacing: 4) {
                Text("$")
                    .font(AppTypography.monoCaption(11))
                    .foregroundStyle(.secondary)
                TextField("0", text: $textValue)
                    .textFieldStyle(.roundedBorder)
                    .font(AppTypography.monoCaption(11))
                    .multilineTextAlignment(.trailing)
                    .frame(width: 56)
                    .focused($isFieldFocused)
                    .onSubmit { commitText() }
                    .onChange(of: textValue) { _, newText in
                        guard isFieldFocused else { return }
                        if let parsed = SubscriptionPlanCosts.parseUserAmount(newText),
                           abs(parsed - monthlyUSD) > 0.0001 {
                            monthlyUSD = parsed
                        }
                    }
                    .onChange(of: isFieldFocused) { _, focused in
                        if !focused { commitText() }
                    }
                    .accessibilityLabel("\(provider.displayName) monthly subscription USD")
                Text("/mo")
                    .font(AppTypography.monoCaption(10.5))
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            textValue = Self.formatField(monthlyUSD)
        }
        .onDisappear {
            commitText()
        }
        .onChange(of: monthlyUSD) { _, newValue in
            if !isFieldFocused {
                textValue = Self.formatField(newValue)
            }
        }
    }

    private func commitText() {
        if let parsed = SubscriptionPlanCosts.parseUserAmount(textValue) {
            monthlyUSD = parsed
            textValue = Self.formatField(parsed)
        } else {
            textValue = Self.formatField(monthlyUSD)
        }
    }

    private static func formatField(_ val: Double) -> String {
        guard val.isFinite, val > 0.0001 else { return "0" }
        if abs(val.rounded() - val) < 0.005 {
            return "\(Int(val.rounded()))"
        }
        return String(format: "%.2f", val)
    }
}

// MARK: - Inline Global Shortcut Recorder (Carbon Virtual Key + Modifiers, Zero Accessibility Permission)

@MainActor
private final class LocalKeyMonitorBox {
    nonisolated(unsafe) private var monitor: Any?

    func install(_ handler: @escaping (NSEvent) -> NSEvent?) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: handler)
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

private struct HotKeyRecorderButton: View {
    @Binding var config: GlobalHotKeyConfig
    @Binding var isRecording: Bool
    let isEnabled: Bool

    @State private var monitorBox = LocalKeyMonitorBox()

    var body: some View {
        Button {
            SoundEngine.shared.play(.click)
            if isRecording {
                stopRecording()
            } else {
                startRecording()
            }
        } label: {
            Text(isRecording ? "Press Shortcut… (Esc)" : config.displayString)
                .font(AppTypography.monoCaption(11.5))
                .frame(minWidth: 96)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(!isEnabled)
        .help(isRecording ? "Press a modifier combination (⌘, ⌥, or ⌃ plus a key), or Esc to cancel" : "Click to record a custom global Dashboard shortcut")
        .accessibilityLabel("Global Dashboard shortcut")
        .accessibilityValue(isRecording ? "Recording shortcut" : config.displayString)
        .onChange(of: isEnabled) { _, enabled in
            if !enabled && isRecording {
                stopRecording()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if isRecording {
                stopRecording()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in
            if isRecording {
                stopRecording()
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private func startRecording() {
        monitorBox.stop()
        isRecording = true
        monitorBox.install { event in
            if Int(event.keyCode) == kVK_Escape {
                stopRecording()
                return nil
            }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            var carbonMods: UInt32 = 0
            if flags.contains(.command) { carbonMods |= UInt32(cmdKey) }
            if flags.contains(.option) { carbonMods |= UInt32(optionKey) }
            if flags.contains(.control) { carbonMods |= UInt32(controlKey) }
            if flags.contains(.shift) { carbonMods |= UInt32(shiftKey) }

            let candidate = GlobalHotKeyConfig(keyCode: UInt32(event.keyCode), carbonModifiers: carbonMods)
            if candidate.isValid {
                config = candidate
                SoundEngine.shared.play(.metricPop)
                stopRecording()
            }
            return nil
        }
    }

    private func stopRecording() {
        monitorBox.stop()
        if isRecording {
            isRecording = false
        }
    }
}
