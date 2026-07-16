import AppIntents
import SwiftUI
import WidgetKit

private struct UsageEntry: TimelineEntry {
    let date: Date
    let snapshot: UsageSnapshot?
    let providerID: ProviderID?
}

private enum WidgetSnapshot {
    static func load() -> UsageSnapshot? {
        UsageStore.live.flatMap { store in try? store.load() }
    }

    static func timeline(
        startingAt date: Date,
        snapshot: UsageSnapshot?,
        providerID: ProviderID?,
        resetDates: [Date]
    ) -> Timeline<UsageEntry> {
        let plan = WidgetTimeline.plan(startingAt: date, resetDates: resetDates)
        var entries = [UsageEntry(date: date, snapshot: snapshot, providerID: providerID)]
        if let boundaryDate = plan.boundaryDate {
            entries.append(UsageEntry(date: boundaryDate, snapshot: snapshot, providerID: providerID))
        }
        return Timeline(entries: entries, policy: .after(plan.refreshDate))
    }

    static func placeholder(at date: Date) -> UsageSnapshot {
        UsageSnapshot(updatedAt: date, providers: [
            ProviderUsage(
                id: .claude,
                plan: "Pro",
                status: .ready,
                limits: [
                    LimitBucket(
                        id: "five-hour",
                        name: "5-hour limit",
                        kind: .fiveHour,
                        remaining: 64,
                        resetsAt: date.addingTimeInterval(72 * 60)
                    )
                ],
                updatedAt: date,
                staleSince: nil
            )
        ])
    }
}

private struct ProviderEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Provider"
    static let defaultQuery = ProviderEntityQuery()

    let id: String

    init(_ providerID: ProviderID) {
        id = providerID.rawValue
    }

    var providerID: ProviderID? { ProviderID(rawValue: id) }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(providerID?.displayName ?? id)")
    }
}

private struct ProviderEntityQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ProviderEntity] {
        identifiers.compactMap(ProviderID.init(rawValue:)).map(ProviderEntity.init)
    }

    func suggestedEntities() async throws -> [ProviderEntity] {
        WidgetPresentation.suggestionIDs(in: WidgetSnapshot.load()).map(ProviderEntity.init)
    }
}

private struct ProviderConfigurationIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Provider Usage"
    static let description = IntentDescription("Choose a connected provider to display.")

    @Parameter(title: "Provider")
    var provider: ProviderEntity?

    init() {}

    init(provider: ProviderEntity) {
        self.provider = provider
    }
}

private struct ProviderTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> UsageEntry {
        UsageEntry(date: .now, snapshot: WidgetSnapshot.placeholder(at: .now), providerID: .claude)
    }

    func snapshot(for configuration: ProviderConfigurationIntent, in context: Context) async -> UsageEntry {
        entry(for: configuration, date: .now)
    }

    func timeline(for configuration: ProviderConfigurationIntent, in context: Context) async -> Timeline<UsageEntry> {
        let date = Date.now
        let snapshot = WidgetSnapshot.load()
        let providerID = configuration.provider?.providerID
        let resetDates = WidgetPresentation.configuredProvider(providerID, in: snapshot)?
            .mainLimit?.resetsAt.map { [$0] } ?? []
        return WidgetSnapshot.timeline(
            startingAt: date,
            snapshot: snapshot,
            providerID: providerID,
            resetDates: resetDates
        )
    }

    func recommendations() -> [AppIntentRecommendation<ProviderConfigurationIntent>] {
        WidgetPresentation.suggestionIDs(in: WidgetSnapshot.load()).map { providerID in
            AppIntentRecommendation(
                intent: ProviderConfigurationIntent(provider: ProviderEntity(providerID)),
                description: providerID.displayName
            )
        }
    }

    private func entry(for configuration: ProviderConfigurationIntent, date: Date) -> UsageEntry {
        UsageEntry(
            date: date,
            snapshot: WidgetSnapshot.load(),
            providerID: configuration.provider?.providerID
        )
    }
}

private struct AllTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> UsageEntry {
        UsageEntry(date: .now, snapshot: WidgetSnapshot.placeholder(at: .now), providerID: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (UsageEntry) -> Void) {
        let date = Date.now
        completion(UsageEntry(date: date, snapshot: WidgetSnapshot.load(), providerID: nil))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<UsageEntry>) -> Void) {
        let date = Date.now
        let snapshot = WidgetSnapshot.load()
        let resetDates = snapshot?.availableProviders.compactMap { $0.mainLimit?.resetsAt } ?? []
        completion(WidgetSnapshot.timeline(
            startingAt: date,
            snapshot: snapshot,
            providerID: nil,
            resetDates: resetDates
        ))
    }
}

private struct ProviderUsageView: View {
    let entry: UsageEntry

    var body: some View {
        Group {
            if let provider = WidgetPresentation.configuredProvider(entry.providerID, in: entry.snapshot),
               let main = provider.mainLimit,
               let remaining = main.displayedRemaining {
                VStack(spacing: 6) {
                    ProviderRing(provider: provider, remaining: remaining, size: 66)
                    PercentageText(remaining: remaining, size: 20)
                    ResetTimeText(reset: main.resetsAt, entryDate: entry.date)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilitySummary(
                    provider: provider,
                    main: main,
                    remaining: remaining,
                    entryDate: entry.date
                ))
            } else {
                QuietSkeleton(ringCount: 1)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

private struct AllUsageView: View {
    let entry: UsageEntry

    var body: some View {
        Group {
            switch WidgetPresentation.layout(in: entry.snapshot) {
            case .skeleton:
                QuietSkeleton(ringCount: 2)
            case .single(let id):
                if let provider = WidgetPresentation.configuredProvider(id, in: entry.snapshot),
                   let main = provider.mainLimit,
                   let remaining = main.displayedRemaining {
                    SingleProviderLayout(
                        provider: provider,
                        main: main,
                        remaining: remaining,
                        entryDate: entry.date
                    )
                } else {
                    QuietSkeleton(ringCount: 2)
                }
            case .multiple(let ids):
                HStack(spacing: 8) {
                    ForEach(ids, id: \.self) { id in
                        if let provider = WidgetPresentation.configuredProvider(id, in: entry.snapshot),
                           let main = provider.mainLimit,
                           let remaining = main.displayedRemaining {
                            MultipleProviderUnit(
                                provider: provider,
                                main: main,
                                remaining: remaining,
                                entryDate: entry.date
                            )
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

private struct SingleProviderLayout: View {
    let provider: ProviderUsage
    let main: LimitBucket
    let remaining: Double
    let entryDate: Date

    var body: some View {
        HStack(spacing: 18) {
            ProviderRing(provider: provider, remaining: remaining, size: 78)
                .frame(maxWidth: .infinity)

            VStack(alignment: .leading, spacing: 3) {
                Text(provider.id.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                PercentageText(remaining: remaining, size: 34)
                Text(main.name)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                ResetTimeText(reset: main.resetsAt, entryDate: entryDate)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary(
            provider: provider,
            main: main,
            remaining: remaining,
            entryDate: entryDate
        ))
    }
}

private struct MultipleProviderUnit: View {
    let provider: ProviderUsage
    let main: LimitBucket
    let remaining: Double
    let entryDate: Date

    var body: some View {
        VStack(spacing: 5) {
            ProviderRing(provider: provider, remaining: remaining, size: 60)
            PercentageText(remaining: remaining, size: 17)
            ResetTimeText(reset: main.resetsAt, entryDate: entryDate)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary(
            provider: provider,
            main: main,
            remaining: remaining,
            entryDate: entryDate
        ))
    }
}

private struct ProviderRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.widgetRenderingMode) private var renderingMode

    let provider: ProviderUsage
    let remaining: Double
    let size: CGFloat

    var body: some View {
        Gauge(value: remaining, in: 0...100) {
            Text("\(provider.id.displayName) remaining")
        }
        .gaugeStyle(.accessoryCircularCapacity)
        .tint(providerTint)
        .labelsHidden()
        .frame(width: size, height: size)
        .contentTransition(.numericText(value: remaining))
        .animation(reduceMotion ? nil : .smooth(duration: 0.62), value: remaining)
        .widgetAccentable()
        .overlay {
            ProviderMark(provider: provider.id)
                .frame(width: size * 0.42, height: size * 0.42)
                .offset(y: -0.5)
        }
        .overlay(alignment: .topTrailing) {
            if provider.staleSince != nil {
                Image(systemName: "clock.fill")
                    .font(.system(size: max(8, size * 0.14), weight: .semibold))
                    .foregroundStyle(.secondary)
                    .offset(x: -size * 0.05, y: size * 0.05)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityValue(Text(remaining / 100, format: .percent.precision(.fractionLength(0))))
    }

    private var providerTint: Color {
        renderingMode == .fullColor ? Color(providerHex: provider.id) : .accentColor
    }
}

private struct ProviderMark: View {
    let provider: ProviderID

    var body: some View {
        Group {
            switch provider {
            case .claude:
                Image("ClaudeMark")
                    .renderingMode(.template)
                    .resizable()
            case .codex:
                Image("CodexMark")
                    .renderingMode(.template)
                    .resizable()
            case .cursor:
                Image(systemName: "cursorarrow")
                    .resizable()
            }
        }
        .scaledToFit()
        .foregroundStyle(.primary)
        .widgetAccentable()
        .accessibilityHidden(true)
    }
}

private struct PercentageText: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let remaining: Double
    let size: CGFloat

    var body: some View {
        Text(remaining / 100, format: .percent.precision(.fractionLength(0)))
            .font(.system(size: size, weight: .bold, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.72)
            .contentTransition(.numericText(value: remaining))
            .animation(reduceMotion ? nil : .smooth(duration: 0.62), value: remaining)
    }
}

private struct ResetTimeText: View {
    let reset: Date?
    let entryDate: Date

    var body: some View {
        HStack(spacing: 3) {
            if let reset {
                if reset > entryDate {
                    Text("Resets")
                    Text(reset, style: .relative)
                } else {
                    Text("Reset reached")
                }
            } else {
                Text("Reset unavailable")
            }
        }
        .font(.system(size: 9))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .accessibilityElement(children: .combine)
    }
}

private func accessibilitySummary(
    provider: ProviderUsage,
    main: LimitBucket,
    remaining: Double,
    entryDate: Date
) -> String {
    var parts = [
        "\(provider.id.displayName) \(main.name)",
        "\(Int(remaining.rounded())) percent remaining"
    ]
    if let reset = main.resetsAt {
        parts.append(reset > entryDate ? "reset scheduled" : "reset reached")
    } else {
        parts.append("reset time unavailable")
    }
    if provider.staleSince != nil {
        parts.append("stale data")
    }
    return parts.joined(separator: ", ")
}

private struct QuietSkeleton: View {
    let ringCount: Int

    var body: some View {
        HStack(spacing: 18) {
            ForEach(0..<ringCount, id: \.self) { _ in
                VStack(spacing: 8) {
                    Circle()
                        .stroke(.tertiary, lineWidth: 7)
                        .frame(width: 58, height: 58)
                    Capsule()
                        .fill(.tertiary)
                        .frame(width: 38, height: 7)
                    Capsule()
                        .fill(.quaternary)
                        .frame(width: 54, height: 5)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement()
        .accessibilityLabel("Usage unavailable")
    }
}

private struct ProviderUsageWidget: Widget {
    let kind = WidgetKind.provider

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: ProviderConfigurationIntent.self, provider: ProviderTimelineProvider()) {
            ProviderUsageView(entry: $0)
        }
        .configurationDisplayName("Provider Usage")
        .description("A provider’s remaining main limit and reset time.")
        .supportedFamilies([.systemSmall])
        .containerBackgroundRemovable(true)
    }
}

private struct AllUsageWidget: Widget {
    let kind = WidgetKind.all

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: AllTimelineProvider()) {
            AllUsageView(entry: $0)
        }
        .configurationDisplayName("All Usage")
        .description("Remaining main limits for every connected provider.")
        .supportedFamilies([.systemMedium])
        .containerBackgroundRemovable(true)
    }
}

private extension Color {
    init(providerHex provider: ProviderID) {
        let hex = UsagePreferences.live?.colorHex(for: provider) ?? provider.defaultColorHex
        let value = UInt64(hex.dropFirst(), radix: 16) ?? 0x9A9EA6
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}

@main
struct UsageWidgets: WidgetBundle {
    var body: some Widget {
        ProviderUsageWidget()
        AllUsageWidget()
    }
}
