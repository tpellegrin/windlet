# Safety

Windlet runs a small program as root and changes how a computer cools itself. This page says what it promises, how fast, what it cannot promise, and whom it defends against.

Everything here was tested against a simulated Mac. **None of it has been confirmed on hardware yet**; [validation.md](validation.md) lists what is still open.

## Promises

1. macOS has the fans unless a person started a session. No launch, login, update, restart, missing file or damaged file starts one.
2. When Windlet is unsure, it returns the fans. It never reads missing data as cooling.
3. Danger comes before comfort. In an emergency, ramps, small-change limits and the quiet setting do not apply.
4. A return counts as confirmed only after two looks in a row, at least half a second apart, that both found every fan with macOS. A look that fails or finds anything else starts the count again. Until then Windlet keeps its note that the fans may still be out, also across a restart of the service.
5. If a return cannot be confirmed, that stays visible, and nothing takes over again on its own. The same goes for a stop that the service did not answer.
6. Windlet does not compete. If something else changes a fan, Windlet lets go of both. It does not write again on its own to a fan that has been seen back after a return.
7. Returning the fans never depends on settings, sensors, compatibility, time limits or an open session.
8. A stop is final. Whatever was asked for before it no longer counts, however late it arrives.
9. A session that has run out, for whatever reason, cannot be revived, and starts no further write.

## Deadlines

Time from the event until the return is confirmed. The limits are goals that the tests enforce. The other columns are what they measure, in seconds:

| Event | Within | First write | Both fans automatic | Confirmed |
| --- | --- | --- | --- | --- |
| Return to System, quit, app crash, service stop, sleep | 1 s | 0.0 | 0.0 | 0.6 |
| A new service after a crash, counted from its own start | 1 s | 0.0 | 0.0 | 0.5 |
| User switch | 3 s | 1.5 | 1.5 | 2.0 |
| Battery power, a fan taken by something else | 3 s | 2.0 | 2.0 | 2.5 |
| A required sensor or a whole group lost, damaged or impossible readings | 4 s | 3.0 | 3.0 | 3.5 |
| A fan does not get a speed, because its mode cannot be read right before | 3 s | 1.0 | 1.0 | 1.5 |
| A fan accepts a target but keeps another one | 4 s | 3.0 | 3.0 | 3.5 |
| The app hangs | 11 s | 10.0 | 10.0 | 10.5 |
| Readings that stopped changing | 14 s | 12.0 | 12.0 | 12.5 |
| A fan stops, or does not reach a speed it was asked for | 15 s | 11.0 | 11.0 | 11.5 |
| Serious thermal pressure or extreme heat, until both fans have accepted the maximum | next decision, 2 s | – | – | 2.0 |
| A return that does not work, until it is reported as unconfirmed | 15 s | 0.0 | – | 7.6 |

**What these numbers are.** Each one is the slowest of five moments between two control cycles. `Scripts/swift-test.sh --filter DeadlineTests` measures them again. They are the time the software takes, with simulated fans that answer at once. `SchedulingTests` repeats the first row on the loop that the service really runs, and `ReturnTimingTests` does so with real XPC connections and real time.

**What they are not.** They are no measurements of a real fan. How long real fans take to report automatic mode after a return is not known yet. The [trial](validation.md#6-first-takeover-with-light-work) measures it. They also rest on three assumptions:

- macOS gives the service processor time. It runs as an interactive process, which macOS does not slow down in the background. That is a request and no guarantee.
- The hardware answers. On the reference Mac one complete reading took 7 ms, and 19 ms in the slowest of 300. A reading that takes longer than a second is cut short and thrown away, and it makes way for a return. A single call that hangs holds up everything else until it comes back. One that never comes back is the case in the next table.
- The Mac is awake. macOS waits up to 30 seconds for the service before it sleeps, and then sleeps anyway.

**Between a crash of the service and its next start** lies a time that Windlet does not control. launchd normally starts it again at once. If the last start was less than 10 seconds ago, it waits until they are over. The second row begins after that.

A single missed or odd sample does not end a session: a problem has to be seen three times over at least a second. During that time the fans keep their speed. A fan gets 10 seconds to reach a new speed, because on the reference Mac a large change took 4 to 5 seconds.

**A speed that cannot be sent.** Windlet looks at a fan right before it sends a speed, and sends nothing if the look fails. From then on the fan is looked at every half second, and as soon as that works it gets the speed that is right at that moment, not the one it missed. After three failed looks over at least a second Windlet returns both fans, and two seconds after the first one in any case. For the first speed this time starts with the takeover. Only a speed that the fan has accepted ends it: no new decision, no pause in decisions, no good reading, no renewal by the app and no success with the other fan. If the service gets to run late, it checks the time before it does anything else.

## When things fail

| What happens | What Windlet does |
| --- | --- |
| The app quits | Waits for the confirmed return. If it does not come, the app asks before it goes away |
| The app crashes or is killed | The connection closes and the service returns the fans |
| The app hangs, or its messages get lost | The session's lease runs out after 10 s |
| A stop is not answered | The app says so and keeps asking. That the fans look fine right now does not count as proof, because the session may still be on. `windlet system` ends with exit code 5 |
| A start is still on its way when someone chooses System | It no longer counts. Neither does a request from the command line, whether it was waiting for the app or arrives only now. The tool says so, and does not ask again by itself |
| A time limit passes while a write is under way | Every write asks again before it begins, so no further one does. The fans are returned |
| The second fan refuses during takeover | Both fans are returned, whether they were touched or not |
| One fan refuses to go back | The other one is returned. Five attempts, then the fault is shown, then one attempt every 30 s for five minutes. A single look that finds the fan with macOS all the same changes nothing |
| A fan was back and is forced again before the return is confirmed | [Nobody can say who has it](#what-no-software-can-promise), so Windlet writes to this fan no more and goes on returning the other one. It reports the return as not confirmed, keeps the ownership record, starts nothing and does not end by itself, until two looks in a row find every fan with macOS. Choosing Return to System again is worth one more write, at most ten times. Quitting is not |
| Something else takes a fan after the confirmed return | Windlet's part is done. It reports another controller and does not write |
| The mode of a fan cannot be read right before it should get a speed | Nothing is sent to that fan. The other one gets its speed. If it does not pass within one or two seconds, both go back, the session ends, and the report names the fan |
| A fan reports a mode Windlet does not know | No takeover and no confirmed return. Windlet names the fan and the mode |
| The GPU has nothing to do and is switched off | Its sensors then give no temperature, which counts as a lost group: the fans go back to macOS, and the session ends. How often that happens in ordinary use is [still open](validation.md#read-from-hardware) |
| The Mac goes to sleep | macOS waits while the service returns the fans, for up to 10 s. They stay with macOS until the Mac is fully awake, also while a sleeping Mac works in the background, and also if the service was only started then. After the wake, everything is read afresh, and nothing is taken over until the app has reported back, however hot it is |
| The lid is closed | That alone changes nothing. Normally it puts the Mac to sleep. With a display and the power adapter connected the Mac stays awake, and so does the session |
| macOS does not tell the service about sleep | No takeover, because nobody would return the fans in time. Monitoring and returning still work |
| macOS stops the service, for example at shutdown or uninstall | It returns the fans first and has 20 s to do so |
| The service crashes or is killed | The fans keep their last speed until launchd has started it again. The new process finds the ownership record and returns the fans before anyone can connect. The old session is gone |
| The new process cannot write, or cannot read the fans | It keeps the record, says that the return is not confirmed, refuses new sessions and does not end by itself. It tries again once it has access, and looks for that every 30 s |
| The service crashes while a return is not confirmed | The record also says which fans have been back. The new process writes to the others and only watches these |
| The ownership record is damaged, or nobody can say which boot it is from | Windlet assumes that it still has the fans, and all of them if the record cannot be read. Only two known and different boots prove that the Mac was restarted in between |
| An update replaces the app while the old service still runs | The old service ends within about half a minute, once there is no session and no fan to return. Returning the fans works between different versions |
| A hardware call never returns | A separate thread notices after 8 s and ends the process. From there as above. Until then the app says that the service does not respond |
| The ownership record cannot be written | No takeover, because a crash could not be cleaned up. If that fails only during a return, the old record stays. After a crash the next process then does not know which fans have been back, and may write to them a few times |
| The settings file is missing, damaged or from a newer version | Standard settings apply, with macOS in charge. A file from a newer version is never overwritten. Whether Adaptive was on is not in the file at all |

## What no software can promise

- **Who has a forced fan.** The SMC says that a fan is forced, not by whom. When a fan is back at one look and forced at the next, another app may have taken it, or the first look was wrong and it never left. Two promises then contradict each other: to return the fans whatever happens, and not to compete. Windlet stops writing, says that the return is not confirmed, and leaves the decision to the person at the Mac. A fan that never left keeps its last speed until then. And if another app takes the fans at just that moment, Windlet calls the return unconfirmed for as long as that app keeps them.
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
| Old, repeated or foreign messages | Sessions belong to one connection. Renewals carry rising numbers. Starts and renewals also carry a number that changes with every stop, every wake and every new service, so none from before counts. A request from the command line carries the time of the command. It counts once, for ten seconds from then, and only if [nothing has settled it since](architecture.md#sessions). Protocol versions must match, except for returning the fans |
| Damaged or hostile content | Requests are limited to 8 KB and decoded into fixed types. Every value is checked again in the service, including for non-finite numbers |
| Flooding | At most 16 connections per role and 16 waiting requests per connection. Status is answered without the control loop |
| Someone replaces the service's program inside the app | The launchd job names the team and identifier the program must have. Older macOS versions may not enforce this, and it has yet to be tried with a signed build |
| Someone tampers with the ownership record | It is in a folder only root can enter, is opened without following links, and can cause no other write than a return of the fans. At worst the service insists on it, or only watches |

**Not defended against:** an administrator or root, a modified macOS, a stolen signing certificate, or another fan tool that writes at the same moment.

Windlet asks for no entitlements, runs with the hardened runtime, opens no network connection, starts no other programs and reads nothing from any home folder as root.

## Signing and distribution

- Three kinds of builds exist, fixed when compiling: *development* cannot control fans at all, *supervised* does so only on the one listed combination for at most 30 minutes after the operator confirms they are present, *release* only on combinations in `Compatibility.validated`. That list is empty.
- The app names the revision it was built from. Supervised and release builds are only made from a committed one.
- All names follow from one bundle identifier chosen when packaging. Each program reads its identity from its own signature, so there is nothing to configure and nothing to override.
- A release needs a Developer ID certificate and notarization by Apple. Both need the owner's account and are not part of the ordinary build or of CI. [release.md](release.md) describes the steps.

## Removing Windlet

1. **Fan Service…** > **Remove Fan Service** first returns the fans, waits for the confirmation, and only then unregisters the service. If the return is not confirmed, or the service does not answer, it stays, because it is the only thing that can still fix that. If another fan tool has the fans, turn that off first.
2. macOS stops the service and removes its launchd job. The ownership record is deleted with every confirmed return.
3. The app and its settings folder can then be deleted.

If the app was deleted first, turn the service off in System Settings under General > Login Items & Extensions, and restart the Mac.
