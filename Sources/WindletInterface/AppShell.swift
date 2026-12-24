import Combine
import Foundation
import WindletCore
import WindletService
import WindletSimulation
import WindletXPC

/// Holds the current model: this Mac's, or that of a simulated one.
@MainActor
final class AppShell: ObservableObject {
    @Published private(set) var model: AppModel
    @Published private(set) var simulation: LiveSimulation?
    let loginItem: any LoginItem
    private let makeModelForThisMac: @MainActor () -> AppModel

    init(
        loginItem: any LoginItem,
        simulation: LiveSimulation? = nil,
        makeModelForThisMac: @escaping @MainActor () -> AppModel
    ) {
        self.loginItem = loginItem
        self.simulation = simulation
        self.makeModelForThisMac = makeModelForThisMac
        model = makeModelForThisMac()
    }

    static func standard() -> AppShell {
        AppShell(loginItem: SystemLoginItem()) { AppModel(environment: .thisMac()) }
    }

    /// Only while this Mac's own fans are with macOS.
    func enterSimulation() async {
        guard simulation == nil, !model.canReturn else { return }
        let simulation = LiveSimulation()
        simulation.start()
        let client = await simulation.makeClient()
        self.simulation = simulation
        replaceModel(with: AppModel(environment: .simulation(client)))
    }

    func leaveSimulation() {
        guard let simulation else { return }
        simulation.stop()
        self.simulation = nil
        replaceModel(with: makeModelForThisMac())
    }

    private func replaceModel(with new: AppModel) {
        model.stop()
        model = new
        new.start()
        new.setVisible(true)
    }

    /// Returns the state afterwards, which may differ from the one asked for.
    func setOpensAtLogin(_ isEnabled: Bool) -> Bool {
        try? loginItem.setEnabled(isEnabled)
        return loginItem.isEnabled ?? false
    }
}

@MainActor
extension AppModel.Environment {
    static func thisMac() -> Self {
        let clock = secondsSinceNow()
        return Self(
            service: XPCServiceClient.forThisProgram(.app),
            monitor: DirectMonitor(),
            setup: SystemServiceSetup() ?? NoServiceSetup(),
            settings: .standard(identifier: Bundle.main.bundleIdentifier ?? "local.windlet"),
            needsSupervision: BuildProfile.current == .supervisedValidation,
            now: clock,
            pause: { try? await Task.sleep(for: $0) }
        )
    }

    /// Settings made in the simulation are forgotten with it.
    static func simulation(_ client: LocalServiceClient) -> Self {
        let clock = secondsSinceNow()
        return Self(
            service: client,
            monitor: nil,
            setup: NoServiceSetup(),
            settings: SettingsStore(file: nil),
            now: clock,
            pause: { try? await Task.sleep(for: $0) }
        )
    }

    private static func secondsSinceNow() -> @MainActor () -> Double {
        let start = ContinuousClock.now
        return { start.duration(to: .now).inSeconds }
    }
}
