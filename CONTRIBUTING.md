# Contributing

Bug reports, measurements from other Macs, and pull requests are welcome.

## Set up

You need an Apple silicon Mac with macOS 13 or later and Swift 6, from Xcode or the Command Line Tools. There are no other dependencies.

| Command | What it does |
| --- | --- |
| `Scripts/check.sh` | Everything CI runs. Creates `build/development/Windlet.app` |
| `Scripts/check.sh --output build/next` | The same, and leaves an app you are using alone |
| `Scripts/check.sh --quick` | Tests only |
| `Scripts/swift-test.sh --filter FanFaultTests` | Some of the tests |
| `swift run windlet simulate --list` | The scenarios of the simulation |
| `swift run WindletApp --simulate` | The app on a simulated Mac |

Use `Scripts/swift-test.sh` instead of `swift test`. With the Command Line Tools alone, a plain `swift test` does not find the testing macros.

`WINDLET_SCREENSHOTS=<folder> Scripts/swift-test.sh --filter RenderingTests` saves a picture of every situation in the app, light and dark. The pictures in the README come from there.

## Rules that are not up for negotiation in a pull request

- Tests, previews, scripts and CI never write to a real fan.
- The code that can write stays in `WindletPrivileged` and is linked into `windletd` only.
- Clients cannot name SMC keys, fan speeds, files or commands.
- No runtime switch, environment variable or debug build unlocks fan control.
- When in doubt, return the fans, and say so.

A change to a safety rule needs a test that fails without it. Text in the app, the tool and the documentation claims only what the build has shown.

## Where things are

[docs/architecture.md](docs/architecture.md) explains the modules and one control cycle. Decisions belong in `WindletCore`, which has no I/O and no clock and is the easiest part to test. New failure modes start in `SimulatedMac.Faults`.

## Another Mac model

Reading is easy to add, controlling is not. A `ModelProfile` needs evidence for what each sensor means, for example how it reacts to CPU and to GPU work, in the same form as in [docs/validation.md](docs/validation.md). Fan control additionally needs the complete operator checklist from that document.

`windlet doctor --json` and a recording made with `windlet record` are a good start for a report. They contain the Mac model, macOS version, readings and the names of running programs that look like fan tools, but no serial number and no user name.

By contributing you agree that your work is published under the [MIT license](LICENSE).
