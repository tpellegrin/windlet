# Coming from macfan

Windlet started as a copy of [macfan](https://github.com/Jeamee/macfan) at commit [`9f11efc`](https://github.com/Jeamee/macfan/tree/9f11efc4f1d350473342da4798217be2129b124c) and is now a complete rewrite in Swift. macfan's MIT license and copyright notice are unchanged in [LICENSE](../LICENSE) and travel with every packaged app.

## Retire the old daemon first

Two programs that both set fan speeds work against each other. Windlet does not take over while a program called `macfan` runs, and it never stops or removes one for you. `windlet doctor` tells you whether it is running.

1. Quit MacFan in the menu bar. Turn off its login item first if you used it.
2. In your old macfan checkout, run its own uninstaller. It stops the daemon, which returns the fans to macOS:

   ```sh
   sudo bash deploy/uninstall.sh
   ```

   Without that checkout, do the same by hand:

   ```sh
   sudo launchctl bootout system/com.macfan.daemon
   sudo rm /Library/LaunchDaemons/com.macfan.daemon.plist /usr/local/bin/macfan
   ```

   Very early versions used the name `com.jun.macfan` instead of `com.macfan.daemon`.
3. Check with `windlet status` that macOS controls the fans.
4. Delete what is left, if you like: `~/Applications/MacFan.app`, `~/.config/macfan` and `/Library/Logs/macfan.log`.

Windlet does not read the old settings. A target below 60 °C is not available any more, and whether macfan was on or off is deliberately not carried over.

## Where everything went

| macfan | Windlet | Why it changed |
| --- | --- | --- |
| `macfan status` | `windlet status` | |
| `macfan target 65` | The target slider, or `windlet adaptive --target 65` | 60 to 85 °C instead of 45 to 90. On the reference Mac, light use alone reaches 62 to 74 °C, so lower targets would mean fans that never rest |
| `macfan on` | **Start Adaptive**, or `windlet adaptive` | A session with an owner replaces a permanent switch |
| `macfan off` | **Return to System**, or `windlet system` | Works without readable settings, and waits until the fans confirm it |
| `sudo macfan auto` | `windlet system` | No `sudo` |
| `sudo macfan set <fan> <rpm>` | Dropped | A fixed speed knows nothing about temperature, and nobody would be there to undo it |
| `macfan probe` | `windlet doctor` | Listing arbitrary SMC keys is not a feature users need, and Windlet avoids generic SMC access |
| `~/.config/macfan/config.toml`, read by root | `settings.json`, read by the app only | A root process should not depend on a file any program of the user can change |
| Menu bar app that runs `macfan` and reads its output | App and tool use the same typed reports | Text for people is not an interface |
| Temperature in the menu bar, open at login | Kept | |
| Open log | Dropped | Decisions are in the macOS log, and the current one is always on screen |
| `install.sh` and `uninstall.sh` with `sudo` | Approval in System Settings, **Remove Fan Service** | No scripts that run as root |
| Chinese interface and comments | English | One language for the maintained project |

### Control

| macfan | Windlet | Why it changed |
| --- | --- | --- |
| Holds the fans as long as it is enabled | Takes over after sustained heat, returns them after cooling down | At idle, macOS can stop the fans. Forced fans cannot turn slower than their minimum |
| Hottest of all `T*` values between 10 and 120 °C | Ten CPU and four GPU sensors, all of them required | On the reference Mac 247 keys start with `T`, many are not chip temperatures, and a lost sensor went unnoticed |
| Proportional-integral control, gain 0.08, 60 s | Kept, with the same values | |
| At most +250 and −125 RPM per step | Kept, per second instead of per step | A late step no longer changes the speed of the ramp |
| Ignores changes below 50 RPM | Kept. Reversing takes 300 RPM, and the speed is held for 20 s after a rise | In simulation this avoids most changes of direction |
| Tunes its own gain | Dropped | Did worse than fixed gains on changing loads; see `SelfTuningComparisonTests` |
| Target +10 °C on battery | Pauses on battery, or runs with the same target if you allow it | There was no evidence for the offset |
| Starts from the measured fan speed | Kept, and also considers the speed macOS is heading for | Taking over never slows a fan down |
| Switches a fan to manual mode before setting its target | Kept | macfan's author found that the target is overwritten otherwise |
| Resets the integral after sleep | Returns the fans before sleep and starts afresh | |
| Exits after three failed readings and is restarted | Returns the fans within 4 s and stays running | A restart does not repair a sensor |
| Returns the fans on every orderly exit | Kept, and also after a crash, from a record written before the first change | |
| Reads the power source from `pmset` every 30 s | Asks macOS directly and is notified | The service starts no other programs |
| Number formats of Intel Macs | Dropped | They cannot be tested here, and Windlet supports Apple silicon only |

## The problems that led to the rewrite

The old daemon was run against a simulated SMC, which showed the behavior in the second column. The numbers come from that run, not from a real Mac. They were not measured again for Windlet, but the code explains each of them. Windlet repeats every situation as a test.

| Situation | macfan | Windlet | Test |
| --- | --- | --- | --- |
| Cold start at 40 °C with stopped fans | Forced both fans to their minimum speed | Leaves them alone | `coldStartLeavesStoppedFansAlone` |
| A sensor at 95 °C disappears, one at 32 °C remains | Lowered both requests from 2,749 to 1,499 RPM | Returns both fans within 4 s | `losingAHotGroupIsNotCooling` |
| A fan accepts its target but does not turn | Still requested 5,249 RPM after 30 s | Returns both fans within 15 s | `detectsAFanThatDoesNotTurn` |
| The settings become unreadable or disappear while control is off | Switched itself on at 65 °C, and `off` could fail | Stays with macOS, and returning always works | `SettingsTests` |

One part of macfan lives on as code: its self-tuning, ported into the test that compares it with fixed gains. Everything else was written anew, with macfan as the reference for behavior.
