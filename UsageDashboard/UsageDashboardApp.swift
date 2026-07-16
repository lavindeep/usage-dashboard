import AppKit
import Combine
import ServiceManagement
import SwiftUI
import WidgetKit

private let dashboardWindowID = "dashboard"
private let supportedProviders: [ProviderID] = [.claude, .codex]

@MainActor
private enum UsageRuntime {
    static let controller = UsageController()
}

@main
@MainActor
struct UsageDashboardApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let controller: UsageController

    init() {
        controller = UsageRuntime.controller
        controller.start()
    }

    var body: some Scene {
        Window("Usage", id: dashboardWindowID) {
            DashboardWindow(controller: controller)
                .frame(minWidth: 680, minHeight: 520)
        }
        .defaultSize(width: 900, height: 620)
        .windowResizability(.contentMinSize)

        MenuBarExtra("Usage", systemImage: "chart.bar.fill") {
            MenuBarCommands(controller: controller)
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminationStarted = false
    private var stopFinished = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if stopFinished { return .terminateNow }
        guard !terminationStarted else { return .terminateLater }
        terminationStarted = true

        Task { @MainActor in
            await UsageRuntime.controller.stop()
            stopFinished = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct MenuBarCommands: View {
    @Environment(\.openWindow) private var openWindow
    let controller: UsageController

    var body: some View {
        Button("Open Dashboard") {
            openWindow(id: dashboardWindowID)
            NSApp.activate()
        }
        .keyboardShortcut("o")

        Button("Refresh") {
            Task { await controller.refresh() }
        }
        .disabled(controller.isRefreshing)
        .keyboardShortcut("r")

        Divider()

        Button("Quit Usage") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}

private enum AppPage {
    case dashboard
    case settings
}

private enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: Self { self }

    var title: String { rawValue.capitalized }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

private struct DashboardWindow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("appearance") private var appearance: AppAppearance = .system
    @State private var page: AppPage = .dashboard
    let controller: UsageController

    var body: some View {
        ZStack {
            AdaptiveWindowBackground()

            Group {
                switch page {
                case .dashboard:
                    DashboardView(controller: controller) {
                        show(.settings)
                    }
                    .transition(pageTransition)
                case .settings:
                    SettingsView(controller: controller, appearance: $appearance) {
                        show(.dashboard)
                    }
                    .transition(pageTransition)
                }
            }
        }
        .preferredColorScheme(appearance.colorScheme)
        .onAppear { controller.setDashboardVisible(true) }
        .onDisappear { controller.setDashboardVisible(false) }
    }

    private var pageTransition: AnyTransition {
        reduceMotion ? .identity : .opacity.combined(with: .move(edge: .trailing))
    }

    private func show(_ destination: AppPage) {
        if reduceMotion {
            page = destination
        } else {
            withAnimation(.smooth(duration: 0.3)) { page = destination }
        }
    }
}

private struct AdaptiveWindowBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            LinearGradient(
                colors: [
                    Color.accentColor.opacity(colorScheme == .dark ? 0.07 : 0.045),
                    Color.clear,
                    providerColor(.claude).opacity(colorScheme == .dark ? 0.035 : 0.025)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        .ignoresSafeArea()
    }
}

private struct DashboardView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let controller: UsageController
    let openSettings: () -> Void

    private var providers: [ProviderUsage] {
        controller.snapshot.availableProviders.filter { supportedProviders.contains($0.id) }
    }

    private var latestUpdate: Date? {
        guard !providers.isEmpty else { return controller.snapshot.updatedAt }
        return providers.compactMap(\.updatedAt).max()
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header

                    if providers.isEmpty {
                        SetupChecklist(controller: controller)
                            .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
                    } else {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 340, maximum: 520), spacing: 18)],
                            alignment: .leading,
                            spacing: 18
                        ) {
                            ForEach(providers) { provider in
                                if let main = provider.mainLimit,
                                   let remaining = main.displayedRemaining {
                                    ProviderCard(provider: provider, main: main, remaining: remaining)
                                }
                            }
                        }
                        .animation(reduceMotion ? nil : .smooth(duration: 0.62), value: providers)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.top, 26)
                .padding(.bottom, 20)
            }

            Divider().opacity(0.55)
            footer
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Usage")
                    .font(.system(size: 31, weight: .bold, design: .rounded))
                HStack(spacing: 4) {
                    Text("Updated")
                    if let latestUpdate {
                        Text(latestUpdate, style: .relative)
                    } else {
                        Text("time unavailable")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            }

            Spacer()

            Button {
                Task { await controller.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 15, weight: .semibold))
                    .rotationEffect(.degrees(controller.isRefreshing && !reduceMotion ? 360 : 0))
                    .animation(
                        controller.isRefreshing && !reduceMotion
                            ? .linear(duration: 0.85).repeatForever(autoreverses: false)
                            : nil,
                        value: controller.isRefreshing
                    )
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.glass)
            .disabled(controller.isRefreshing)
            .keyboardShortcut("r", modifiers: .command)
            .accessibilityLabel(controller.isRefreshing ? "Refreshing usage" : "Refresh usage")
            .help(controller.isRefreshing ? "Refreshing provider usage" : "Refresh provider usage (Command-R)")
        }
    }

    private var footer: some View {
        HStack {
            Button(action: openSettings) {
                Image(systemName: "gearshape")
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.glass)
            .keyboardShortcut(",", modifiers: .command)
            .accessibilityLabel("Settings")
            .help("Open Settings (Command-,)")

            Spacer()

            Text(providers.count == 1 ? "1 provider connected" : "\(providers.count) providers connected")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }
}

private struct ProviderCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let provider: ProviderUsage
    let main: LimitBucket
    let remaining: Double

    private var color: Color { providerColor(provider.id) }

    private var secondaryLimits: [LimitBucket] {
        let preferences = UsagePreferences.live
        return provider.limits.filter { bucket in
            bucket.id != main.id
                && bucket.displayedRemaining != nil
                && (preferences?.isAppVisible(bucket, provider: provider) ?? true)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                HStack(spacing: 9) {
                    Circle().fill(color).frame(width: 9, height: 9)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(provider.id.displayName)
                            .font(.headline)
                        Text(provider.plan ?? "Plan unavailable")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if provider.staleSince != nil {
                    Label("Stale", systemImage: "clock.badge.exclamationmark")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.secondary.opacity(0.1), in: Capsule())
                        .help("Showing the last successful update")
                }
            }

            HStack(alignment: .lastTextBaseline, spacing: 8) {
                Text(remaining / 100, format: .percent.precision(.fractionLength(0)))
                    .font(.system(size: 48, weight: .bold, design: .rounded))
                    .contentTransition(.numericText(value: remaining))
                    .animation(reduceMotion ? nil : .smooth(duration: 0.62), value: remaining)
                Text("left")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                Text(main.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            UsageBar(
                value: remaining,
                color: color,
                accessibilityName: "\(provider.id.displayName) \(main.name) remaining usage"
            )

            HStack(spacing: 8) {
                Image(systemName: "clock")
                if let reset = main.resetsAt {
                    Text("Resets")
                    Text(reset, style: .relative)
                } else {
                    Text("Reset time unavailable")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)

            if !secondaryLimits.isEmpty {
                Divider().opacity(0.45)
                VStack(spacing: 10) {
                    ForEach(secondaryLimits) { limit in
                        SecondaryLimitRow(limit: limit)
                    }
                }
                .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(22)
        .background(color.opacity(0.055), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(color.opacity(0.24), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct UsageBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: Double
    let color: Color
    let accessibilityName: String

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.09))
                Capsule()
                    .fill(color)
                    .frame(width: proxy.size.width * value / 100)
            }
        }
        .frame(height: 10)
        .animation(reduceMotion ? nil : .smooth(duration: 0.62), value: value)
        .accessibilityElement()
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(Text(value / 100, format: .percent.precision(.fractionLength(0))))
    }
}

private struct SecondaryLimitRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let limit: LimitBucket

    var body: some View {
        VStack(spacing: 5) {
            HStack {
                Text(limit.name)
                    .foregroundStyle(.secondary)
                Spacer()
                if let remaining = limit.displayedRemaining {
                    Text(remaining / 100, format: .percent.precision(.fractionLength(0)))
                        .fontWeight(.semibold)
                        .contentTransition(.numericText(value: remaining))
                        .animation(reduceMotion ? nil : .smooth(duration: 0.62), value: remaining)
                }
            }
            .font(.subheadline)

            if let reset = limit.resetsAt {
                HStack {
                    Spacer()
                    Text("Resets")
                    Text(reset, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}

private struct SetupChecklist: View {
    let controller: UsageController

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Finish setup")
                    .font(.title2.bold())
                Text("Usage appears automatically when a supported local CLI is ready.")
                    .foregroundStyle(.secondary)
            }

            ForEach(supportedProviders) { id in
                SetupProviderRow(provider: usage(for: id), id: id)
            }
        }
        .padding(24)
        .frame(maxWidth: 650, alignment: .leading)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(.primary.opacity(0.1), lineWidth: 1)
        }
    }

    private func usage(for id: ProviderID) -> ProviderUsage? {
        controller.snapshot.providers.first { $0.id == id }
    }
}

private struct SetupProviderRow: View {
    let provider: ProviderUsage?
    let id: ProviderID

    private var presentation: (icon: String, title: String, detail: String) {
        guard let provider else {
            return ("hourglass", "Checking", "Looking for the \(id.displayName) CLI and account.")
        }

        switch provider.status {
        case .missingCLI:
            return ("terminal", "CLI not found", "Install \(id.displayName)'s official CLI to connect.")
        case .signedOut:
            return ("person.crop.circle.badge.exclamationmark", "Signed out", "Sign in with the \(id.displayName) CLI, then refresh.")
        case .unavailable:
            return ("wifi.exclamationmark", "Temporarily unavailable", "The local CLI could not return usage.")
        case .unsupported:
            return ("exclamationmark.triangle", "Usage unsupported", "This CLI account did not expose supported limits.")
        case .ready where provider.mainLimit == nil:
            return ("checkmark.circle", "Connected without usage", "The CLI is ready, but no usable limit was returned.")
        case .ready:
            return ("checkmark.circle.fill", "Ready", "Usage is connected.")
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 13) {
            Image(systemName: presentation.icon)
                .font(.title3)
                .foregroundStyle(providerColor(id))
                .frame(width: 25)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(id.displayName).fontWeight(.semibold)
                    Text("·")
                    Text(presentation.title).foregroundStyle(.secondary)
                }
                Text(presentation.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct SettingsView: View {
    let controller: UsageController
    @Binding var appearance: AppAppearance
    @State private var preferenceRevision = 0
    let goBack: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Button(action: goBack) {
                    Image(systemName: "chevron.left")
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.glass)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Back to dashboard")
                .help("Back to dashboard")

                Text("Settings")
                    .font(.system(size: 27, weight: .bold, design: .rounded))
                Spacer()
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)

            Divider().opacity(0.55)

            Form {
                Section("Appearance") {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(AppAppearance.allCases) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("Widgets") {
                    Picker("Provider Usage", selection: providerWidgetMode) {
                        ForEach(providerWidgetModes) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .id(preferenceRevision)

                    Text("Automatic follows the connected provider with the latest observed usage.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(supportedProviders) { id in
                    ProviderSettingsSection(provider: usage(for: id), id: id)
                }

                CursorSettingsSection(provider: usage(for: .cursor))

                Section("General") {
                    LaunchAtLoginRow()
                }

                Section("Privacy") {
                    Text("Usage runs installed provider CLIs locally and stores only normalized limits and preferences. Usage has no telemetry or backend. Provider CLIs may contact their own providers while fetching account usage.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)
        }
    }

    private func usage(for id: ProviderID) -> ProviderUsage? {
        controller.snapshot.providers.first { $0.id == id }
    }

    private var providerWidgetModes: [ProviderWidgetMode] {
        let connected = controller.snapshot.availableProviders.map(\.id)
        return ProviderWidgetMode.allCases.filter { mode in
            mode == .automatic || mode.providerID.map(connected.contains) == true
        }
    }

    private var providerWidgetMode: Binding<ProviderWidgetMode> {
        Binding(
            get: { UsagePreferences.live?.providerWidgetMode ?? .automatic },
            set: { mode in
                guard UsagePreferences.live?.setProviderWidgetMode(mode) == true else { return }
                preferenceRevision += 1
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetKind.provider)
            }
        )
    }
}

private struct ProviderSettingsSection: View {
    let provider: ProviderUsage?
    let id: ProviderID
    @State private var revision = 0

    private var preferences: UsagePreferences? { UsagePreferences.live }

    private var manageURL: URL {
        switch id {
        case .claude: URL(string: "https://claude.ai/settings/billing")!
        case .codex: URL(string: "https://chatgpt.com/#settings/Subscription")!
        case .cursor: URL(string: "https://www.cursor.com/settings")!
        }
    }

    var body: some View {
        Section(id.displayName) {
            LabeledContent("Status", value: statusText)
            LabeledContent("Plan", value: provider?.plan ?? "Unavailable")

            Link(destination: manageURL) {
                Label("Manage account", systemImage: "arrow.up.right.square")
            }

            ColorPicker("Provider color", selection: colorBinding, supportsOpacity: false)

            Button("Reset Color") {
                preferences?.setColorHex(nil, for: id)
                widgetsChanged()
            }

            if let provider, provider.limits.isEmpty {
                Text("Limit controls appear after a successful usage refresh.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let provider {
                ForEach(provider.limits) { bucket in
                    LimitVisibilityRow(
                        bucket: bucket,
                        provider: provider,
                        changed: widgetsChanged
                    )
                }
            }
        }
        .id("\(id.rawValue)-\(revision)")
    }

    private var statusText: String {
        guard let provider else { return "Checking" }
        switch provider.status {
        case .ready where provider.mainLimit == nil: return "Ready — no usage"
        case .ready: return provider.staleSince == nil ? "Ready" : "Ready — stale"
        case .missingCLI: return "CLI missing"
        case .signedOut: return "Signed out"
        case .unavailable: return "Unavailable"
        case .unsupported: return "Unsupported"
        }
    }

    private var colorBinding: Binding<Color> {
        Binding(
            get: { providerColor(id) },
            set: { color in
                guard let hex = NSColor(color).deviceRGBHex else { return }
                preferences?.setColorHex(hex, for: id)
                widgetsChanged()
            }
        )
    }

    private func widgetsChanged() {
        revision += 1
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetKind.provider)
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetKind.all)
    }
}

private struct LimitVisibilityRow: View {
    let bucket: LimitBucket
    let provider: ProviderUsage
    let changed: () -> Void

    private var preferences: UsagePreferences? { UsagePreferences.live }
    private var isMain: Bool { provider.mainLimit?.id == bucket.id }
    private var widgetVisible: Bool {
        preferences?.isWidgetVisible(bucket, provider: provider) ?? true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(bucket.name)
                    if let remaining = bucket.displayedRemaining {
                        Text(remaining / 100, format: .percent.precision(.fractionLength(0)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Usage unknown")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isMain {
                    Text("Main · Always visible")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if !isMain {
                Toggle("Widget visibility", isOn: widgetBinding)
                if !widgetVisible {
                    Toggle("App visibility", isOn: appBinding)
                        .transition(.opacity)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private var widgetBinding: Binding<Bool> {
        Binding(
            get: { preferences?.isWidgetVisible(bucket, provider: provider) ?? true },
            set: { visible in
                preferences?.setWidgetVisible(visible, bucket: bucket, provider: provider)
                changed()
            }
        )
    }

    private var appBinding: Binding<Bool> {
        Binding(
            get: { preferences?.isAppVisible(bucket, provider: provider) ?? true },
            set: { visible in
                preferences?.setAppVisible(visible, bucket: bucket, provider: provider)
                changed()
            }
        )
    }
}

private struct CursorSettingsSection: View {
    let provider: ProviderUsage?

    var body: some View {
        Section("Cursor") {
            LabeledContent("Status", value: status)
            LabeledContent("Plan", value: provider?.plan ?? "Unavailable")
            Toggle("Individual usage", isOn: .constant(false))
                .disabled(true)
                .foregroundStyle(.secondary)
            Label("Coming Soon", systemImage: "hammer")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var status: String {
        guard let provider else { return "Checking" }
        switch provider.status {
        case .ready: return "Connected"
        case .missingCLI: return "CLI missing"
        case .signedOut: return "Signed out"
        case .unavailable: return "Unavailable"
        case .unsupported: return "Unsupported"
        }
    }
}

@MainActor
private struct LaunchAtLoginRow: View {
    @State private var isEnabled = false
    @State private var needsApproval = false
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Launch at Login", isOn: Binding(get: { isEnabled }, set: update))

            if needsApproval {
                HStack {
                    Text("Approval is required in System Settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Login Items") {
                        SMAppService.openSystemSettingsLoginItems()
                    }
                }
            }

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .onAppear(perform: readStatus)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            readStatus()
        }
    }

    private func update(_ enabled: Bool) {
        errorText = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorText = "Couldn’t update Launch at Login: \(error.localizedDescription)"
        }
        readStatus()
    }

    private func readStatus() {
        let status = SMAppService.mainApp.status
        isEnabled = status == .enabled || status == .requiresApproval
        needsApproval = status == .requiresApproval
    }
}

private func providerColor(_ id: ProviderID) -> Color {
    let hex = UsagePreferences.live?.colorHex(for: id) ?? id.defaultColorHex
    return Color(nsColor: NSColor(deviceRGBHex: hex) ?? .systemGray)
}

private extension NSColor {
    convenience init?(deviceRGBHex: String) {
        guard deviceRGBHex.count == 7, deviceRGBHex.first == "#",
              let value = Int(deviceRGBHex.dropFirst(), radix: 16)
        else { return nil }

        self.init(
            deviceRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }

    var deviceRGBHex: String? {
        guard let rgb = usingColorSpace(.deviceRGB) else { return nil }
        let red = Int((min(1, max(0, rgb.redComponent)) * 255).rounded())
        let green = Int((min(1, max(0, rgb.greenComponent)) * 255).rounded())
        let blue = Int((min(1, max(0, rgb.blueComponent)) * 255).rounded())
        return String(format: "#%02X%02X%02X", red, green, blue)
    }
}
