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

1. ends a session that has run out, and takes the next step of a return that is under way,
2. reads all required sensors and both fans,
3. assesses the sample: complete, on time, credible, still moving?
4. compares each fan it holds with what that fan has accepted, separately for mode, target and measured speed, and lets go if a fan has waited too long for a target,
5. asks the engine for a decision,
6. carries it out. Right before every single write it checks once more that the session is still valid and the decision less than 2 seconds old, and before a target also that the fan is in forced mode,
7. publishes a report for the app and the tool: readings, how many of the required sensors gave one, who has the fans, and when and why that last changed.

The order of the checks inside the engine is the safety policy. Lost trust returns the fans. Danger sends them to maximum. Uncertainty keeps them where they are. Only then does the target temperature matter.

A report keeps apart what Windlet has decided and what has come of it. `requestedRPM` is the decision, `commandedRPM` the last target the fan has accepted, `targetRPM` what the fan itself says its target is, and `actualRPM` how fast it turns. `check` sums that up: `pending` until the fan has accepted the target, `settling` until a reading has found it there, then `verified`. The app and the tool say "Maximum cooling" only once both fans are verified at it, and "Maximum cooling requested" until then.

A command, a lost connection or the news of sleep acts at once and does not wait for the next cycle. If something is due sooner because of it, `ServiceLoop` ends its pause early. Nothing else does that, so an idle service keeps its pace however often it is asked. A reading that is under way makes room for a command after the current hardware call, and a return never waits for sensors.

## The controller

A bounded proportional-integral controller works in *demand* from 0 to 1, which each fan translates into its own speed range. The gains and ramp limits come from macfan, which used them on the same Mac model.

| Behavior | Value |
| --- | --- |
| Gain, integral time | 0.08 per °C, 60 s |
| Fastest rise and fall | About 125 and 63 RPM per second |
| Smallest change worth a write | 50 RPM, or 300 RPM against the previous direction |
| Speed is kept after a rise | 20 s |
| Takes over | 3 °C above target for 20 s without a break, or 4 s when very hot |
| Returns the fans | 4 °C below target for 60 s at minimum speed, or 5 min at minimum speed |
| Repeated takeovers within 10 min | Each doubles the time before the next return, up to eight times |
| Quiet | Rises half as fast, up to 60 % of each fan's range, or up to what macOS already used if that was more |
| Maximum cooling, no ramp | 15 °C above target or 95 °C, whichever is lower, or serious thermal pressure. Quiet does not limit it |

Taking over starts from the cooling macOS already provides, so it never slows a fan down. The engine does not remember what it asked for. Every sample tells it which targets each fan has accepted, and only those count: for the smallest change, for the direction and for the 20 seconds after a rise. The integral stops growing while the output is limited. After a pause of more than 10 seconds the fans go back to macOS and the controller starts from scratch.

macfan also tuned its own gain while running. Compared on the same simulated loads, tuning took load changes for oscillation, kept lowering the gain, and let the simulated Mac run hotter than fixed gains did. Windlet therefore uses fixed gains. The comparison is a test, `SelfTuningComparisonTests`.

## Sessions

- The app owns the session. It renews a 10-second lease every one to two seconds. If it quits, crashes or hangs, the service returns the fans.
- Everything in the app runs on its main thread on purpose. If the interface hangs, so do the renewals.
- There is one session at a time. A second app, for example of another user, is refused.
- The tool cannot own a session. `windlet adaptive` leaves a request with the service, and the app of the same user says yes or no to it. The service then checks the request again, carries it out and records what came of it, all in one step. `windlet system` works directly and without the app.
- Only the person at the screen can start a session. Switching users ends it.
- Every stop, every wake and every new service begins an *epoch*, a random number that reports to the app contain. Starts and renewals have to name the current one. That is what makes a stop final: whatever was sent before it comes too late.
- The tool never learns the epoch. Its requests carry the time of the command instead, which `windlet` takes in its first statement from a clock that all processes of the Mac share and that goes on during sleep. The service remembers when it last carried out something that settles requests: a stop, a wake, its own start, the beginning or end of a session, a change of user, or the app going away. A request made before that, or at the same moment, does not count, whether it was already waiting or is only just arriving. The same holds for one older than ten seconds or older than another one that has already arrived. Times from the future are not valid.
- So the order is that of the service. A command given after someone has chosen System, but before the service has heard of it, is refused as well, and the person has to repeat it. Nothing covers the time before the first statement, for example while macOS checks a program that has just been downloaded.
- After a wake the session is still there, but macOS keeps the fans until the app has renewed it with the new epoch.
- macOS tells the service when the Mac stops being fully awake and when it is again. Work in the background in between is not announced, and neither is the sleep after it. A service that is started in between therefore counts the Mac as asleep until the full wake. [validation.md](validation.md#sleep) says how this is known.
- Every renewal carries a rising number. Late, repeated and foreign ones are refused.
- `Session.expiry(at:)` is the only rule about time. It is asked at each deadline, for each message and before each write. An expired session cannot be revived.

## Returning the fans

A return is a small state machine of its own, `Handoff`. It writes to every fan that has not come back, reads them all, and is done only when two looks in a row, at least half a second apart, find that macOS has every fan. Fans report that as mode 0 or, at rest, as mode 3; `FanMode.belongsToMacOS` is the one place that decides it, and [validation.md](validation.md#fan-modes) says how much is known about these values. If the return fails after five attempts, the report says so, no new session can start, and slower attempts continue for about five minutes.

For each fan, `Handoff` keeps three things apart: that a command was tried, that the firmware accepted it, and that macOS was seen with the fan afterwards. They decide who may be written to:

| Accepted | Seen back since | Forced now | |
| --- | --- | --- | --- |
| No | – | Yes | Nobody but Windlet can have done that. The attempts go on |
| Yes | No | Yes | The same. The command may need time, or be ignored |
| Yes | Yes | Yes | Contested. Another app may have the fan, or the look was wrong. Windlet only watches |
| Any | Any | No | Nothing to write. It takes two such looks at every fan in a row to end the return |

A complete reading between two looks can contradict them, but it does not count as one of the two.

"The fans are with macOS" and "Adaptive is over" are two statements. The app and the tool say the second one only after the service has answered the stop.

Before the first write of a session, the service saves a record that it has the fans. A service that starts and finds such a record begins with the return before it accepts any connection. It looks first and writes only to fans that are not back yet. As soon as a fan has been seen back after an accepted return, the record says that as well, so a new process treats a contested fan the way the old one did. Records of earlier versions lack this field, and earlier versions ignore it; both mean that every fan is Windlet's. If the service cannot write or read, the record stays, and so does the fault in every report. A record is ignored only if it certainly comes from before the last restart of the Mac.

## When the service runs

launchd starts the service when the Mac starts, when the app or the tool connects, and after a crash. It ends by itself half a minute after the last client has gone, but never with a session or with a return that is not confirmed. After an update it does so even while an app is connected, so that the next connection reaches the new program. That is why nobody has to restart anything after replacing the app.

## Concurrency

`ControlService` is an actor on a serial queue of its own, and none of its methods suspends. A command therefore always sees a finished state, never one in the middle of a change. Blocking hardware calls block only this queue.

A blocked queue cannot supervise itself. A separate thread watches a heartbeat and ends the process if the loop has been silent for 8 seconds. Status requests are answered from a snapshot outside the actor, with the age of the reading, so clients can tell that something is stuck.

## Why Swift

macfan's daemon was written in Rust. Windlet uses Swift for everything, for these reasons:

- The service has to use SMAppService, NSXPCConnection and code-signing requirements, which are native here and would need a bridge elsewhere.
- App, tool, service and simulation share one implementation of the reports, the protocol and the controller.
- A loop that runs every two seconds does not need a second runtime. The packaged app with all three programs takes about 4 MB.

It has costs, too:

- Rewriting gives up the experience the old daemon had gathered on its author's Mac. The behaviors worth keeping were carried over with tests; see [migration.md](migration.md).
- Swift does not lay out structures like C. A Swift copy of the SMC message puts the field after a padded one three bytes too early. Windlet therefore writes the 80 bytes one by one. The only C in the repository is a declaration of that message, compiled for the tests, which compare both.
- Swift cannot import some IOKit macros. Their three values are written down once and compared with the header in the same tests.
- A Swift package does not produce an app bundle. `Scripts/package-app.sh` assembles and signs it in about a hundred lines. The alternative, an Xcode project, would have needed Xcode for the first run and a second description of the same targets. Nothing prevents adding one later.

## Left out on purpose

- **Custom fan curves.** They have to share every protection above, which should first prove itself on hardware.
- **More Mac models.** Each needs its own evidence for what its sensors mean.
- **Predictive models, profiles, remote control and automatic updates.**
