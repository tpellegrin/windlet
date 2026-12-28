# Windlet

Adaptive fan control for Apple silicon Macs.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/simulation-dark.png">
  <img src="docs/images/simulation-light.png" width="320" alt="The Windlet popover during a simulated session: Adaptive is on, the GPU is at 74 °C, the fans turn at about 2,600 and 2,700 RPM, a chart marks when Windlet took over, and a large button reads Return to System.">
</picture>

*The app running its built-in simulation. These readings come from a simulated Mac.*

During hours of GPU-heavy work, such as running a language model locally, you may prefer a cooler Mac and accept some noise. The rest of the time you want the fans to behave the way Apple intended. Windlet has a mode for each:

- **System** is the default. macOS controls the fans and Windlet only reads.
- **Adaptive** is a session you start. You choose a target temperature. When the Mac stays hot, Windlet takes over the fans and steers towards the target. When the Mac has cooled down, macOS gets them back.

## What works today

**Simulation and monitoring. Not fan control.** The code for controlling real fans is complete and tested against a simulated Mac, but it has never moved a real fan. It stays switched off until someone has validated it on hardware in a [supervised trial](docs/validation.md). There is nothing to download yet; you build Windlet yourself.

| Mac | Simulation | Monitoring | Fan control |
| --- | --- | --- | --- |
| 16-inch MacBook Pro, 2021, M1 Max (MacBookPro18,2) | Works | Works, checked on one machine with macOS 27.2 (26B123) | Not validated, switched off |
| Other Apple silicon Macs | Should work, not tried | Fan speeds only, not tried | Not supported |
| Intel Macs | Not supported | Not supported | Not supported |

What was checked, and how, is in [docs/validation.md](docs/validation.md).

## Try it

You need an Apple silicon Mac, macOS 13 or later, and Swift 6 from Xcode or from the Command Line Tools (`xcode-select --install`). You do not need an administrator password, a developer account or a Mac with fans.

```console
$ swift run windlet simulate
```

This runs 15 minutes of simulated inference in an instant, using the same controller and fan service a real session would use. Shortened output:

```
  time   hottest    fan 1      fan 2      in charge  what happens
  0:00                                               > Adaptive armed with a target of 70 °C
  4:30   GPU 71 °C  1,515 RPM  1,648 RPM  macOS      Adaptive starts after sustained heat above 73 °C.
  5:18                                               > Took over, asking for Fan 1 at 1,631 RPM, Fan 2 at 1,646 RPM
  7:30   GPU 70 °C  2,616 RPM  2,737 RPM  Windlet    Keeping the fan speed as it is.
  16:31  CPU 59 °C  1,499 RPM  1,517 RPM  Windlet    Cool again. macOS gets the fans back in 44 s.
  17:15                                              > Returning the fans to macOS. The Mac cooled down.
  17:15                                              > macOS has the fans, confirmed by reading both (0.5 s, 1 attempt)
```

`swift run windlet simulate --list` shows more scenarios, such as lost sensors, a stopped fan or a crashed app.

The menu bar app has the same simulation:

```console
$ swift run WindletApp --simulate
```

Choose **Start Adaptive**, then **Inference**. After about a minute Windlet takes over. **Cause a Problem** shows what happens when something breaks. Without `--simulate` the app monitors your own Mac.

`Scripts/package-app.sh` puts everything into a regular app, `build/development/Windlet.app`.

## Who controls the fans

**macOS does, unless you start Adaptive.** Opening Windlet, logging in, updating and monitoring never change a fan. A session does not survive quitting the app or restarting the Mac.

During a session, macOS keeps the fans until the Mac has been 3 °C above your target for 20 seconds without a break. It gets them back when the Mac has stayed 4 °C below the target for a minute. It also gets them back, usually within seconds, when

- you return to System, quit Windlet, switch users or unplug the power adapter (you can allow battery use),
- the Mac goes to sleep, which closing the lid normally makes it do. After waking, Adaptive waits for fresh heat,
- a sensor disappears, freezes or reports nonsense,
- a fan does not do what it was asked to do, or something else changes it,
- the app crashes or hangs.

**To return to System yourself,** use any of these:

- **Return to System** in the popover. It is on every screen, and ⌘R works too. The menu bar icon's context menu has it as well. While Adaptive only waits and macOS still has the fans, the button is called **End Adaptive**.
- `windlet system`
- Quit Windlet.

Each of them ends Adaptive and waits until both fans report that macOS has them. If one of the two cannot be confirmed, Windlet says so and keeps saying so.

**Quiet** lets the fans speed up more slowly and normally keeps them at or below 60 % of their range, or at what macOS already used if that was more. The app shows the limit for each fan in RPM. When the Mac gets very hot, Windlet uses full speed all the same.

**An administrator is needed for one thing:** fan control requires a small background service, which has to be allowed once in System Settings, under General > Login Items & Extensions. Windlet never asks for a password itself. Development builds do not offer the service at all.

## Command line

| Command | What it does |
| --- | --- |
| `windlet status` | Shows temperatures, fan speeds and who controls the fans |
| `windlet doctor` | Checks the Mac, its sensors, this build, and whether other fan tools are running |
| `windlet simulate [scenario]` | Runs the controller on a simulated Mac |
| `windlet record --for 10m >> readings.ndjson` | Writes the readings to a file, one JSON record every two seconds |
| `windlet summary readings.ndjson` | Sums them up and says what is missing |
| `windlet adaptive --target 70 --for 2h` | Asks the Windlet app to start a session, here with an end |
| `windlet system` | Gives the fans back to macOS and waits for confirmation |

Only `adaptive` and `system` ever change anything. `status`, `doctor` and `simulate` take `--json`. `record` only reads, sends nothing anywhere and starts no work; [docs/validation.md](docs/validation.md#2-record-a-baseline) shows how to use it. `windlet help` lists all options. From a checkout, type `swift run windlet` instead of `windlet`; in the packaged app the tool is at `Windlet.app/Contents/Helpers/windlet`.

```console
$ windlet status
Monitoring only: System

macOS controls the fans.

  CPU    73 °C      sensor Tp01
  GPU    61 °C      sensor Tg0D
  Fan 1  1,522 RPM  target 1,522 RPM, range 1,499 RPM to 5,348 RPM
  Fan 2  1,630 RPM  target 1,643 RPM, range 1,499 RPM to 5,776 RPM

Thermal pressure is nominal. Power: adapter.
Adaptive is not available. This is a development build. It can monitor and simulate, but not control fans.
```

| Exit code | Meaning |
| --- | --- |
| 0 | Done |
| 1 | The fans or sensors could not be read, or `doctor` found a problem |
| 2 | Wrong usage |
| 3 | Fan control is not available in this build or on this Mac |
| 4 | The Windlet app or its fan service refused, or did not do what was asked |
| 5 | It is not confirmed that Adaptive has ended and macOS has the fans |

There is no password and no `sudo`. The fan service recognizes the app and the command line tool by their code signatures and listens only to the person at the screen. `adaptive` needs the app to be running, because the app owns every session: if it goes away, so does the session.

## Limits

- **A target is a preference, not a ceiling.** With both fans at full speed a Mac can still get hotter than the target.
- Adaptive needs every temperature sensor. A GPU that is switched off because it has nothing to do gives no temperature, so a session can end early during work that only needs the CPU. How often that happens is not known yet.
- macOS and the chip protect themselves from overheating. Windlet does not touch that protection and does not replace it.
- Windlet does not keep the Mac awake. A sleeping Mac still wakes up in the background now and then, and your work goes on for a while. macOS keeps the fans then, and may end that phase early when the Mac gets warm. For long work without you, keep the Mac awake, for example with `caffeinate -i <command>`.
- Nobody has measured what Windlet does to noise, performance, battery life or fan wear. Simulated numbers say nothing about them.
- Apple does not document the interface to the fans. A macOS update can change it, so fan control is only ever enabled for combinations of Mac and macOS build that someone has validated.
- Software cannot guarantee that the fans are returned if the kernel or the hardware stops responding. [docs/safety.md](docs/safety.md) says what happens in each case.
- Custom fan curves, automatic updates and support for more Macs are not part of this version.

## If the fans do not calm down

1. End heavy work. That cools the Mac down whatever the fans do.
2. Open Windlet and choose **Return to System**, or run `windlet system`.
3. Run `windlet doctor`. It names other running programs that may control the fans.
4. If Windlet still cannot confirm the return, save your work, shut the Mac down and start it again.

## Privacy

Windlet does not use the network and collects nothing. Your settings are in `~/Library/Application Support/<bundle identifier>/settings.json`. The fan service writes its decisions to the macOS log on your Mac: temperatures, fan speeds and reasons, but no names or file paths.

## Uninstall

1. If you set up the fan service, open the ⋯ menu, choose **Fan Service…**, then **Remove Fan Service**. Windlet returns the fans first.
2. If you turned on **Open at Login** in the same menu, turn it off.
3. Quit Windlet and delete the app. Delete the settings folder named above if it exists.

A checkout that you only built and ran needs nothing but step 3. If the app is already gone and its fan service is not, switch the service off in System Settings under General > Login Items & Extensions, and restart the Mac.

## Coming from macfan

Windlet is a rewrite of [macfan](https://github.com/Jeamee/macfan) and does not use its settings or its daemon. Uninstall macfan first; Windlet will not take over while the old daemon runs. [docs/migration.md](docs/migration.md) explains how, and where each feature went.

## Contributing

`Scripts/check.sh` runs every check that CI runs: tests, app, command line tool, fan service, packaging and a simulated session. Start with [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/architecture.md](docs/architecture.md). What helps most is a validated Mac; [docs/validation.md](docs/validation.md) has the checklist. [docs/release.md](docs/release.md) describes how a release will be made.

Please report security problems privately, as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE). Windlet is based on [macfan](https://github.com/Jeamee/macfan), Copyright (c) 2026 Jeamee. The first controller, the order in which fans have to be switched and the first evidence for this Mac came from there.
