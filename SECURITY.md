# Security

Windlet's fan service runs as root. Reports about it are taken seriously, however unlikely the attack.

## Reporting

Please do not open a public issue for a security problem. Use **Report a vulnerability** on the Security tab of this repository. If that button is missing, open an issue that only asks for a private contact, without details.

Helpful: the version, revision and kind of build (`windlet doctor`), the macOS version, and the steps to reproduce.

## What counts

- A program that is not the Windlet app or tool of the same developer team gets the service to do anything
- The service runs a program, writes a file or changes a value other than a fan's mode and target
- Fan control in a development build, on a combination that has not been validated, or for a user who is not at the screen
- Fans that stay under Windlet's control although [docs/safety.md](docs/safety.md) says they are returned
- "macOS controls the fans" or a confirmed return when that is not true
- A session that starts or goes on although someone chose System after asking for it

The threat model, including what is out of scope, is in [docs/safety.md](docs/safety.md).

## Versions

There is no release yet. Fixes go into the main branch.
