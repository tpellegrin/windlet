import CReference
import Testing
@testable import WindletCore
@testable import WindletPrivileged
@testable import WindletXPC

@Suite struct LaunchDecisionTests {
    private func decide(
        build: BuildProfile = .supervisedValidation,
        identity: CodeIdentity? = CodeIdentity(identifier: "org.example.windlet.service", team: "ABCDE12345"),
        user: UInt32 = 0,
        model: String = "MacBookPro18,2",
        systemBuild: String = "26B123"
    ) -> Result<LaunchDecision, LaunchDecision.Refusal> {
        LaunchDecision.make(from: LaunchDecision.Facts(
            build: build,
            identity: identity,
            user: user,
            host: HostIdentity(model: model, systemVersion: "27.2", systemBuild: systemBuild)
        ))
    }

    private func isRefused(_ result: Result<LaunchDecision, LaunchDecision.Refusal>) -> Bool {
        if case .failure = result { true } else { false }
    }

    @Test func refusesEverythingThatIsNotTheSignedServiceStartedByLaunchd() {
        #expect(isRefused(decide(build: .development)))
        #expect(isRefused(decide(identity: nil)))
        #expect(isRefused(decide(identity: CodeIdentity(identifier: "org.example.windlet.service", team: nil))))
        #expect(isRefused(decide(identity: CodeIdentity(identifier: "org.example.windlet", team: "ABCDE12345"))))
        #expect(isRefused(decide(user: 501)))
    }

    @Test func aSupervisedBuildMayControlTheListedMac() throws {
        let decision = try decide().get()
        #expect(decision.blockers.isEmpty)
        #expect(decision.identifiers.prefix == "org.example.windlet")
        #expect(decision.team == "ABCDE12345")
    }

    @Test func onOtherMacsTheServiceRunsWithoutControl() throws {
        #expect(try !decide(model: "Mac16,1").get().blockers.isEmpty)
        #expect(try !decide(systemBuild: "99Z999").get().blockers.isEmpty)
        #expect(try !decide(build: .release).get().blockers.isEmpty, "no combination has been validated yet")
    }

    @Test func thisProcessCannotGetAnAuthorization() {
        #expect(ControlAuthorization.obtain() == nil)
        #expect(isRefused(LaunchDecision.make(from: .current())))
    }

    @Test func powerMessagesMatchTheHeader() {
        #expect(PowerEvents.Message.canSleep == reference_can_sleep)
        #expect(PowerEvents.Message.willSleep == reference_will_sleep)
        #expect(PowerEvents.Message.hasPoweredOn == reference_has_powered_on)
    }
}
