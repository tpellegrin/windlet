import Testing
@testable import WindletInterface
@testable import WindletSimulation

/// The simulation is what most people see first, and the README says how long it takes.
@MainActor
@Suite struct DemonstrationTests {
    @Test(arguments: [LiveSimulation.Load.inference, .builds])
    func showsAWholeSessionInAFewMinutes(load: LiveSimulation.Load) async {
        let rig = Rig(thermalSpeed: LiveSimulation.thermalSpeed)
        await rig.start()
        LiveSimulation.Load.idle.apply(to: rig.mac)
        await rig.run(for: 5)
        await rig.model.startAdaptive()

        load.apply(to: rig.mac)
        #expect(await rig.run(for: 70) { $0.presentation.title == "Adaptive" }, "takes over after about a minute")
        await rig.run(for: 60)
        LiveSimulation.Load.idle.apply(to: rig.mac)
        #expect(await rig.run(for: 120) { $0.report.authority == .macOS }, "and returns the fans within two")
        #expect(rig.macOSHasFans)
        #expect(rig.model.canReturn, "still waiting for the next hot phase")
    }

    /// Looking at another screen rebuilds the panel. It must not forget what the Mac is doing.
    @Test func remembersTheWorkItWasGiven() {
        let simulation = LiveSimulation()
        #expect(simulation.load == .idle)
        simulation.load = .builds
        #expect(simulation.load == .builds)
    }
}
