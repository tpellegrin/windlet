# Architecture

Windlet is one Swift package with three programs: the menu bar app, the command line tool and the fan service. It has no third-party dependencies.

```
  Windlet.app  (you)                     windlet  (you)
  owns the session                       reads, and asks the app
        │                                      │
        └────────── XPC, each side checks ─────┘
                    the other's signature
                            │
  windletd  (root, started by launchd)
  ┌─────────────────────────▼──────────────────────────────┐
  │ ControlService     the only place that changes fans    │
  │   ├─ TelemetryAssessor   can this sample be trusted?   │
  │   ├─ FanVerifier         does each fan obey?           │
  │   └─ AdaptiveEngine      who should have the fans,     │
  │                          and how fast?                 │
  ├─────────────────────────┬──────────────────────────────┤
  │ SMCFanReader            │ SMCFanWriter                 │
  │ any known value         │ fan mode and fan target only │
  └─────────────────────────┴──────────────────────────────┘
                    AppleSMC, 80-byte messages
```

The app and the tool contain the same `ControlService` without a writer. That is how they monitor a Mac when there is no fan service. The simulation replaces only the bottom line: a simulated Mac answers the same 80-byte messages, so everything above it is the production code.

## Modules

| Module | Responsibility |
| --- | --- |
| `WindletCore` | Decisions. No I/O, no clocks, no global state |
| `WindletHardware` | SMC messages, discovery, reading, and the read-only connection to AppleSMC |
| `WindletService` | Ownership, sessions, returning the fans, status reports |
| `WindletXPC` | The authenticated connection |
| `WindletPrivileged` | The connection that can write, the launch check, the ownership record. Linked into `windletd` only |
| `WindletSimulation` | The simulated Mac and the scenarios |
| `WindletClient`, `WindletCommandLine`, `WindletInterface` | What the tool and the app show and say |

`Scripts/check-package.sh` fails if the writing code ever ends up in the app or the tool.

## One control cycle

Every 2 seconds, or every 0.5 seconds while something needs confirming, the service

1. reads all required sensors and both fans,
2. assesses the sample: complete, on time, credible, still moving?
3. compares each fan it holds with what that fan was told, separately for mode, target and measured speed,
4. asks the engine for a decision,
5. carries it out, if it is less than 2 seconds old and the session is still valid at that moment,
6. publishes a report for the app and the tool.

The order of the checks inside the engine is the safety policy. Lost trust returns the fans. Danger sends them to maximum. Uncertainty keeps them where they are. Only then does the target temperature matter.

## The controller

A bounded proportional-integral controller works in *demand* from 0 to 1, which each fan translates into its own speed range. The gains and ramp limits come from macfan, which used them on the same Mac model.

| Behavior | Value |
| --- | --- |
| Gain, integral time | 0.08 per °C, 60 s |
| Fastest rise and fall | About 125 and 63 RPM per second |
| Smallest change worth a write | 50 RPM, or 300 RPM against the previous direction |
| Speed is kept after a rise | 20 s |
| Takes over | 3 °C above target for 20 s, or 4 s when very hot |
| Returns the fans | 4 °C below target for 60 s at minimum speed, or 5 min at minimum speed |
| Repeated takeovers within 10 min | Each doubles the time before the next return, up to eight times |
| Maximum cooling, no ramp | 15 °C above target or 95 °C, whichever is lower, or serious thermal pressure |

Taking over starts from the cooling macOS already provides, so it never slows a fan down. The integral stops growing while the output is limited. After a pause of more than 10 seconds the fans go back to macOS and the controller starts from scratch.

macfan also tuned its own gain while running. Compared on the same simulated loads, tuning took load changes for oscillation, kept lowering the gain, and let the simulated Mac run hotter than fixed gains did. Windlet therefore uses fixed gains. The comparison is a test, `SelfTuningComparisonTests`.

## Sessions

- The app owns the session. It renews a 10-second lease every one to two seconds. If it quits, crashes or hangs, the service returns the fans.
- Everything in the app runs on its main thread on purpose. If the interface hangs, so do the renewals.
- There is one session at a time. A second app, for example of another user, is refused.
- The tool cannot own a session. `windlet adaptive` leaves a request, which the app of the same user picks up. `windlet system` works directly and without the app.
- Only the person at the screen can start a session. Switching users ends it.
- Every renewal carries a rising number. Late, repeated and foreign ones are refused, and an expired session cannot be revived.

## Returning the fans

A return is a small state machine of its own. It writes to every fan that has not come back, reads them all, and is done only when two looks at least half a second apart find every fan in automatic mode. If that fails after five attempts, the report says so, no new session can start, and slower attempts continue for about five minutes.

Before the first write of a session, the service saves a record that it has the fans. A service that starts and finds such a record from the same boot returns the fans before it accepts any connection.

## Concurrency

`ControlService` is an actor on a serial queue of its own, and none of its methods suspends. A command therefore always sees a finished state, never one in the middle of a change. Blocking hardware calls block only this queue.

A blocked queue cannot supervise itself. A separate thread watches a heartbeat and ends the process if the loop has been silent for 8 seconds. Status requests are answered from a snapshot outside the actor, with the age of the reading, so clients can tell that something is stuck.

## Why Swift

macfan's daemon was written in Rust. Windlet uses Swift for everything, for these reasons:

- The service has to use SMAppService, NSXPCConnection and code-signing requirements, which are native here and would need a bridge elsewhere.
- App, tool, service and simulation share one implementation of the reports, the protocol and the controller.
- A loop that runs every two seconds does not need a second runtime. The packaged app with all three programs is under 4 MB.

It has costs, too:

- Rewriting gives up the experience the old daemon had gathered on its author's Mac. The behaviors worth keeping were carried over with tests; see [migration.md](migration.md).
- Swift does not lay out structures like C. A Swift copy of the SMC message puts the field after a padded one three bytes too early. Windlet therefore writes the 80 bytes one by one. The only C in the repository is a declaration of that message, compiled for the tests, which compare both.
- Swift cannot import some IOKit macros. Their three values are written down once and compared with the header in the same tests.
- A Swift package does not produce an app bundle. `Scripts/package-app.sh` assembles and signs it in about a hundred lines. The alternative, an Xcode project, would have needed Xcode for the first run and a second description of the same targets. Nothing prevents adding one later.

## Left out on purpose

- **Custom fan curves.** They have to share every protection above, which should first prove itself on hardware.
- **More Mac models.** Each needs its own evidence for what its sensors mean.
- **Predictive models, profiles, remote control and automatic updates.**
