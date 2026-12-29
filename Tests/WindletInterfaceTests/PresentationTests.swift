import AppKit
import Testing
@testable import WindletCore
@testable import WindletInterface
@testable import WindletService
@testable import WindletSimulation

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

    /// The title is also what the menu bar shows and what VoiceOver says first. Asking for maximum
    /// cooling is not the same as having it.
    @Test func maximumCoolingIsClaimedOnlyOnceTheFansAreThere() async {
        let rig = Rig(.signed)
        rig.mac.setTemperatures(cpu: 97, gpu: 60)
        await rig.start()
        await rig.model.startAdaptive()
        var titles: [String] = []
        await rig.run(for: 40) { model in
            let title = model.presentation.title
            if titles.last != title { titles.append(title) }
            if title == "Maximum cooling" { #expect(rig.mac.speeds[0] > 4800 && rig.mac.speeds[1] > 5100) }
            return false
        }
        #expect(titles == ["Adaptive, waiting", "Maximum cooling requested", "Maximum cooling"])
        #expect(rig.model.presentation.text.contains("Windlet controls the fans."))
    }

    @Test(arguments: [0, 1])
    func aFanWithoutItsSpeedIsNamed(fan: Int) async {
        let rig = Rig(.signed)
        rig.mac.setTemperatures(cpu: 97, gpu: 60)
        rig.mac.configure { $0.looksBeforeTarget[fan] = SimulatedMac.Looks(then: .failure) }
        await rig.start()
        await rig.model.startAdaptive()
        #expect(await rig.run(for: 30) { $0.report.authority == .windlet })
        let shown = rig.model.presentation
        #expect(shown.title == "Maximum cooling requested")
        #expect(shown.text.contains("Windlet is taking over the fans."))
        #expect(shown.text.contains("Fan \(fan + 1) has not accepted its speed yet."))
        #expect(await rig.run(for: 5) { $0.report.authority == .macOS })
        #expect(rig.model.presentation.title == "System")
        #expect(rig.model.presentation.text.contains("Adaptive ended: Fan \(fan + 1) did not get its first speed"))
    }

    @Test func theButtonSaysWhatItDoes() {
        func title(_ phase: StatusReport.Phase, _ authority: StatusReport.Authority, isStopUnanswered: Bool = false) -> String {
            Presentation(report: report(phase, authority), setup: .enabled, isStopUnanswered: isStopUnanswered).returnTitle
        }
        #expect(title(.waiting, .macOS) == "End Adaptive", "macOS has the fans already")
        for phase in [StatusReport.Phase.takingOver, .active, .protecting] {
            #expect(title(phase, .windlet) == "Return to System")
        }
        #expect(title(.unconfirmed, .unconfirmed) == "Try Again")
        #expect(title(.system, .macOS, isStopUnanswered: true) == "Try Again")
    }

    @Test func tellsWhatComesNextAndWhatHappenedLast() {
        var waiting = report(.waiting, .macOS)
        waiting.session = StatusReport.Session(
            configuredTarget: 70, effectiveTarget: nil, style: .balanced, runsOnBattery: false, secondsRemaining: 5300
        )
        let cause = StatusReport.Message(code: "started", text: "Someone started it in the app.")
        waiting.transitions = [
            StatusReport.Transition(id: 1, kind: .ended, reason: cause, secondsAgo: 900),
            StatusReport.Transition(id: 2, kind: .armed, reason: cause, secondsAgo: 130),
        ]
        let shown = Presentation(report: waiting, setup: .enabled)
        #expect(shown.timeLimit == "Adaptive ends in 1\u{00A0}h 29\u{00A0}min.")
        #expect(shown.lastChange == "Adaptive started 3\u{00A0}min ago. Someone started it in the app.")

        waiting.message = cause
        waiting.session?.secondsRemaining = nil
        let brief = Presentation(report: waiting, setup: .enabled)
        #expect(brief.lastChange == "Adaptive started 3\u{00A0}min ago.", "the reason is in the text already")
        #expect(brief.timeLimit == nil)
    }

    @Test func quietIsExplainedWithRealSpeeds() {
        func fan(_ index: Int, maximum: Double, ceiling: Double? = nil) -> StatusReport.Fan {
            let limits = FanLimits(minimum: 1499, maximum: maximum)!
            let state = FanState(id: FanID(index), limits: limits, mode: .automatic, actualRPM: 1500, targetRPM: 1500)
            return StatusReport.Fan(state: state, commandedRPM: nil, verdict: nil, quietCeiling: ceiling)
        }
        let usual = AdaptiveSettingsView.explainQuiet([fan(0, maximum: 5348), fan(1, maximum: 5776)])
        #expect(usual.contains("at most 3,808\u{00A0}RPM for Fan 1 and 4,065\u{00A0}RPM for Fan 2"))
        #expect(usual.contains("if that is more"))
        #expect(usual.contains("Maximum cooling ignores this."))
        // macOS was already cooling harder than that when Windlet took over.
        #expect(AdaptiveSettingsView.explainQuiet([fan(0, maximum: 5348, ceiling: 0.8)]).contains("4,578\u{00A0}RPM for Fan 1"))
        #expect(AdaptiveSettingsView.explainQuiet([]).contains("60 % of each fan's range"))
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

        var partial = report(.system, .macOS)
        partial.hottest = nil
        partial.coverage = SensorCoverage(usable: 13, required: 14)
        #expect(label(partial).text.isEmpty, "the hottest of the others could be far from the truth")
        #expect(label(partial).spokenText == "Windlet, System, only 13 of 14 sensors readable")
    }
}

@Suite struct HistoryTests {
    private func fan(_ index: Int, rpm: Double) -> StatusReport.Fan {
        let state = FanState(
            id: FanID(index), limits: FanLimits(minimum: 1499, maximum: 5348)!, mode: .automatic,
            actualRPM: rpm, targetRPM: rpm
        )
        return StatusReport.Fan(state: state, commandedRPM: nil, verdict: nil)
    }

    private func report(
        _ celsius: Double?,
        fans: [Int: Double] = [0: 1500],
        phase: StatusReport.Phase = .system,
        transitions: [StatusReport.Transition] = []
    ) -> StatusReport {
        StatusReport(
            source: .service, phase: phase, authority: .macOS, message: .init(code: "", text: ""),
            host: HostIdentity(model: "", systemVersion: "", systemBuild: ""),
            hottest: celsius.map { GroupReading(group: .cpu, celsius: $0, key: "Tp01") },
            fans: fans.sorted { $0.key < $1.key }.map { fan($0.key, rpm: $0.value) },
            transitions: transitions
        )
    }

    private func change(
        _ id: Int, _ kind: StatusReport.Transition.Kind, secondsAgo: Double
    ) -> StatusReport.Transition {
        StatusReport.Transition(id: id, kind: kind, reason: .init(code: "", text: ""), secondsAgo: secondsAgo)
    }

    /// The numbers of every unbroken line of one series, in order.
    private func lines(_ series: History.Series, in history: History) -> [[Double]] {
        let values = history.points.compactMap { $0.values[series] }
        return Dictionary(grouping: values, by: \.line).sorted { $0.key < $1.key }.map { $0.value.map(\.number) }
    }

    @Test func keepsTenMinutesAtASteadyPace() {
        var history = History()
        for second in 0..<1200 { history.add(report(50), at: Double(second)) }
        #expect(history.points.first!.time >= 1199 - History.span)
        #expect((250...310).contains(history.points.count))
        #expect(Set(history.points.map(\.id)).count == history.points.count)
        #expect(lines(.hottest, in: history).count == 1)
    }

    @Test func gapsStayGaps() {
        var history = History()
        history.add(report(50), at: 0)
        history.add(report(51), at: 2)
        history.add(report(nil, fans: [:]), at: 4)
        history.add(report(nil, fans: [:]), at: 6)
        history.add(report(52), at: 8)
        history.add(report(53), at: 300)
        history.add(report(99, phase: .unavailable), at: 302)
        #expect(lines(.hottest, in: history) == [[50, 51], [52], [53]], "a lost reading and a sleep both break the line")
        #expect(history.nearest(to: 7)?[.hottest] == 52)
    }

    /// Fan 1 cannot be read for a while. Its line must have a gap, and Fan 2 must not move into its place.
    @Test func aFanKeepsItsOwnLine() {
        var history = History()
        history.add(report(60, fans: [0: 1500, 1: 2200]), at: 0)
        history.add(report(60, fans: [1: 2300]), at: 2)
        history.add(report(60, fans: [1: 2400]), at: 4)
        history.add(report(60, fans: [0: 1600, 1: 2500]), at: 6)
        #expect(history.points.map { $0[.fan(0)] } == [1500, nil, nil, 1600])
        #expect(lines(.fan(0), in: history) == [[1500], [1600]])
        #expect(lines(.fan(1), in: history) == [[2200, 2300, 2400, 2500]])
    }

    /// The hottest sensor drops out and comes back. The others are cooler, which is not cooling.
    @Test func aMissingSensorLeavesAGapInTheTemperature() {
        var history = History()
        history.add(report(95, fans: [0: 5000, 1: 5000]), at: 0)
        history.add(report(nil, fans: [0: 5000, 1: 5000]), at: 2)
        history.add(report(94, fans: [0: 5000, 1: 5000]), at: 4)
        #expect(lines(.hottest, in: history) == [[95], [94]])
        #expect(lines(.fan(0), in: history) == [[5000, 5000, 5000]], "what is known goes on")
    }

    /// Reports come more often than points are kept. A gap between two points still counts.
    @Test func aShortGapBetweenTwoPointsIsNotBridged() {
        var history = History()
        history.add(report(95), at: 0)
        history.add(report(nil), at: 1)
        history.add(report(94), at: 2)
        #expect(lines(.hottest, in: history) == [[95], [94]])
    }

    @Test func marksWhenTheFansChangedHands() {
        var history = History()
        history.add(report(60), at: 100)
        let first = [change(7, .armed, secondsAgo: 30), change(8, .tookOver, secondsAgo: 4)]
        history.add(report(80, transitions: first), at: 102)
        // Later reports mention the same moments again.
        let later = [
            change(7, .armed, secondsAgo: 60), change(8, .tookOver, secondsAgo: 34),
            change(9, .returnFailed, secondsAgo: 10), change(10, .returned, secondsAgo: 1),
        ]
        history.add(report(70, transitions: later), at: 132)
        #expect(history.marks.map(\.kind) == [.tookOver, .returned], "only what the fans themselves confirmed")
        #expect(history.marks.map(\.time) == [98, 131])
        history.add(report(60), at: 98 + History.span + 1)
        #expect(history.marks.map(\.kind) == [.returned], "old marks leave with the readings around them")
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
        history.add(report(64, transitions: [change(1, .tookOver, secondsAgo: 1)]), at: 2)
        let chart = HistoryDescriptor(history: history, now: 2, subject: .temperature(40...80)).makeChartDescriptor()
        #expect(chart.summary == "Between 61\u{00A0}°C and 64\u{00A0}°C. Windlet took over 1 s ago.")
        #expect(chart.series.first?.dataPoints.count == 2)
        let empty = HistoryDescriptor(history: History(), now: 0, subject: .fans([(0, "Fan 1")], 6000)).makeChartDescriptor()
        #expect(empty.summary == "Nothing recorded yet.")
    }

    @MainActor @Test func gapsCanBeHeardToo() {
        var history = History()
        history.add(report(60, fans: [0: 1500, 1: 2200]), at: 0)
        history.add(report(60, fans: [1: 2300]), at: 2)
        history.add(report(60, fans: [0: 1600, 1: 2400]), at: 4)
        let chart = HistoryDescriptor(
            history: history, now: 4, subject: .fans([(0, "Fan 1"), (1, "Fan 2")], 6000)
        ).makeChartDescriptor()
        #expect(chart.series.map(\.name) == ["Fan 1", "Fan 1", "Fan 2"])
        #expect(chart.series.map(\.dataPoints.count) == [1, 1, 3])
    }
}
