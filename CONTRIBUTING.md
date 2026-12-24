# Contributing

**English** · [Türkçe](docs/tr/CONTRIBUTING.md)

Thank you for helping. Please open an issue before a larger change, so that nobody works in vain.

## Reporting a bug

Use the bug report form. Add the **Error code** and the **Trace ID** from the error window. The file from **Window → Show Log → Export Diagnostics…** contains no file names, paths or content. Never attach a private file.

Security problems do not belong in an issue, see [SECURITY.md](SECURITY.md).

## Setting up

You need macOS 14 or later and Xcode 26 or later. There is nothing else to install.

| Command | What it does |
|---|---|
| `scripts/build.sh [Debug\|Release]` | Builds into `.build/<configuration>` |
| `scripts/test.sh` | Source rules, unit tests, both builds, bundle check, a real run of the service |
| `scripts/damage.sh [seconds] [format…]` | Longer run with files that are damaged at random |
| `scripts/analyze.sh`, `scripts/sanitize.sh` | Static analysis and memory checks of the encoders |
| `scripts/trace.sh <traceId>` | Shows the steps of one operation |
| `scripts/package.sh` | Disk image, SBOM and checksums in `dist/` |

The build uses your Apple Development certificate when there is one and signs ad hoc otherwise. An ad hoc build works, but the app and its service can then check only each other's name, not the team. macOS may also ask for folder permissions again after each build.

## Rules

These protect the people who use the app, so they have no exceptions:

- No network access, telemetry, downloads or automatic updates.
- Never change an original file, except for **Move**. Never overwrite a file.
- Treat every file as if an attacker had made it: check its type by content, apply the limits, and read it only in the service.
- Never log a file name, path, content, password or clipboard text.
- No new dependency, entitlement or system permission without an agreed issue.
- No `print`, `NSLog`, empty `catch`, `try!` or force unwrap. `scripts/lint.sh` checks this.

And for the code:

- Code, comments, log messages and commit messages are in English.
- Texts of the interface go into `App/Localizable.xcstrings`, in English and Turkish.
- New behaviour comes with a test. For a bug, write the test that fails first.
- New events and error codes go into `docs/logging.md` and `docs/tr/logging.md`.
- A new kind of input, permission or process changes `docs/threat-model.md` and `docs/tr/threat-model.md`.

## Pull requests

Keep a pull request to one topic. `scripts/test.sh` has to pass. Say what you tested by hand and what you could not test.

By contributing you agree that your work is published under the [MIT License](LICENSE).
