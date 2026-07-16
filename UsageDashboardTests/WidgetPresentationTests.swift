import Foundation
import Testing

@Suite("WidgetPresentationTests")
struct WidgetPresentationTests {
    private let date = Date(timeIntervalSince1970: 1_750_000_000)

    @Test
    func suggestionsAndConfiguredProviderUseOnlyCurrentlyEligibleProviders() {
        let snapshot = UsageSnapshot(updatedAt: date, providers: [
            usage(.claude, remaining: 70),
            usage(.codex, status: .signedOut, remaining: 60),
            usage(.cursor, remaining: nil)
        ])

        #expect(WidgetPresentation.suggestionIDs(in: snapshot) == [.claude])
        #expect(WidgetPresentation.configuredProvider(.claude, in: snapshot)?.id == .claude)
        #expect(WidgetPresentation.configuredProvider(.codex, in: snapshot) == nil)
        #expect(WidgetPresentation.configuredProvider(nil, in: snapshot) == nil)
    }

    @Test
    func allProviderLayoutIsSkeletonSingleOrCountResponsiveMultiple() {
        #expect(WidgetPresentation.layout(in: nil) == .skeleton)
        #expect(WidgetPresentation.layout(in: snapshot([])) == .skeleton)
        #expect(WidgetPresentation.layout(in: snapshot([.claude])) == .single(.claude))
        #expect(WidgetPresentation.layout(in: snapshot([.claude, .codex])) == .multiple([.claude, .codex]))
        #expect(
            WidgetPresentation.layout(in: snapshot([.claude, .codex, .cursor]))
                == .multiple([.claude, .codex, .cursor])
        )
    }

    @Test
    func providerSelectionSupportsAutomaticManualSingleAndNoProviderStates() {
        let both = snapshot([.claude, .codex])
        let claudeOnly = snapshot([.claude])
        let empty = snapshot([])

        #expect(WidgetPresentation.provider(mode: .automatic, lastActive: .codex, in: both)?.id == .codex)
        #expect(WidgetPresentation.provider(mode: .claude, lastActive: .codex, in: both)?.id == .claude)
        #expect(WidgetPresentation.provider(mode: .automatic, lastActive: nil, in: both)?.id == .claude)
        #expect(WidgetPresentation.provider(mode: .automatic, lastActive: .codex, in: claudeOnly)?.id == .claude)
        #expect(WidgetPresentation.provider(mode: .codex, lastActive: nil, in: claudeOnly)?.id == .claude)
        #expect(WidgetPresentation.provider(mode: .automatic, lastActive: nil, in: empty) == nil)
    }

    @Test
    func timelinePlanUsesOnlyTheEarliestFutureResetInsideTheRegularRefreshWindow() {
        let earlyReset = date.addingTimeInterval(120)
        let plan = WidgetTimeline.plan(
            startingAt: date,
            resetDates: [date.addingTimeInterval(300), date.addingTimeInterval(-1), earlyReset]
        )

        #expect(plan.boundaryDate == earlyReset)
        #expect(plan.refreshDate == earlyReset.addingTimeInterval(30))

        let latePlan = WidgetTimeline.plan(
            startingAt: date,
            resetDates: [date.addingTimeInterval(1_200)]
        )
        #expect(latePlan.boundaryDate == nil)
        #expect(latePlan.refreshDate == date.addingTimeInterval(900))
    }

    private func snapshot(_ providers: [ProviderID]) -> UsageSnapshot {
        UsageSnapshot(updatedAt: date, providers: providers.map { usage($0, remaining: 50) })
    }

    private func usage(
        _ id: ProviderID,
        status: ProviderUsage.Status = .ready,
        remaining: Double?
    ) -> ProviderUsage {
        ProviderUsage(
            id: id,
            plan: nil,
            status: status,
            limits: [
                LimitBucket(id: "main", name: "Main", kind: .fiveHour, remaining: remaining, resetsAt: nil)
            ],
            updatedAt: date,
            staleSince: nil
        )
    }
}
