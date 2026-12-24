# Safety

Windlet runs a small program as root and changes how a computer cools itself. This page says what it promises, how fast, what it cannot promise, and whom it defends against.

Everything here was tested against a simulated Mac. **None of it has been confirmed on hardware yet**; [validation.md](validation.md) lists what is still open.

## Promises

1. macOS has the fans unless a person started a session. No launch, login, update, restart, missing file or damaged file starts one.
2. When Windlet is unsure, it returns the fans. It never reads missing data as cooling.
3. Danger comes before comfort. In an emergency, ramps, small-change limits and the quiet setting do not apply.
4. "macOS has the fans" is only said after reading it from the fans, twice.
5. If a return cannot be confirmed, that stays visible, and nothing takes over again on its own.
6. Windlet does not compete. If something else changes a fan, Windlet lets go of both.
7. Returning the fans never depends on settings, sensors, compatibility or an open session.

## Deadlines

Time from the event until both fans report automatic mode, as asserted by the tests in `Tests/WindletServiceTests`:

| Event | Within |
| --- | --- |
| Return to System, quit, app crash, service stop, service restart | 1 s |
| Battery power, user switch, a fan taken by something else | 3 s |
| A required sensor or a whole group lost, damaged or impossible readings | 4 s |
| A fan accepts a target but keeps another one | 4 s |
| The app hangs | 11 s |
| Readings that stopped changing | 14 s |
| A fan that does not turn as asked | 15 s |
| Serious thermal pressure or extreme heat, until both targets are at maximum | next decision, 2 s |
| A return that does not work, until it is reported as unconfirmed | 15 s |

A single missed or odd sample does not end a session: a problem has to be seen three times over at least a second. During that time the fans keep their speed. A fan gets 10 seconds to reach a new speed, because on the reference Mac a large change took 4 to 5 seconds.

## When things fail

| What happens | What Windlet does |
| --- | --- |
| The app quits | Waits for the confirmed return. If it does not come, the app asks before it goes away |
| The app crashes or is killed | The connection closes and the service returns the fans |
| The app hangs, or its messages get lost | The session's lease runs out after 10 s |
| The second fan refuses during takeover | Both fans are returned, whether they were touched or not |
| One fan refuses to go back | The other one is returned. Five attempts, then the fault is shown, then one attempt every 30 s for five minutes |
| The Mac goes to sleep | macOS waits while the service returns the fans, for up to 10 s. After waking, everything is read afresh |
| macOS stops the service, for example at shutdown or uninstall | It returns the fans first and has 20 s to do so |
| The service crashes or is killed | The fans keep their last speed until launchd has started it again, normally at once and at most about 10 s later. The new process finds the ownership record and returns the fans before doing anything else |
| A hardware call never returns | A separate thread notices after 8 s and ends the process. From there as above. Until then the app says that the service does not respond |
| The ownership record cannot be written | No takeover, because a crash could not be cleaned up |
| The settings file is missing, damaged or from a newer version | Standard settings apply, with macOS in charge. A file from a newer version is never overwritten. Whether Adaptive was on is not in the file at all |

## What no software can promise

- **A process stuck inside the kernel** may be impossible to end. launchd cannot start a new one until it is gone, and the fans keep their last speed.
- **If the SMC stops answering,** nobody can change the fans or read what they do.
- **A crash of the whole Mac or a power loss** ends all software. Windlet assumes that fans start in automatic mode after a restart. This is one of the things to confirm on hardware.
- **Between a crash and the restart of the service,** nobody adjusts the fans. They never turn slower than Windlet last asked for, and that is never below the fan's own minimum.

In all of these cases the chip still slows down or switches off to protect itself. Windlet has no access to that mechanism. The advice in the app is the only one left: save your work and shut the Mac down.

## Threat model

The service is worth attacking for one reason: it runs as root. It therefore offers as little as possible.

**What a client can ask for:** status, start, renew, change or end a session, and pass on or answer a request from the command line. The only values are a target from 60 to 85 °C, a style, two switches and a time limit. There is no way to name an SMC key, a fan speed, a file or a command. Even the service's own code can form just two kinds of writes, a fan's mode and a fan's target within that fan's range.

| Threat | Defense |
| --- | --- |
| Another program calls the service | macOS checks the caller's code signature before the service hears of it: Apple-issued certificate, this developer team, this exact program, and in releases also Developer ID and no debugging. There is no fallback for unsigned builds; their service refuses to start |
| Another program poses as the service | The app and the tool require the service's signature in the same way |
| The tool claims to be the app | Each has its own Mach service with its own requirement. The role comes from where the connection arrived, not from what it says |
| Another user on the same Mac | The user comes from the kernel. Only the person at the screen can start a session, and switching users ends it |
| Old, repeated or foreign messages | Sessions belong to one connection. Renewals carry rising numbers. Protocol versions must match |
| Damaged or hostile content | Requests are limited to 8 KB and decoded into fixed types. Every value is checked again in the service, including for non-finite numbers |
| Flooding | At most 16 connections per role and 16 waiting requests per connection. Status is answered without the control loop |
| Someone replaces the service's program inside the app | The launchd job names the team and identifier the program must have. Older macOS versions may not enforce this, and it has yet to be tried with a signed build |
| Someone tampers with the ownership record | It is in a folder only root can enter, is opened without following links, and can cause one thing only: returning the fans |

**Not defended against:** an administrator or root, a modified macOS, a stolen signing certificate, or another fan tool that writes at the same moment.

Windlet asks for no entitlements, runs with the hardened runtime, opens no network connection, starts no other programs and reads nothing from any home folder as root.

## Signing and distribution

- Three kinds of builds exist, fixed when compiling: *development* cannot control fans at all, *supervised* does so only on the one listed combination for at most 30 minutes after the operator confirms they are present, *release* only on combinations in `Compatibility.validated`. That list is empty.
- All names follow from one bundle identifier chosen when packaging. Each program reads its identity from its own signature, so there is nothing to configure and nothing to override.
- A release needs a Developer ID certificate and notarization by Apple. Both need the owner's account and are not part of the ordinary build or of CI.

## Removing Windlet

1. **Fan Service…** > **Remove Fan Service** first returns the fans, waits for the confirmation, and only then unregisters the service. If the return is not confirmed, the service stays, because it is the only thing that can still fix that.
2. macOS stops the service and removes its launchd job. The ownership record is deleted with every confirmed return.
3. The app and its settings folder can then be deleted.

If the app was deleted first, turn the service off in System Settings under General > Login Items & Extensions, and restart the Mac.
