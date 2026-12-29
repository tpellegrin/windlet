import SwiftUI
import Testing
@testable import WindletInterface
@testable import WindletSimulation

/// Draws every situation. Set `WINDLET_SCREENSHOTS` to a folder to keep the pictures.
@MainActor
@Suite(.serialized) struct RenderingTests {
    private func draw(_ rig: Rig, as name: String, screen: ModelView.Screen = .overview, simulation: LiveSimulation? = nil) throws {
        let shell = AppShell(loginItem: FakeLoginItem(), simulation: simulation) { rig.model }
        try draw(ModelView(shell: shell, model: rig.model, screen: screen), as: name, heights: 150...900)
    }

    private func draw(_ view: some View, as name: String, heights: ClosedRange<Double>) throws {
        let view = view.frame(width: 320)
        for isDark in [false, true] {
            let image = try #require(Snapshot.render(view, dark: isDark))
            #expect(image.size.width == 320)
            #expect(heights.contains(image.size.height), "\(name) is \(image.size.height) points high")
            try Snapshot.save(image, as: name + (isDark ? "-dark" : "-light"))
        }
    }

    @Test func system() async throws {
        let rig = Rig()
        await rig.start()
        rig.mac.setLoad(cpuWatts: 6, gpuWatts: 8, burstWatts: 10)
        await rig.run(for: 400)
        #expect(rig.model.presentation.title == "System")
        try draw(rig, as: "system")
        try draw(rig, as: "about", screen: .about)
        try draw(rig, as: "simulation", simulation: LiveSimulation())
        try draw(AdaptiveSettingsView(model: rig.model, showsOptions: true).padding(14), as: "options", heights: 100...300)
    }

    @Test func adaptive() async throws {
        let rig = Rig(thermalSpeed: LiveSimulation.thermalSpeed)
        await rig.start()
        rig.mac.setLoad(cpuWatts: 3, gpuWatts: 1, burstWatts: 5)
        await rig.run(for: 120)
        await rig.model.startAdaptive()
        await rig.run(for: 10)
        #expect(rig.model.presentation.title == "Adaptive, waiting")
        try draw(rig, as: "waiting")

        rig.mac.setLoad(cpuWatts: 8, gpuWatts: 42, burstWatts: 4)
        await rig.run(for: 420)
        #expect(rig.model.presentation.title == "Adaptive")
        let simulation = LiveSimulation()
        simulation.load = .inference
        try draw(rig, as: "adaptive", simulation: simulation)
        try draw(rig, as: "service-while-active", screen: .fanService)

        rig.mac.setConditions { $0.pressure = .serious }
        await rig.run(for: 8)
        #expect(rig.model.presentation.title == "Maximum cooling")
        try draw(rig, as: "protecting")
        rig.mac.setConditions { $0.pressure = .nominal }

        rig.mac.configure { $0.ignoresReturnOf = [1] }
        await rig.model.returnToSystem()
        await rig.run(for: 20)
        #expect(rig.model.presentation.title == "Return not confirmed")
        try draw(rig, as: "unconfirmed")
    }

    /// Good, partial and recovered readings, and a request to stop that nobody answered.
    @Test func trouble() async throws {
        let rig = Rig(.signed)
        await rig.start()
        rig.mac.setLoad(cpuWatts: 30, gpuWatts: 30, burstWatts: 5)
        rig.model.setQuiet(true)
        rig.model.setTimeLimit(3600)
        await rig.model.startAdaptive()
        await rig.run(for: 200)
        #expect(rig.model.presentation.title == "Adaptive")
        try draw(rig, as: "quiet-with-time-limit")

        await rig.model.returnToSystem()
        await rig.run(for: 60)
        rig.mac.configure { $0.missingSensors = ["Tp01"] }
        await rig.run(for: 60)
        #expect(rig.model.report.coverage?.summary == "13 of 14 sensors")
        try draw(rig, as: "partial")
        rig.mac.configure { $0.missingSensors = [] }
        await rig.run(for: 60)
        #expect(rig.model.presentation.title == "System")
        try draw(rig, as: "recovered")

        await rig.model.startAdaptive()
        await rig.run(for: 10)
        rig.wire.failure = .timedOut
        await rig.model.returnToSystem()
        await rig.run(for: 4)
        #expect(rig.model.presentation.title == "Stop not confirmed")
        try draw(rig, as: "stop-not-confirmed")
    }

    @Test func monitoring() async throws {
        let rig = Rig(.monitoringOnly)
        rig.mac.setTemperatures(cpu: 58, gpu: 51)
        await rig.start()
        await rig.run(for: 60)
        try draw(rig, as: "monitoring")

        rig.mac.takeFansElsewhere(rpm: 3500)
        await rig.run(for: 10)
        #expect(rig.model.presentation.title == "Other controller")
        try draw(rig, as: "other-controller")

        rig.mac.configure { $0.isUnreachable = true }
        await rig.run(for: 5)
        #expect(rig.model.presentation.title == "Unavailable")
        try draw(rig, as: "unavailable")
    }

    @Test func setup() async throws {
        let rig = Rig(.signed)
        rig.mac.setTemperatures(cpu: 58, gpu: 51)
        rig.setup.state = .notRegistered
        rig.model.setVisible(true)
        await rig.start()
        await rig.run(for: 20)
        try draw(rig, as: "not-set-up")
        try draw(rig, as: "service", screen: .fanService)

        rig.model.registerService()
        await rig.run(for: 2)
        #expect(rig.model.presentation.title == "Waiting for approval")
        try draw(rig, as: "awaiting-approval")
        try draw(rig, as: "service-awaiting-approval", screen: .fanService)

        rig.setup.state = .enabled
        await rig.run(for: 5)
        #expect(rig.model.presentation.action == .startAdaptive)
        try draw(rig, as: "supervision", screen: .supervision)
    }
}
