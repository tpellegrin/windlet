# Validation

What has been checked, what has not, and how an operator can check the rest.

| Area | State |
| --- | --- |
| Reading temperatures and fans on a MacBookPro18,2 | Checked on one machine, read-only |
| Controller, faults, sessions, recovery | Tested against a simulated Mac |
| XPC protocol, refusals, lost and silent connections | Tested with real XPC connections inside one process |
| App, command line tool, packaging | Tested as an unsigned development build |
| **Signing, notarization, registering the service, launchd** | **Pending.** Needs a developer account |
| **Code-signing checks between separately signed programs** | **Pending.** Needs a signed build |
| **Every write to a real fan** | **Pending.** Needs the supervised session below |

## Read from hardware

Observed on 24 December 2026 on one 16-inch MacBook Pro (MacBookPro18,2, M1 Max) with macOS 27.2 (26B123) and firmware mBoot-20457.41.3. Nothing was written.

**Messages.** The 80-byte layout was compared with what the C compiler produces for the same declaration: key at 0, size at 28, type at 32, result at 40, command at 42, payload at 48. The tests repeat this comparison.

**Fans.** Two fans. Actual speed, target, minimum and maximum are 32-bit floats, the mode is one byte.

| | Minimum | Maximum | Idle target |
| --- | --- | --- | --- |
| Fan 1 | 1,499 RPM | 5,348 RPM | 1,522 RPM |
| Fan 2 | 1,499 RPM | 5,776 RPM | 1,643 RPM |

- In automatic mode the measured speed stayed within 37 RPM of the target (208 samples, median 7, 95 % within 23). Windlet accepts 200 RPM or 10 %, whichever is more.
- A change from about 1,520 to 4,800 RPM took 4 to 5 seconds. Windlet allows 10.

**Sensors.** 247 keys start with `T`. Many of them are not chip temperatures. Windlet uses 14 whose meaning is supported by three observations:

| | Ten CPU sensors | Four GPU sensors |
| --- | --- | --- |
| Rise under a CPU load | 17 to 27 °C | 7 to 8 °C |
| Rise under a GPU load | 10 to 15 °C | 24 to 26 °C |
| Label in [Stats](https://github.com/exelban/stats) for the M1 generation | CPU | GPU |

None of them repeated a value in more than 100 readings one second apart, so a value that stands still for 10 seconds counts as frozen. The highest readings were 95 °C for the CPU and 92 °C for the GPU. That is where the 95 °C limit for maximum cooling comes from. It describes this Mac under normal load. It is not a hardware limit.

**What this does not show.** One machine, one day, one macOS build. During part of the load runs another fan utility on this Mac raised the fan speeds, so the temperatures say little about macOS's own fan control.

## Results from the simulation

These numbers describe the controller, not a Mac. The simulated heat, noise and fans are plausible inventions. They say nothing about real temperatures, noise, fan life or battery life.

`windlet simulate <scenario> --seed <n> --json`, seeds 1 to 5:

| | `inference` | `builds` | `idle` |
| --- | --- | --- | --- |
| Simulated time | 23 min | 32 min | 60 min |
| Fans held by Windlet | 12 min | 17 to 18 min | 0 |
| Takeovers | 1 | 3 | 0 |
| Speed changes | 26 to 34 | 142 to 154 | 0 |
| Changes of direction | 5 to 9 | 9 to 15 | 0 |
| Longest confirmed return | 0.5 s | 0.5 s | – |

The tests also require, in longer runs:

- 90 minutes of inference: one takeover, the hottest sensor within 4 °C of the target once settled, fewer than 150 speed changes per hour.
- A mixed workday of three hours: at most three takeovers, fans with macOS for more than half of the time.
- Two hours around the starting temperature: at most five takeovers. Three idle hours: no write at all.
- Random work with random faults: every promise in [safety.md](safety.md) holds after every control cycle. `WINDLET_SEEDS=300 Scripts/swift-test.sh --filter Fuzz` runs a longer version.

The tests themselves were tested once: 49 deliberate mistakes in the safety rules, the protocol, the app and the tool were built one at a time. The tests noticed 45. Three of the others led to new tests. The fourth was a duplicate check, which was removed.

## Supervised validation on a MacBookPro18,2

**All steps below are pending.** Nobody has done them yet.

This needs a Mac you can afford to restart, about three hours, and a certificate from a developer team. The supervised build runs only on the combinations in `Compatibility.supervisedCandidates`, now MacBookPro18,2 with macOS build 26B123. If your Mac has another build, add it there first. That it takes a code change is intended.

### Stop at once if

- Windlet says that a return is not confirmed and trying again does not help within a minute,
- a fan stops, exceeds its maximum or makes a sound you do not know,
- what you hear or measure differs from what Windlet shows,
- the hottest reading is more than 5 °C above the highest one in your own baseline for the same work,
- something happens that you cannot explain.

To stop: **Return to System**, or `windlet system`, or quit Windlet. If the fans still do not follow, save your work and shut the Mac down.

### 1. Prepare

| Step | Expected | Result |
| --- | --- | --- |
| Quit every other fan tool and stop its background helper. A tool that is quiet at idle may wake up under load | `windlet doctor` names none | pending |
| Connect the power adapter, put the Mac on a hard surface, save your work | | pending |
| `windlet doctor` | No problem. Model, macOS build and both speed ranges as above | pending |

### 2. Record a baseline, read-only

| Step | Expected | Result |
| --- | --- | --- |
| `while sleep 2; do windlet status --json; done >> baseline.json` during 10 idle minutes, 15 minutes of your usual heavy work, and 10 minutes of cooling down | macOS controls the fans throughout | pending |
| Note the highest CPU and GPU reading and the highest fan speeds | Needed for the stop rule above | pending |

### 3. Build and set up

```sh
security find-identity -v -p codesigning
Scripts/package-app.sh --kind supervised --identifier com.example.windlet --sign "Apple Development: …"
Scripts/check-package.sh build/supervised/Windlet.app
```

| Step | Expected | Result |
| --- | --- | --- |
| Use an identifier of your own and check the package | No problems | pending |
| Move the app to `/Applications` and open it. **Set Up Fan Service…**, then allow it in System Settings | macOS asks for an administrator. If it refuses to register the service, notarize the app first, as for a release | pending |
| `launchctl print system/<identifier>.service` | Program path inside the app, the spawn constraint is listed | pending |
| `windlet status` with the tool inside the app | "Fan service: System", no fan has changed | pending |
| Copy the tool elsewhere, `codesign --force --sign -` the copy, run `status` and `adaptive` with it | Reads directly, offers no control | pending |

### 4. First takeover

| Step | Expected | Result |
| --- | --- | --- |
| Target 60 °C, light work. **Start Adaptive…**, confirm that you are present | "Waiting" first. After sustained heat, both fans are taken over | pending |
| Compare both fans with their targets for five minutes | Each within 10 %, neither slower than before the takeover | pending |
| **Return to System** | Both fans automatic within 1 s. `windlet system; echo $?` prints the confirmation and 0 | pending |
| Repeat three times, once each with ⌘R, `windlet system` and quitting | The same | pending |

### 5. Ordinary work

| Step | Expected | Result |
| --- | --- | --- |
| Your heavy work for 30 minutes at 75 °C | Settles near the target without audible hunting. The session ends by itself after 30 minutes | pending |
| Builds, and a video call | No surprises. Note what you hear | pending |
| End the work and wait 30 minutes | Fans return after a minute or a few of cooling down, and stay with macOS | pending |

### 6. Interruptions, each while Windlet has the fans

| Step | Expected | Result |
| --- | --- | --- |
| Close the lid for five minutes | Fans returned before sleep. "Waiting" afterwards | pending |
| Unplug the power adapter | Returned within 3 s | pending |
| Switch to another user | Returned within 3 s | pending |
| `kill -9` the app | Returned within 1 s | pending |
| `kill -STOP` the app, later `kill -CONT` | Returned within 11 s. The app then shows System | pending |
| `sudo kill -9` windletd | Returned after launchd has started it again, at most about 10 s | pending |
| Set one fan with another fan tool | Windlet lets go of both within 3 s and does not come back | pending |
| Restart the Mac from the Apple menu | Both fans automatic after the restart | pending |

### 7. Remove

| Step | Expected | Result |
| --- | --- | --- |
| **Fan Service…** > **Remove Fan Service** while Windlet has the fans | Fans returned first, then the service is gone from `launchctl print system/<identifier>.service` | pending |
| `sudo ls /var/db/<identifier>.service` | Does not exist | pending |
| `log show --last 1d --predicate 'subsystem == "<identifier>.service"'` | Matches your notes. Keep it with the results | pending |

## Enabling a release

A completed checklist, with notes and log, is reviewed together with one code change: the combination moves into `Compatibility.validated`. Until then a release build monitors but does not control fans, on any Mac. Every new macOS build is a new combination.

```sh
Scripts/package-app.sh --kind release --identifier <identifier> --sign "Developer ID Application: …"
Scripts/check-package.sh build/release/Windlet.app
ditto -c -k --keepParent build/release/Windlet.app Windlet.zip
xcrun notarytool submit Windlet.zip --keychain-profile <profile> --wait
xcrun stapler staple build/release/Windlet.app
spctl --assess --type execute --verbose=2 build/release/Windlet.app
```
