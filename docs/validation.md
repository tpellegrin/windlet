# Validation

What has been checked, what has not, and how to check the rest.

| Area | State |
| --- | --- |
| Reading temperatures, fans and fan modes on a MacBookPro18,2 | Checked on one machine, read-only |
| Controller, faults, sessions, stops, sleep, recovery | Tested against a simulated Mac |
| How long a return takes | Measured with the real control loop and simulated fans; see [safety.md](safety.md) |
| XPC protocol, refusals, lost and silent connections | Tested with real XPC connections inside one process |
| App, command line tool, packaging | Tested as an unsigned development build |
| The script for a release | Tested with stand-ins for Apple's tools; see [release.md](release.md) |
| **Signing, notarization, registering the service, launchd** | **Pending.** Needs a developer account |
| **Code-signing checks between separately signed programs** | **Pending.** Needs a signed build |
| **Every write to a real fan** | **Pending.** Needs the supervised trial below |

Steps 1 and 2 only read, and you can do them today. Steps 3 to 10 are for the *operator*: the person who signs the build, allows the service as an administrator and sits in front of the Mac. Nothing in this repository does these steps for you.

## Read from hardware

Observed on 24 December 2026 on one 16-inch MacBook Pro (MacBookPro18,2, M1 Max) with macOS 27.2 (26B123) and firmware mBoot-20457.41.3, using unsigned development builds. Their revision was not noted; `windlet record` now writes it into every recording. Nothing was written to the hardware.

**Messages.** The 80-byte layout was compared with what the C compiler produces for the same declaration: key at 0, size at 28, type at 32, result at 40, command at 42, payload at 48. The tests repeat this comparison.

**Fans.** Two fans. Actual speed, target, minimum and maximum are 32-bit floats, the mode is one byte.

| | Minimum | Maximum | Target while turning, light work | Target at rest, below 55 °C |
| --- | --- | --- | --- | --- |
| Fan 1 | 1,499 RPM | 5,348 RPM | 1,522 RPM | 0 |
| Fan 2 | 1,499 RPM | 5,776 RPM | 1,643 RPM | 0 |

- While macOS turned the fans, the measured speed stayed within 37 RPM of the target (208 samples, median 7, 95 % within 23). Windlet accepts 200 RPM or 10 %, whichever is more.
- A change from about 1,520 to 4,800 RPM took 4 to 5 seconds. Windlet allows 10.

**Sensors.** 247 keys start with `T`. Many of them are not chip temperatures. Windlet uses 14 whose meaning is supported by three observations:

| | Ten CPU sensors | Four GPU sensors |
| --- | --- | --- |
| Rise under a CPU load | 17 to 27 °C | 7 to 8 °C |
| Rise under a GPU load | 10 to 15 °C | 24 to 26 °C |
| Label in [Stats](https://github.com/exelban/stats) for the M1 generation | CPU | GPU |

None of them repeated a value in more than 100 readings one second apart, so a value that stands still for 10 seconds counts as frozen. The highest readings were 95 °C for the CPU and 92 °C for the GPU. That is where the 95 °C limit for maximum cooling comes from. It describes this Mac under normal load. It is not a hardware limit.

**A GPU that is switched off has no temperature.** When the GPU has nothing to do, it can be switched off. All four of its sensors then report exactly 9.2 °C, which Windlet does not take for a reading. During an hour in the following night, while the Mac worked in the background with the display off, that was so in 52 of 1,751 samples, for up to 12 seconds at a time. Before and after each gap the GPU was equally warm, within 3 °C. The CPU sensors never did this. Others know it as well: [macmon](https://github.com/vladkens/macmon/blob/main/src/metrics.rs) ignores values up to 10 °C, because some sensors read "a few °C" when unused, and the maker of [TG Pro](https://www.tunabellysoftware.com/blog/files/tg-pro-apple-silicon-m3-series-support.html) found that the GPU sensors of an M3 Max do not report at times of low usage.

**Still open** is whether it also happens while this Mac is fully awake, for example during a build with the display off. Windlet treats a GPU without readings like any lost group: the fans go back to macOS and the session ends. That is safe, but Adaptive would be of little use for such work. [Step 2](#2-record-a-baseline) finds out.

**What this does not show.** One machine, one day and the night after it, one macOS build. During part of the load runs another fan utility on this Mac raised the fan speeds, so the temperatures say little about macOS's own fan control.

### Fan modes

Apple documents none of these values. The first two rows were seen on the Mac above, the rest comes from other projects.

| Mode | Seen when | What Windlet makes of it |
| --- | --- | --- |
| 0 | Both fans turning under macOS | macOS has the fan |
| 3 | Both fans at rest with a target of 0, in all 120 readings over 40 minutes, at 48 to 55 °C, and in all 1,751 readings of an hour in the following night | macOS has the fan |
| 1 | Written by a program that takes the fan over | Something else has it, unless Windlet wrote it. Until a return is confirmed, nobody can tell |
| Anything else | Never here. Value 2 is reported as a manual mode of some Macs with a T2 chip | Unknown. Windlet does not take over, and confirms no return |

- [Stats](https://github.com/exelban/stats/blob/master/SMC/smc.swift) treats 0 and 3 as automatic in the same way. The [Linux driver](https://github.com/torvalds/linux/blob/master/drivers/hwmon/macsmc-hwmon.c) writes 1 to take a fan and 0 to give it back, which is also what Windlet does.
- The [notes of macos-smc-fan](https://github.com/agoodkind/macos-smc-fan/blob/main/docs/research.md) describe 3 as the state in which macOS's thermal management holds the fans. There, writing 1 worked at once on an M1 Pro. Some newer models first need a flag called `Ftst`. This Mac does not have that key, and Windlet does not use such unlocks on any Mac.
- **Still open, and only the trial can answer it:** whether this firmware lets a program take over fans that are at rest, or turning; which mode the fans report after a return; whether they ever report 1 again without another program; and how soon macOS steers them again. On an M4 Max, the same project measured 4 to 5 seconds for the last one.

### Sleep

A sleeping Mac works in the background now and then, with the display off, and programs run meanwhile. In the night after these observations, the Mac above did so ten times within two and a half hours. Its system log shows which changes the kernel announced to ordinary processes:

| Change | Capabilities in the log | Announced |
| --- | --- | --- |
| Fully awake, then no longer | 0xf to 0x9 | Yes, to 21 processes |
| Asleep, then at work in the background | 0 to 0x9 | No, in none of ten cases |
| At work in the background, then asleep again | 0x9 to 0 | No, in none of ten cases |
| Fully awake again | 0x9 to 0xf | Yes |

Apple's headers do not say so, but its published kernel source has the same rule, in [IOPMrootDomain.cpp](https://github.com/apple-oss-distributions/xnu/blob/main/iokit/Kernel/IOPMrootDomain.cpp). For Windlet it means that nobody would warn it before the sleep that ends a background phase, so it takes over no fans in one. A service that starts asks which it is, through the property `System Capabilities` of `IOPMrootDomain`. Apple does not document that either. Without the property, the service waits for a full wake.

## Results from the simulation

These numbers describe the controller, not a Mac. The simulated heat, noise and fans are plausible inventions. They say nothing about real temperatures, noise, fan life or battery life.

`windlet simulate <scenario> --seed <n> --json`, seeds 1 to 5:

| | `inference` | `builds` | `idle` |
| --- | --- | --- | --- |
| Simulated time | 23 min | 32 min | 60 min |
| Fans held by Windlet | 12 min | 17 to 18 min | 0 |
| Takeovers | 1 | 3 | 0 |
| Speed changes | 22 to 32 | 132 to 152 | 0 |
| Changes of direction | 1 to 7 | 9 to 13 | 0 |
| Longest confirmed return | 0.5 s | 0.5 s | – |

The tests also require, in longer runs:

- 90 minutes of inference: one takeover, the hottest sensor within 4 °C of the target once settled, fewer than 150 speed changes per hour.
- A mixed workday of three hours: at most three takeovers, fans with macOS for more than half of the time.
- Two hours around the starting temperature: at most five takeovers. Three idle hours: no write at all.
- Random work with random faults: every promise in [safety.md](safety.md) holds after every control cycle.
- Several failures at once, also at random: a fan that misses its targets while the Mac gets hot, a return that fails and looks as if it had worked, another app that takes the fans, a service that dies in between, and commands that arrive too late. These checks go by what was written to the simulated fans, not by what the service says about it.

`WINDLET_SEEDS=300 Scripts/swift-test.sh --filter Fuzz` runs longer versions of the last two.

**Would the tests notice a mistake?** In a copy of the code, 54 mistakes were made on purpose, one at a time: a return that counts after one look, a start that survives a stop, a time limit that is not checked before a write, a fan mode read wrongly, and so on. The tests missed 2 of the first 49. Both gaps now have a test, and each of the 54 makes at least one test fail. Later, 33 more followed, in the rules for missed targets, unclear returns and late commands. The tests missed 2 of them. One showed a gap, which now has a test. The other removes a check that a second one repeats, and without both of them the tests do fail. The random tests alone notice 20 of the 33. This says something about the tests. It says nothing about a real fan.

## What you can do now

Both steps only read. They need no certificate, no administrator and no fan service. Run all commands in this repository's folder.

### 1. Check the software

```sh
Scripts/check.sh --output build/final
WINDLET_SEEDS=300 Scripts/swift-test.sh --filter Fuzz
build/final/Windlet.app/Contents/Helpers/windlet doctor
```

| Look at | Expected | Result |
| --- | --- | --- |
| The end of `check.sh` | "All checks passed." | pending |
| The end of the longer random test | "Test run with 2 tests … passed" | pending |
| `doctor`, line **Build** | The revision you want to measure. `+changes` means that it contains uncommitted work | pending |
| `doctor`, line **Mac** | MacBookPro18,2 with 26B123. For anything else see [Another Mac or macOS build](#another-mac-or-macos-build) | pending |
| `doctor`, line **Sensors** | "14 of 14 sensors", changing as expected. If only the GPU sensors are missing, the GPU may be switched off at that moment; run it again | pending |
| `doctor`, line **Fan control** | "macOS controls the fans." | pending |
| `doctor`, line **Other tools** | "No running program looks like a fan tool" | pending |

Quit the fan tools that `doctor` names and stop their background helpers, in the way their makers describe or by switching them off in System Settings under General > Login Items & Extensions. A tool that is quiet at idle may wake up under load. Killing a helper does not help, because launchd may start it again.

### 2. Record a baseline

This records how the Mac cools itself, so that you can tell later what Windlet changed. `windlet record` writes one line of JSON every two seconds. It reads the fans itself, never contacts the fan service, sends nothing anywhere and starts no work. You start and stop the work by hand.

```sh
W=build/final/Windlet.app/Contents/Helpers/windlet
mkdir -p ~/windlet-trial
```

1. Connect the power adapter, open the lid, put the Mac on a hard surface and leave it alone for a while. Then:

   ```sh
   caffeinate -di $W record --label idle --for 10m >> ~/windlet-trial/baseline.ndjson
   ```

2. Start your usual heavy work. Then:

   ```sh
   caffeinate -di $W record --label work --for 15m >> ~/windlet-trial/baseline.ndjson
   ```

3. End the work. Then, right away:

   ```sh
   caffeinate -di $W record --label cooldown --for 10m >> ~/windlet-trial/baseline.ndjson
   $W summary ~/windlet-trial/baseline.ndjson
   ```

4. One question about the GPU is [still open](#read-from-hardware). Start work that needs only the CPU, such as a long build, and record into a file of its own. As soon as it records, turn the display off, for example with `pmset displaysleepnow` in a second Terminal window:

   ```sh
   caffeinate -i $W record --label "display off" --for 15m >> ~/windlet-trial/display-off.ndjson
   $W summary ~/windlet-trial/display-off.ndjson
   ```

`caffeinate -i` only keeps the Mac from falling asleep while it records, and `-d` does the same for the display. Control-C ends a recording early; what it has written stays usable. Keep the files outside this folder, because a signed build is only made from a folder without uncommitted files.

| Look at, for each part of the baseline | Expected | Result |
| --- | --- | --- |
| Last line of the summary | "Nothing speaks against using it as a baseline." Otherwise it names the reason: missing readings, a gap, a running fan tool, another power source. Remove the reason and record again, into a new file | pending |
| In charge | macOS 100 % | pending |
| Fan modes | Only `automatic` and `system` | pending |
| Highest CPU and GPU reading during `work` | Write them down. The stop rule below needs them | pending |
| Highest speed of each fan during `work` | Write them down | pending |
| `display-off.ndjson` | Nothing missing. If `gpu` is missing at times, the GPU was switched off. That is no defect, but Adaptive would end a session at such a moment. Then keep the recording and leave the display on during the trial. Before Windlet can be of use for such work, that rule needs a separate, reviewed decision | pending |

Recordings name the revision, build profile, model and macOS build they come from. `windlet summary` says so if you give it recordings that differ in one of them. Do not put such numbers into one table.

## Supervised trial, for the operator only

**All steps below are pending.** Nobody has done them yet, on any Mac.

A supervised build controls fans only on the combinations in `Compatibility.supervisedCandidates`, now MacBookPro18,2 with macOS build 26B123. A session has to be started in the app, by someone who confirms to be there, and ends after 30 minutes at the latest. No setting changes that.

Plan most of a day. Every step ends with the fans back in the hands of macOS, so you can stop after any of them and go on another day, as long as the revision and the macOS build stay the same.

### Do not start unless

| Condition | Result |
| --- | --- |
| The changes are reviewed and committed, and `git status --porcelain` prints nothing | pending |
| Step 1 passed at exactly this revision, and the baseline of step 2 is clean | pending |
| `doctor` names no other fan tool, and no macOS update is waiting to install itself | pending |
| Your work is saved, and you can restart the Mac at any moment | pending |
| You stay at the Mac, hear both fans, and nobody else uses it, locally or remotely | pending |

### Stop at once if

- Windlet says that a return, or a stop, is not confirmed, and trying again does not help within a minute,
- a fan stops although it should turn, exceeds its maximum or makes a sound you do not know,
- what you hear or measure differs from what Windlet shows,
- the hottest reading is more than 5 °C above the highest one in your own baseline for the same work,
- something happens that you cannot explain.

Then the trial is over for this revision. Do not repeat the step to see whether it happens again. Return the fans as below, keep the log, write down what you saw, and go on only when the cause is found and fixed.

### If something goes wrong

**End the heavy work first.** That lowers the temperature whatever the fans do.

| What you see | What to do |
| --- | --- |
| You want out, for whatever reason | **Return to System** or ⌘R in the app, or `$W system`, or quit Windlet |
| "Return not confirmed" | Choose **Try Again** once, then run `$W system`. If it still is not confirmed after a minute, shut the Mac down. The same applies if Windlet says that another app may have a fan: during the trial there is none |
| "Stop not confirmed", or the service does not answer | Windlet keeps asking, and a working service ends the session within ten seconds anyway. A stuck one is ended after about eight and started again. Run `$W status` after a minute. If it does not say that macOS controls the fans, shut the Mac down |
| "Another app controls the fans" | Windlet has let go. Find the other program and quit it. If there is none, treat it like a return that is not confirmed |
| The fans stay loud or stand still, whatever Windlet says | Trust your ears. Shut the Mac down |
| The Mac no longer reacts | Hold the power button until the Mac is off |

**Shutting down:** choose Shut Down in the Apple menu and wait until the screen and the fans are off. Leave the Mac alone for a few minutes, with the lid open. After starting it again, run `$W status` before you open Windlet. It has to say that macOS controls the fans. The chip protects itself from overheating the whole time, by slowing down and in the end by switching off. Windlet has no part in that.

### 3. Sign and check the build

An *Apple Development* certificate is enough for the trial. Choose an identifier under your control. Set these four variables again in every new Terminal window:

```sh
ID=com.example.windlet
CERT="Apple Development: …"
APP=/Applications/Windlet.app
W=$APP/Contents/Helpers/windlet
```

```sh
security find-identity -v -p codesigning
Scripts/package-app.sh --kind supervised --identifier $ID --sign "$CERT"
Scripts/check-package.sh build/supervised/Windlet.app
for p in MacOS/Windlet MacOS/windletd Helpers/windlet; do codesign -d --verbose=4 build/supervised/Windlet.app/Contents/$p 2>&1 | grep -E '^(Identifier|TeamIdentifier|CDHash|Authority|Timestamp)=|flags='; done
plutil -extract SpawnConstraint json -o - build/supervised/Windlet.app/Contents/Library/LaunchDaemons/$ID.service.plist
```

| Look at | Expected | Result |
| --- | --- | --- |
| `check-package.sh` | "No problems", and the revision from step 1 | pending |
| Identifiers | `$ID`, `$ID.service`, `$ID.cli` | pending |
| Certificate | The same team three times, your certificate as the first authority, a timestamp, `runtime` among the flags | pending |
| Launch constraint | Your team and `$ID.service` | pending |
| The three CDHash values | Write them down. They say which programs you tried | pending |

Never start `windletd` yourself, least of all with `sudo`. Only launchd may.

### 4. Install and approve

There must be no other Windlet in `/Applications`. If there is, go through step 9 with it first.

```sh
ditto build/supervised/Windlet.app $APP
$W record --label "supervised idle" --for 2m >> ~/windlet-trial/trial.ndjson
$W summary ~/windlet-trial/trial.ndjson
open $APP
```

| Step | Expected | Result |
| --- | --- | --- |
| Compare the summary with `idle` in your baseline | Clean, and about as warm. If not, record a new baseline with this tool | pending |
| `launchctl print system/$ID.service` before you set anything up | "Could not find service" | pending |
| **Set Up Fan Service…** > **Set Up Fan Service** | The app says "Waiting for approval under Login Items in System Settings." | pending |
| Allow Windlet in System Settings, General > Login Items & Extensions | macOS asks for an administrator. Windlet itself never asks for a password. Then the app says "Allowed by an administrator." | pending |
| `launchctl print system/$ID.service` | `managed_by = com.apple.xpc.ServiceManagement`, the program is `Contents/MacOS/windletd`, the parent bundle is `$ID`, and the listed requirement names your team and `$ID.service` | pending |
| `$W status` | Begins with "Fan service: System", then "macOS controls the fans." No fan has changed | pending |
| `/usr/bin/log show --last 10m --predicate "subsystem == \"$ID.service\""` | "Starting (supervised validation build)". No line says that the Mac is not fully awake, because it is | pending |

Now look at the running service itself, while the app is open:

```sh
PID=$(pgrep -x windletd)
ps -o user=,pid=,comm= -p $PID
codesign --verify --verbose=2 $PID
codesign -d --verbose=4 $PID 2>&1 | grep -E '^(Identifier|TeamIdentifier|CDHash)='
```

| Look at | Expected | Result |
| --- | --- | --- |
| Owner | root | pending |
| Verification | "dynamically valid" and "valid on disk" | pending |
| CDHash | The one of `windletd` from step 3 | pending |

If macOS refuses to register the service, write down the message and go to step 9. It may want a notarized app, as for a release. Do not look for a way around it.

### 5. Who may talk to the service

`Scripts/service-probe.swift` knocks on both of the service's doors with an empty request, which changes nothing. Three copies of it differ only in their signature.

```sh
P=~/windlet-trial/probe
mkdir -p $P
swiftc -o $P/unsigned Scripts/service-probe.swift
cp $P/unsigned $P/stranger
cp $P/unsigned $P/tool
codesign --force --options runtime --sign "$CERT" --identifier $ID.stranger $P/stranger
codesign --force --options runtime --sign "$CERT" --identifier $ID.cli $P/tool
for p in unsigned stranger tool; do echo "== $p"; $P/$p $ID; done
$W status
```

| Program | Door for the app | Door for the tool | Result |
| --- | --- | --- | --- |
| `unsigned`, no team | refused | refused | pending |
| `stranger`, your team but an unknown name | refused | refused | pending |
| `tool`, signed like Windlet's own tool | refused | `ANSWERED`, with "malformed" | pending |
| `$W status` afterwards | | "Fan service: System" | pending |

The third line is what makes the first two count: it shows that the service was there and that only the signature decides.

```sh
cp $W $P/windlet
codesign --force --sign - $P/windlet
$P/windlet status
$P/windlet adaptive; echo "exit $?"
$W adaptive; echo "exit $?"
```

| Look at | Expected | Result |
| --- | --- | --- |
| The tool without your team, `status` | "Monitoring only: System". It reads the fans itself | pending |
| The tool without your team, `adaptive` | Refused, exit 3 | pending |
| The real tool, `adaptive` | Refused, because a validation build starts sessions only in the app. Exit 4 | pending |

Last, whether launchd really accepts no other program as the service. Quit Windlet and wait about half a minute, until `launchctl print system/$ID.service | grep state` no longer says `running`. Then the probe takes the service's place. Started without an identifier it prints one line and ends, so nothing happens even if launchd runs it. If macOS asks whether Terminal may change other apps, allow it for this test and take it back afterwards.

```sh
cp $P/unsigned $APP/Contents/MacOS/windletd
$W status
/usr/bin/log show --last 5m --predicate 'eventMessage CONTAINS "Launch Constraint Violation"'
rm -rf $APP
ditto build/supervised/Windlet.app $APP
$W status
```

| Look at | Expected | Result |
| --- | --- | --- |
| First `status` | "Monitoring only: System" | pending |
| Log | A violation that names `windletd` | pending |
| Second `status`, after putting the app back | "Fan service: System". If macOS wants the approval again, give it and note that | pending |

**Any other result in steps 3 to 5 ends the trial here.** Go to step 9.

### 6. First takeover, with light work

Open three Terminal windows and set the four variables in each. The first one shows what the service decides, the second one records, the third one holds your way out, typed and ready:

```sh
/usr/bin/log stream --info --predicate "subsystem == \"$ID.service\"" | tee -a ~/windlet-trial/service.log
```

```sh
caffeinate -di $W record --label "first takeover" >> ~/windlet-trial/trial.ndjson
```

```sh
$W system; echo "exit $?"
```

| Step | Expected | Result |
| --- | --- | --- |
| `$W status --json \| grep '"mode"'` | `system` if the fans rest, `automatic` if they turn. Write down which | pending |
| Target 60 °C. **Start Adaptive…**, tick that you are present, **Start Supervised Session** | "Adaptive, waiting" and "macOS controls the fans." The app says when the session ends. No fan changes | pending |
| Light work, until the hottest reading has been above 63 °C for 20 seconds without a break | The log says "Took over", and which speed it asks of each fan. Both fans follow within ten seconds | pending |
| Compare both fans with their targets for five minutes, with `$W status` | Each within 10 % of its target, neither slower than before the takeover | pending |
| **Return to System** | The log says "macOS has the fans, confirmed by reading both" and how long each step took. The goal is a confirmation within 1 s | pending |
| `$W system; echo "exit $?"` | "Adaptive is off. macOS controls the fans, confirmed by reading both." and exit 0 | pending |
| Leave Windlet in System and record ten more minutes | The targets move by themselves again and do not stay at Windlet's last value. When the Mac is cool, the fans rest | pending |

The last line matters most. A fan that reports the right mode but keeps Windlet's target is not back with macOS: stop.

**If the fans refuse the takeover,** the log says that a fan did not accept the change or rejected a command, and Windlet returns both. That is a valid result and the end of the trial. Windlet has no other way to take over, and must not get one.

A return that is confirmed, but later than 1 s, is a result and no emergency. Write down the time and find out why before you go on.

Then repeat this step three times, ending it once with ⌘R, once with `$W system` and once by quitting Windlet. Start at least once with fans at rest and once with turning fans. Go on only if every line went as expected each time.

| Repetition | Fans before | Ended with | First write | All automatic | Confirmed | Result |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | pending | ⌘R | pending | pending | pending | pending |
| 2 | pending | `windlet system` | pending | pending | pending | pending |
| 3 | pending | Quit | pending | pending | pending | pending |

### 7. Ordinary work

| Step | Expected | Result |
| --- | --- | --- |
| Your heavy work for 30 minutes at 75 °C | Settles near the target without audible hunting. The session ends by itself after 30 minutes, and the fans are returned although the work goes on | pending |
| The same with **Quiet** | Speeds up more slowly, and normally stays below the speeds shown under Options | pending |
| Builds, and a video call | No surprises. Note what you hear. If a session ends because the GPU sensors are missing, the GPU was switched off, see [above](#read-from-hardware). Note how often. It is a known limit and no reason to stop | pending |
| End the work during a session and wait 30 minutes | Fans return after a minute or a few of cooling down, and stay with macOS | pending |

### 8. Interruptions, each while Windlet has the fans

Use a target of 60 °C and light work. After every line, `$W system; echo "exit $?"` has to confirm the return with exit 0 before you go on.

| Step | Expected | Result |
| --- | --- | --- |
| Choose Sleep in the Apple menu, wake the Mac after five minutes | Returned before the Mac sleeps. Afterwards "Adaptive, waiting"; the fans are taken over only after fresh heat | pending |
| Close the lid for five minutes, without an external display | The same. With a display and the adapter connected the Mac stays awake with a closed lid, and so does the session. What counts is sleep | pending |
| Unplug the power adapter | Returned within 3 s. Waiting again after you connect it | pending |
| Switch to another user | Returned within 3 s. The session is over | pending |
| `kill -9 $(pgrep -x Windlet)` | Returned within 1 s | pending |
| `kill -STOP $(pgrep -x Windlet)`, after half a minute `kill -CONT $(pgrep -x Windlet)` | Returned within 11 s. The app then shows System and says why | pending |
| `sudo kill -9 $(pgrep -x windletd)` | The fans keep their speed until launchd has started the service again. Note two times from the log: from the kill to "Starting", which is up to launchd, normally at most about 10 s, and from there to the confirmation, goal 1 s | pending |
| Set one fan with another fan tool | Windlet lets go of both within 3 s and does not come back. Then return that fan in the other tool and quit it | pending |
| Restart the Mac from the Apple menu | Both fans with macOS after the restart. `$W status` says so before you open Windlet | pending |

macOS also wakes a sleeping Mac in the background, with the display off. It does not tell Windlet, which has to leave the fans alone until the Mac is fully awake. `pmset -g log | grep DarkWake` lists these phases. If one of them falls into your sleep test, `service.log` must not say "Took over" during it.

Do not try to provoke a return that fails or fans that stop answering. **Cause a Problem** in the simulation shows both. If one of them happens by itself, stop.

### 9. Remove, or roll back

This is also the way out of a trial that ended early. It is always allowed.

| Step | Expected | Result |
| --- | --- | --- |
| **Fan Service…** > **Remove Fan Service**. At the end of a complete trial, do it while Windlet has the fans | Fans returned first. Then `launchctl print system/$ID.service` says "Could not find service" | pending |
| `sudo ls /var/db/$ID.service` | "No such file or directory" | pending |
| Turn off **Open at Login** if you used it, quit Windlet and move the app to the Trash | Nothing named Windlet is left under Login Items & Extensions | pending |
| `build/final/Windlet.app/Contents/Helpers/windlet doctor` | "macOS controls the fans." No problem | pending |

If Windlet does not remove its service, because it cannot confirm the return: switch Windlet off under Login Items & Extensions, restart the Mac, check the fans with `windlet doctor` and delete the app then. To go back to an older revision, remove everything first and start again at step 3.

### 10. Keep the evidence

| | |
| --- | --- |
| Date and operator | pending |
| Revision and build profile | pending |
| CDHash of the app, the service, the tool | pending |
| Model, macOS build, firmware | pending |
| Energy Mode, room temperature, surface | pending |
| Highest baseline readings, CPU and GPU | pending |
| Confirmed returns: how many, median and longest time | pending |
| Time until launchd had restarted the service | pending |
| Recovery after that start, until confirmed | pending |
| Unexplained events | pending |

Fill in one such table, and one set of results above, for each combination of revision, build profile, model and macOS build. Never merge two.

Keep `baseline.ndjson`, `trial.ndjson` and `service.log` together with your notes. The recordings contain no user name, serial number or path, only the labels you typed and the names of fan tools. The log contains your identifier, and the signatures contain your name and team. Before you show anything to others, replace those, for example with `sed "s/$ID/<identifier>/g"`, and read through the result.

## Comparison with macOS

For the time after a completed trial. It answers whether Windlet is worth using, not whether it is safe.

| Label | Energy Mode | Windlet |
| --- | --- | --- |
| `automatic` | Automatic | System |
| `high-power` | High Power, where the Mac offers it | System |
| `balanced` | Automatic | Adaptive, 75 °C |
| `quiet` | Automatic | Adaptive, 75 °C, Quiet |

The Energy Mode is in System Settings under Battery. It has to be the same for `automatic`, `balanced` and `quiet`, or you compare power limits and not fan control. Note what `pmset -g | grep powermode` prints with each.

**Work.** Two kinds, each the same every time:

- *Inference:* one local model file, the same program version, prompt, context length, output length and seed, for 20 minutes. Note the tokens per second that the program reports.
- *Build:* one project at one revision with one toolchain, from an empty build folder, measured with `time` and repeated for 20 minutes. Note the median duration.

**Runs.** At least three for each condition and each kind of work, on the same Mac, in the same place, on the adapter, without other work. Change the order from round to round. With a fourth round, every condition has been in every place once and has followed every other one once.

| Round | First | Second | Third | Fourth |
| --- | --- | --- | --- | --- |
| 1 | automatic | high-power | quiet | balanced |
| 2 | high-power | balanced | automatic | quiet |
| 3 | balanced | quiet | high-power | automatic |
| 4 | quiet | automatic | balanced | high-power |

**One run.**

1. Wait until the hottest reading is within 2 °C of where the first run began, and the fans do what they did then.
2. For `balanced` and `quiet`, start the session. The 30 minutes of a supervised session are enough for one run.
3. Start the work and, at the same moment, `caffeinate -di $W record --label "inference balanced 1" --for 20m >> ~/windlet-trial/comparison.ndjson`.
4. End the session and note the time to the confirmed return from the log.

`$W summary ~/windlet-trial/comparison.ndjson` prints median, 95 % and highest value for temperatures and fans, and how often macOS reported which thermal pressure. For Adaptive it adds that macOS did not control the fans the whole time. That is the point there.

**Sound.** Measure it with a sound level meter at a fixed place, for example 50 cm in front of the keyboard, in dB(A), and measure the silent room before each run. Fan speed alone does not show that one condition is quieter than another.

Results for each kind of work, as run 1 / run 2 / run 3. Write "not measured" where there is no value, and leave nothing empty:

| | `automatic` | `high-power` | `balanced` | `quiet` |
| --- | --- | --- | --- | --- |
| Tokens per second, or duration | pending | pending | pending | pending |
| Hottest reading, median | pending | pending | pending | pending |
| Hottest reading, 95 % | pending | pending | pending | pending |
| Thermal pressure above nominal, share of time | pending | pending | pending | pending |
| Fan 1, median | pending | pending | pending | pending |
| Fan 2, median | pending | pending | pending | pending |
| Sound, room and run, dB(A) | pending | pending | pending | pending |
| Time to the confirmed return | does not apply | does not apply | pending | pending |

Such a table describes one Mac in one room. If the runs of one condition differ as much as the conditions do, the honest result is "no difference found".

## Enabling a release

`Compatibility.validated` is empty. Until that changes, a release build monitors but does not control fans, on any Mac. An entry needs all of this:

1. A checklist above without a single "pending", for exactly the model and macOS build of the entry, made with one committed revision.
2. The redacted evidence from step 10, including the log.
3. A pull request that adds this one entry and nothing else, reviewed by somebody who did not run the trial, or at least separately and on another day.

Every new macOS build is a new combination, also after a small update: the interface to the fans is not documented and may change. [release.md](release.md) describes how a release is signed, notarized and tested.

### Another Mac or macOS build

`windlet doctor` says what is missing. The name of the chip says nothing: MacBookPro18,1 and MacBookPro18,2 are of the same generation and still two combinations.

| `doctor` says | What is needed before a trial |
| --- | --- |
| "Fan control has not been validated on MacBookPro18,2 with macOS build …" | Read-only evidence on that build, as under [Read from hardware](#read-from-hardware): speed ranges, both fan modes, all 14 sensors at rest, under CPU and GPU work, and with the GPU switched off. Then a reviewed change that adds the combination to `Compatibility.supervisedCandidates` |
| "Windlet has no verified sensor map for …" | First a `ModelProfile`: which sensors exist, how each reacts to CPU and to GPU work, how many fans there are and how fast they follow. Then as above |
| "Required sensors are missing" or "Expected 2 fans but found …" | The profile does not fit this Mac. Find out why. Do not trim it until it fits |

A development build says "This is a development build" on every Mac. That is expected and says nothing about the Mac; the line **Mac** does.
