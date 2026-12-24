import Foundation
import Testing
@testable import WindletCore

@Suite struct PolicyTests {
    @Test(arguments: [Double.nan, .infinity, 59.99, 85.01, -70, 0])
    func invalidTargetsCannotBeCreated(target: Double) {
        #expect(throws: PolicyError.self) { try AdaptivePolicy(targetCelsius: target) }
    }

    @Test func policiesSurviveEncoding() throws {
        let policy = try AdaptivePolicy(targetCelsius: 66.5, style: .quiet, runsOnBattery: true)
        let copy = try JSONDecoder().decode(AdaptivePolicy.self, from: JSONEncoder().encode(policy))
        #expect(copy == policy)
    }

    @Test func decodingValidatesToo() {
        for json in [
            #"{"targetCelsius":95,"style":"balanced","runsOnBattery":false}"#,
            #"{"targetCelsius":70,"runsOnBattery":false}"#,
            #"{"style":"balanced","runsOnBattery":false}"#,
        ] {
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(AdaptivePolicy.self, from: Data(json.utf8)) }
        }
    }

    @Test func fanLimitsMustDescribeAFan() {
        #expect(FanLimits(minimum: 1499, maximum: 5348) != nil)
        for (minimum, maximum) in [(0.0, 5000.0), (5000, 1500), (1500, 1500), (.nan, 5000), (1500, .infinity), (1500, 60_000)] {
            #expect(FanLimits(minimum: minimum, maximum: maximum) == nil)
        }
    }

    @Test func demandNeverLeavesTheRange() {
        for demand in [-1.0, 0, 0.5, 1, 7] {
            #expect((1499...5348).contains(FanLimits.first.rpm(forDemand: demand)))
        }
        #expect(FanLimits.first.rpm(forDemand: 0.5) != FanLimits.second.rpm(forDemand: 0.5))
    }
}

@Suite struct CompatibilityTests {
    private let referenceMac = HostIdentity(model: "MacBookPro18,2", systemVersion: "27.2", systemBuild: "26B123")

    @Test func ordinaryBuildsAreDevelopmentBuilds() {
        #expect(BuildProfile.current == .development)
    }

    @Test func developmentBuildsNeverControl() {
        #expect(Compatibility.blockers(for: referenceMac, build: .development, isSigned: true) == [.developmentBuild])
    }

    @Test func unsignedBuildsNeverControl() {
        for build in [BuildProfile.supervisedValidation, .release] {
            #expect(Compatibility.blockers(for: referenceMac, build: build, isSigned: false) == [.unsigned])
        }
    }

    /// This test must be changed together with a completed checklist in docs/validation.md.
    @Test func nothingIsReleasedForControlYet() {
        #expect(Compatibility.validated.isEmpty)
        #expect(
            Compatibility.blockers(for: referenceMac, build: .release, isSigned: true)
                == [.notValidated(model: "MacBookPro18,2", systemBuild: "26B123")]
        )
    }

    @Test func supervisedBuildsCoverExactlyTheListedCombination() {
        #expect(Compatibility.blockers(for: referenceMac, build: .supervisedValidation, isSigned: true).isEmpty)
        var updated = referenceMac
        updated.systemBuild = "26B124"
        #expect(!Compatibility.blockers(for: updated, build: .supervisedValidation, isSigned: true).isEmpty)
        var other = referenceMac
        other.model = "MacBookPro18,1"
        #expect(
            Compatibility.blockers(for: other, build: .supervisedValidation, isSigned: true)
                == [.unsupportedModel("MacBookPro18,1")]
        )
    }
}
