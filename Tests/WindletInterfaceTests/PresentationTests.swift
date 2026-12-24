import AppKit
import Testing
@testable import WindletCore
@testable import WindletInterface
@testable import WindletService

@MainActor
@Suite struct PresentationTests {
    private static let phases: [StatusReport.Phase] = [
        .unavailable, .system, .waiting, .takingOver, .active, .protecting, .returning, .unconfirmed,
    ]
    private static let authorities: [StatusReport.Authority] = [
        .unknown, .macOS, .windlet, .returning, .unconfirmed, .otherController,
    ]

    private func report(
        _ phase: StatusReport.Phase,
        _ authority: StatusReport.Authority,
        source: StatusReport.Source = .service,
        blockers: [ControlBlocker] = []
    ) -> StatusReport {
        StatusReport(
            source: source,
            phase: phase,
            authority: authority,
            message: StatusReport.Message(code: "test", text: "A reason."),
            host: HostIdentity(model: "", systemVersion: "", systemBuild: ""),
            hottest: GroupReading(group: .cpu, celsius: 71.4, key: "Tp01"),
            controlBlockers: blockers.map(StatusReport.Message.init)
        )
    }

    /// Whatever else is going on, "System" appears only if the fans themselves say so.
    @Test func systemIsNeverClaimedFromIntent() {
        for phase in Self.phases {
            for authority in Self.authorities where authority != .macOS {
                let shown = Presentation(report: report(phase, authority), setup: .enabled)
                #expect(shown.title != "System", "\(phase), \(authority)")
                #expect(!shown.text.contains("macOS controls"), "\(phase), \(authority)")
                #expect(shown.action != .startAdaptive, "\(phase), \(authority)")
            }
        }
    }

    @Test func everySituationHasItsOwnWordsAndAnExistingSymbol() {
        let situations: [(StatusReport.Phase, StatusReport.Authority)] = [
            (.unavailable, .unknown), (.system, .macOS), (.system, .otherController), (.system, .unknown),
            (.waiting, .macOS), (.takingOver, .windlet), (.active, .windlet), (.protecting, .windlet),
            (.returning, .returning), (.unconfirmed, .unconfirmed),
        ]
        var shown = situations.map { Presentation(report: report($0.0, $0.1), setup: .enabled) }
        shown.append(Presentation(report: report(.system, .macOS), setup: .awaitingApproval))
        #expect(Set(shown.map(\.title)).count == shown.count, "told apart by words, not by color")
        for presentation in shown {
            #expect(!presentation.text.isEmpty)
            #expect(NSImage(systemSymbolName: presentation.symbol, accessibilityDescription: nil) != nil)
        }
        #expect(shown.filter { $0.tone == .fault }.map(\.title) == ["Return not confirmed"])
    }

    @Test func offersOnlyWhatCanWork() {
        func action(_ blockers: [ControlBlocker], _ setup: ServiceSetupState, supervised: Bool = false) -> Presentation.Action? {
            Presentation(
                report: report(.system, .macOS, blockers: blockers), setup: setup, needsSupervision: supervised
            ).action
        }
        #expect(action([], .enabled) == .startAdaptive)
        #expect(action([], .enabled, supervised: true) == .confirmPresence)
        #expect(action([.serviceNotEnabled], .notRegistered) == .setUpService)
        #expect(action([.serviceNotEnabled], .awaitingApproval) == .openSystemSettings)
        #expect(action([.serviceNotEnabled], .enabled) == nil, "it is set up but does not answer")
        #expect(action([.developmentBuild], .notOffered) == .trySimulation)
        // No reason to install something privileged that would only refuse to work.
        #expect(action([.notValidated(model: "Mac", systemBuild: "1")], .notRegistered) == .trySimulation)
    }

    @Test func explainsWhyASessionEnded() {
        var ended = report(.system, .macOS)
        ended.lastRelease = StatusReport.Release(
            reason: StatusReport.Message(ReleaseReason.timeLimit), isFault: false, isConfirmed: true
        )
        #expect(Presentation(report: ended, setup: .enabled).text.contains("time limit"))
        ended.lastRelease?.reason = StatusReport.Message(ReleaseReason.requested)
        #expect(!Presentation(report: ended, setup: .enabled).text.contains("ended"), "the person did that")
    }

    @Test func theMenuBarNeverPassesOffASimulationAsReal() {
        func label(_ report: StatusReport, temperature: Bool = true) -> MenuBarLabel {
            MenuBarLabel(
                report: report, presentation: Presentation(report: report, setup: .enabled), showsTemperature: temperature
            )
        }
        #expect(label(report(.active, .windlet)).text == "71°")
        #expect(label(report(.active, .windlet), temperature: false).text.isEmpty)
        #expect(label(report(.active, .windlet, source: .simulation)).text == "SIM 71°")
        #expect(label(report(.active, .windlet, source: .simulation), temperature: false).text == "SIM")
        #expect(label(report(.unavailable, .unknown)).text.isEmpty, "an old temperature is not shown as current")
        #expect(label(report(.active, .windlet)).spokenText == "Windlet, Adaptive, CPU 71\u{00A0}°C")
        #expect(label(report(.system, .macOS, source: .directReadOnly)).spokenText.contains("monitoring only"))
    }
}

@Suite struct HistoryTests {
    private func report(_ celsius: Double?, phase: StatusReport.Phase = .system) -> StatusReport {
        let fan = FanState(
            id: FanID(0), limits: FanLimits(minimum: 1499, maximum: 5348)!, mode: .automatic, actualRPM: 1500, targetRPM: 1500
        )
        return StatusReport(
            source: .service, phase: phase, authority: .macOS, message: .init(code: "", text: ""),
            host: HostIdentity(model: "", systemVersion: "", systemBuild: ""),
            hottest: celsius.map { GroupReading(group: .cpu, celsius: $0, key: "Tp01") },
            fans: [.init(state: fan, commandedRPM: nil, verdict: nil)]
        )
    }

    @Test func keepsTenMinutesAtASteadyPace() {
        var history = History()
        for second in 0..<1200 { history.add(report(50), at: Double(second)) }
        #expect(history.points.first!.time >= 1199 - History.span)
        #expect((250...310).contains(history.points.count))
        #expect(Set(history.points.map(\.id)).count == history.points.count)
        #expect(Set(history.points.map(\.stretch)).count == 1)
    }

    @Test func gapsStayGaps() {
        var history = History()
        history.add(report(50), at: 0)
        history.add(report(51), at: 2)
        history.add(report(nil), at: 4)
        history.add(report(nil), at: 6)
        history.add(report(52), at: 8)
        history.add(report(53), at: 300)
        history.add(report(99, phase: .unavailable), at: 302)
        #expect(history.points.map(\.hottest) == [50, 51, 52, 53])
        #expect(history.points.map(\.stretch) == [0, 0, 1, 2], "a lost reading and a sleep both break the line")
        #expect(history.nearest(to: 7)?.hottest == 52)
    }

    @Test func scalesDoNotDramatize() {
        var history = History()
        history.add(report(61), at: 0)
        history.add(report(62), at: 2)
        let range = HistoryView.temperatureRange(history)
        #expect(range.upperBound - range.lowerBound >= 40)
        #expect(HistoryView.fanTop(report(50)) == 6000)
        #expect(HistoryView.age(200) == "3 min 20 s ago")
    }

    @MainActor @Test func theChartsCanBeHeard() {
        var history = History()
        history.add(report(61), at: 0)
        history.add(report(64), at: 2)
        let chart = HistoryDescriptor(history: history, now: 2, subject: .temperature(40...80)).makeChartDescriptor()
        #expect(chart.summary == "Between 61\u{00A0}°C and 64\u{00A0}°C.")
        #expect(chart.series.first?.dataPoints.count == 2)
        let empty = HistoryDescriptor(history: History(), now: 0, subject: .fans(["Fan 1"], 6000)).makeChartDescriptor()
        #expect(empty.summary == "Nothing recorded yet.")
    }
}
