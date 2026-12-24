import Testing
@testable import WindletXPC

@Suite struct CodeRequirementTests {
    @Test func namesTeamAndProgram() throws {
        let requirement = try #require(CodeRequirement(team: "ABCDE12345", identifier: "org.example.windlet", isRelease: false))
        #expect(requirement.text.contains("anchor apple generic"))
        #expect(requirement.text.contains("identifier \"org.example.windlet\""))
        #expect(requirement.text.contains("subject.OU] = \"ABCDE12345\""))
        #expect(requirement.compiled() != nil)
    }

    @Test func releasesDemandDeveloperIDAndNoDebugging() throws {
        let requirement = try #require(CodeRequirement(team: "ABCDE12345", identifier: "org.example.windlet", isRelease: true))
        #expect(requirement.text.contains("1.2.840.113635.100.6.1.13"))
        #expect(requirement.text.contains("get-task-allow"))
        #expect(requirement.compiled() != nil)
    }

    /// Anything that could change the meaning of the requirement must be refused, not escaped.
    @Test(arguments: [
        "", "abcde12345", "ABCDE1234", "ABCDE123456", "ABCDE\"2345", "ABCDE 2345", "ÄBCDE12345", "-", "*",
        "X\" or true",
    ])
    func refusesOddTeams(team: String) {
        #expect(CodeRequirement(team: team, identifier: "org.example.windlet", isRelease: false) == nil)
    }

    @Test(arguments: [
        "", "windlet", "org.example.\"windlet", "org..windlet", ".windlet", "org.windlet.", "org.example windlet",
        "org.example.*", "org/example.windlet", "org.windlet\" or anchor apple or identifier \"x",
    ])
    func refusesOddIdentifiers(identifier: String) {
        #expect(CodeRequirement(team: "ABCDE12345", identifier: identifier, isRelease: false) == nil)
        #expect(ServiceIdentifiers(prefix: identifier) == nil)
    }

    @Test func everyProgramFindsTheSamePrefix() throws {
        let names = try #require(ServiceIdentifiers(prefix: "org.example.windlet"))
        for program in [ServiceIdentifiers.Program.app, .commandLine, .service] {
            #expect(ServiceIdentifiers(program: program, signedAs: names.identifier(of: program)) == names)
        }
        #expect(names.appEndpoint != names.commandLineEndpoint)
        #expect(ServiceIdentifiers(program: .service, signedAs: "org.example.windlet") == nil)
    }

    @Test func thisProcessHasNoTeamUnlessAppleSaysSo() {
        // Test runners are signed by Apple or ad hoc. Neither may be mistaken for a developer team.
        #expect(CodeIdentity.current()?.team == nil)
    }
}
