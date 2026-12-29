# Releases

How a committed revision becomes a ZIP that people can download. **There has been no release yet**, and nothing here has been tried with a real certificate.

A release can exist before any Mac is validated. It then monitors and simulates, and controls no fans. Which Macs it may control is decided by [validation.md](validation.md#enabling-a-release) alone.

Everything on this page is done by hand by the maintainer, on the maintainer's own Mac. CI has no certificate, no password and no part in it. `Scripts/release-app.sh` does the repeatable parts. It uploads nothing and publishes nothing.

## Once

1. Membership in the Apple Developer Program, and a **Developer ID Application** certificate in the keychain. `security find-identity -v -p codesigning` lists it.
2. A profile for Apple's notary service. The command asks for an app-specific password and keeps it in the keychain. Do not put it on the command line, into a file or into CI:

   ```sh
   xcrun notarytool store-credentials <profile> --apple-id <your Apple Account> --team-id <team>
   ```

3. A bundle identifier under your control, such as `com.example.windlet`. It never changes again: the approval of the fan service, the settings and the recovery after a crash all hang on it.

## 1. Prepare

```sh
git status --porcelain
Scripts/check.sh --output build/final
Scripts/release-app.sh prepare --identifier com.example.windlet --sign "Developer ID Application: …"
```

The first command has to print nothing. `prepare` then

- builds the release from the committed revision and writes that revision into the app,
- signs from the inside out, the service and the tool before the app, with the hardened runtime and Apple's timestamp and without entitlements,
- runs `Scripts/check-package.sh` on the result and checks that every signature is a Developer ID with a timestamp,
- packs `build/release/Windlet-<version>-for-notarization.zip`, and prints the next two commands.

## 2. Notarize

These two commands contact Apple. The first one uploads the ZIP:

```sh
xcrun notarytool submit build/release/Windlet-<version>-for-notarization.zip --keychain-profile <profile> --wait
xcrun notarytool log <submission id> --keychain-profile <profile> build/release/notary-log.json
```

Always fetch the log, also after "Accepted". It may contain warnings, and it lists what the ticket covers.

## 3. Finish

```sh
Scripts/release-app.sh finish build/release/notary-log.json
```

This

- reads the log: status, issues, the checksum of the uploaded file, and the code hashes of all three programs. Any issue stops it, warnings included,
- staples the ticket to the app and validates it. A ZIP cannot be stapled, so
- it builds a new one, `build/release/Windlet-<version>.zip`, extracts that into an empty folder and compares it with the app,
- validates the ticket, asks Gatekeeper and runs `Scripts/check-package.sh` on the extracted copy,
- prints the checksum of the final ZIP.

Do not change the app or the ZIP after that. If something has to change, start again with step 1 and a new version number.

## 4. Try the download on a clean Mac

A clean Mac has never seen Windlet: another Mac, a new volume with its own macOS, or a virtual machine. A virtual machine has no fans, so there you can test everything except the readings. A new user on your own Mac is not enough, because approvals and services belong to the whole Mac.

Get the ZIP the way others will, with a browser and from where it will be, for example a draft release that only you can see. Only then macOS marks it as downloaded, and only then Gatekeeper looks at it like at everyone's download.

| Step | Expected | Result |
| --- | --- | --- |
| `shasum -a 256 ~/Downloads/Windlet-<version>.zip` | The checksum from step 3 | pending |
| `xattr -p com.apple.quarantine ~/Downloads/Windlet-<version>.zip` | A line of text. "No such xattr" means that the test does not count | pending |
| Extract in the Finder, move the app to Applications, open it | macOS asks once whether to open an app downloaded from the internet, and says that Apple found no malicious software. No other warning | pending |
| Do the same again without a network connection, on another clean volume | The same. This is what the stapled ticket is for | pending |
| Look at the app | Monitoring works without any setup. No fan has changed | pending |
| `/Applications/Windlet.app/Contents/Helpers/windlet doctor` | The version, "release build" and the revision | pending |

**Approval.** On a Mac that is validated:

| Step | Expected | Result |
| --- | --- | --- |
| **Set Up Fan Service…** and allow it in System Settings | As in step 4 of [validation.md](validation.md#4-install-and-approve), with the Developer ID in the listed requirement | pending |
| `windlet status` | "Fan service: System" | pending |
| `Scripts/service-probe.swift`, unsigned | Refused at both doors | pending |

On any other Mac the app must not offer the service, and has to say why Adaptive is not available.

**Upgrade.** From the previous release, with the fan service set up:

| Step | Expected | Result |
| --- | --- | --- |
| Replace the app in the Finder while Windlet runs | The Finder refuses | pending |
| Quit Windlet, replace the app and open the new one right away | No new approval is needed. Settings are kept, and macOS has the fans. For up to a minute the old service may still answer. If it does not understand the new app, Windlet says so and recovers by itself | pending |
| A minute later, `codesign --verify --verbose=2 $(pgrep -x windletd)` | "valid on disk": the running service is the new one, although the app stayed open | pending |
| Restart the Mac and open Windlet | The new service runs, without a new approval | pending |

**Removal.**

| Step | Expected | Result |
| --- | --- | --- |
| The steps under Uninstall in the [README](../README.md#uninstall) | The service is gone from `launchctl print system/<identifier>.service`, `/var/db/<identifier>.service` does not exist, and nothing named Windlet is left under Login Items & Extensions | pending |
| On another clean volume, delete the app first | The README says how to switch the service off. Afterwards macOS has the fans | pending |

## 5. Before anyone else gets it

- Every line above has a result, and none of them is "pending" or unexplained.
- The README says which Macs this version controls, what was checked and what was not.
- The checksum is published next to the ZIP.
- The previous version stays available, so that people can go back.

Then, and only then, the maintainer publishes the ZIP by hand.

## If something is wrong with a release

Withdraw the download first. Then say what is wrong, and tell people to choose **Return to System** and to remove the fan service: nothing you do from afar returns anyone's fans. Fix it in a new version with a new number.

If somebody else distributes software under your signature, Apple can revoke the notarization tickets of those versions, and you can revoke the certificate. That is for a stolen key, not for a mistake of your own.

## Sources

Apple's pages on [notarization and revoked tickets](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution), the [command line workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow), [SMAppService](https://developer.apple.com/documentation/servicemanagement/smappservice/register%28%29) and [launch constraints](https://developer.apple.com/documentation/security/applying-launch-environment-and-library-constraints). Check them again before the first release. They change.
