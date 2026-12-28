import Foundation
import WindletCommandLine
import WindletHardware

// First of all, because everything below can take its time. What the command asks for is as old as this,
// and a return to System that comes later outranks it.
let startedAt = SystemMonotonicClock().now()

let program = CommandLineProgram(environment: .standard(), startedAt: startedAt)
exit(await program.run(Array(CommandLine.arguments.dropFirst())).rawValue)
