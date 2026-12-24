import Testing
@testable import WindletCore

@Suite struct NumberTextTests {
    @Test func readsNaturally() {
        #expect(70.4.degreesText == "70\u{00A0}°C")
        #expect(5348.0.rpmText == "5,348\u{00A0}RPM")
        #expect(5007.6.rpmText == "5,008\u{00A0}RPM")
        #expect(999.0.rpmText == "999\u{00A0}RPM")
        #expect(0.52.tenthsText == "0.5")
        #expect((-0.52).tenthsText == "-0.5")
        #expect(Duration.seconds(0).shortText == "1\u{00A0}s")
        #expect(Duration.seconds(119.2).shortText == "2\u{00A0}min")
        #expect(Duration.seconds(5400).shortText == "1\u{00A0}h 30\u{00A0}min")
    }

    /// The accessibility framework really asks for these.
    @Test(arguments: [Double.nan, .signalingNaN, .infinity, -.infinity, .greatestFiniteMagnitude, -1e300])
    func neverTraps(value: Double) {
        #expect(value.degreesText == "–")
        #expect(value.rpmText == "–")
        #expect(value.tenthsText == "–")
        #expect(value.wholeNumber == nil)
    }
}
