# Security policy

**English** · [Türkçe](docs/tr/SECURITY.md)

## Reporting a problem

Please do not open a public issue. Use **Security → Report a vulnerability** on this repository's GitHub page. Only the maintainer can read the report.

Helpful in a report:

- What an attacker could do
- Steps, and a file that shows the problem if you can make one without private content
- Version of the app and of macOS
- The error code and trace ID, if there was an error window

This is a small project without a paid team, so there is no guaranteed response time. Please give us time for a correction before you publish details.

## Supported versions

Only the newest version receives security corrections. The app does not update itself and does not check for updates, because it cannot connect to a network. Watch the releases on GitHub.

## What is in scope

- A file that makes the app or its service run foreign code, leave the sandbox, or read or change other files
- A file name, path, content or password in the log or in the exported diagnostics
- Content that can be recovered from the result of **Redact** with the **Solid black** method
- Any network connection made by the app
- An original file that was changed, or an existing file that was overwritten

The [threat model](docs/threat-model.md) lists the protections and the risks that remain. No independent security audit has been made.
