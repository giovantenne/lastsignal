# Security Policy

## Reporting a vulnerability

Please report it in private, not in a public issue or discussion: open the repository's
[Security tab](https://github.com/giovantenne/lastsignal/security) and choose **Report a vulnerability**
([direct link](https://github.com/giovantenne/lastsignal/security/advisories/new)). Only the maintainer sees the report.

It helps to include the version or commit, what an attacker needs to start from (a mailbox, a link, a copy of the
database, nothing) and the steps to reproduce.

Fixes are released as a new version, with a published advisory that credits the reporter unless they prefer otherwise.
Past advisories are [listed here](https://github.com/giovantenne/lastsignal/security/advisories?state=published).

## Supported versions

Only the latest release receives security fixes. The Docker image tags `latest` and `X.Y` follow it.

## Scope

LastSignal is self-hosted, and the authors run no hosted instance. A problem with a particular installation (its
configuration, its mail, its availability) goes to whoever runs that server.

What the encryption protects, and what it does not, is described in [docs/encryption.md](docs/encryption.md) and on the
[security page](https://lastsignal.app/security). Reports that one of the limits listed there is worse than described
are welcome.
