import Foundation
import WindletCommandLine

let program = CommandLineProgram(environment: .standard())
exit(await program.run(Array(CommandLine.arguments.dropFirst())).rawValue)
