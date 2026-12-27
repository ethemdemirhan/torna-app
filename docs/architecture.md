# Architecture

**English** · [Türkçe](tr/architecture.md)

## Processes

```
Finder ──drag──▶ APP (sandbox)                          XPC SERVICE (sandbox, fewer rights)
                 App ─▶ Core ─▶ FileSecurity            FileSecurity (checks, limits)
                         │  (open, put in place) ─ FD ─▶ Converters (read, convert)
                         │ ◀─ progress, events, result FD   own temporary folder
                         ▼                                    │
                    Observability ◀──── log events (XPC) ─────┘
```

The app shows windows and moves bytes. The service reads the content of files. If a damaged or hostile file takes over the service, it has no network, no paths and no access to other files.

## Modules

| Module | Task | Runs in |
|---|---|---|
| `App` | Windows, wheel, menus, settings | App |
| `Core` | Order of the work, names, cancelling, shelf, history. Knows nothing about windows | App |
| `Wheel` | Geometry of the wheel and the rule for when it opens | App |
| `Clipboard` | Reads the clipboard, only when the user pastes | App |
| `Localization` | Languages and text keys | App |
| `ServiceBridge` | XPC contract, client and service end | Both |
| `FileSecurity` | Type checks, limits, safe opening, placing without overwriting | Both |
| `ToolPlan` | Settings and catalogue of the tools, shared drawing code | Both |
| `Observability` | Events, error codes, trace, the only way to write a log | Both |
| `Converters` | Readers, writers and tools | Service |

`Engines/` holds the only third-party code, the encoders libwebp and LAME. They receive pixels and samples that were already decoded, never a file. `scripts/lint.sh` refuses their use outside `Converters` and any change to their source.

## The way of a file

1. The app opens the source once with `O_NOFOLLOW` and checks with `fstat` that it is a regular file. From then on this file descriptor (FD) is used instead of the path, so the file cannot be exchanged between check and use.
2. The read-only FD goes to the service. The service never learns the path or the name.
3. The service copies the content into its own `0700` folder, within the size limit.
4. It checks the type by content, applies the limits, converts, and opens the result again to check it.
5. The result comes back as a read-only FD of a file that is already deleted, so nothing stays behind. The app copies bytes and does not interpret them.
6. The app writes to a temporary file with a random name in the target folder, checks that quarantine information is present and puts the file in place with `renamex_np(RENAME_EXCL)`. If the name is taken it tries the next one ("photo 2.jpg").
7. File systems without `RENAME_EXCL` get a file opened with `O_CREAT|O_EXCL`. This never overwrites either, but it is not atomic, and a half-written file is removed.

## Wheel and folder permission

- Global monitors watch mouse events only. Watching keys would need the Accessibility permission, so the state of the keys is read when the mouse moves and by a short timer during a drag.
- While something is dragged, the app reads only the change counter of the drag clipboard and whether it holds files. File names are read when a key opens the wheel, so that it opens filled, and forgotten when the drag ends.
- Holding two keys opens nothing, so the shortcuts of Finder keep working.
- **Choose Files** opens the same wheel for keyboard and VoiceOver.
- The sandbox does not allow writing next to a dropped file. The app asks for the folder once and remembers the permission as a security-scoped bookmark.

## Converters

- Each kind is read into one common model: `Document`, `Workbook`, `SoundPipe` or `ArchiveManifest`. A new format needs one reader or one writer.
- `FormatCatalog` says which output is possible for which input. The wheel reads it, and the service checks every request against it again.
- HTML, RTF, SVG, Office, EPUB, Matroska, TAR and old binary Office files are read by code in this project. No browser engine is used, and nothing that a file refers to is loaded.
- MOV and MP4 are repacked without compressing again when possible. Otherwise the result says that they were compressed.
- Several pages come back in one FD with a list of sizes. The app checks the list and shows the folder only when it is complete.
- AVFoundation can block a thread for a long time, so such work runs on a thread of its own (`OwnThread`), and `StallGuard` ends a movie that cannot be decoded. Since macOS 27.3 cancelling no longer ends the wait of the system, so the job goes on without it, and the waiting thread ends with the service process.

## Tools

- All settings of a tool are one value, `ToolPlan`. The app creates it, and the service checks it again. Positions are fractions of the picture, so the preview and the file use the same plan.
- `PlanRenderer` draws both the preview and the result, so they cannot differ.
- **Redact** changes the pixels or samples and encodes everything anew. Metadata, thumbnails and extra tracks are not carried over.
- **Extract** gets names and contents from the service, checks the names again and writes with `openat`, without following links, into a hidden folder that appears when it is complete.
- The app plays a movie with AVPlayer only after the service has inspected it. This is the one place where the app itself decodes a file.

## File actions, shelf and history

- `FileMove` is the only code that can change an original. On the same volume it renames with `RENAME_EXCL`. To another volume it copies, compares byte by byte, checks that the source did not change, and only then deletes it.
- The shelf is a list in memory and allows only copying when files are dragged out. Such a drag opens no wheel.
- The history keeps the last 50 conversions and moves in one file inside the container.

## Cancelling, time limits and crashes

- Files of one operation are processed one after another. The service answers separate operations at the same time.
- The time limit counts time without progress, not total time.
- A cancelled job that does not stop within two seconds ends the service process.
- When the connection breaks, the job ends with `SERVICE_CRASHED`, and the next job gets a new process.
- The service quits after 15 idle seconds. Quitting after every job made macOS delay the next start by about 10 seconds.
- Temporary files that were left behind are deleted at the next start, unless another copy of the app is running.

## Log and trace

Each user operation has a `traceId`, each file a `jobId`, each step a `spanId`. They cross the XPC boundary. Only the app writes the log file. Events from the service are untrusted: size, rate, fields and identifiers are checked.

```
operation ─┬─ job-01 conversion ─┬─ input.open         App
           │                     ├─ xpc.request  ─┬─ input.snapshot   Service
           │                     │                ├─ input.validate   Service
           │                     │                ├─ convert          Service
           │                     │                └─ output.verify    Service
           │                     └─ output.commit      App
           └─ job-02 conversion ─┬─ input.open
                                 └─ xpc.request  ─┬─ input.snapshot
                                                  └─ input.validate   ✗ rejected
```

Every job ends with exactly one result event. See [Logging](logging.md) for all events and error codes.
