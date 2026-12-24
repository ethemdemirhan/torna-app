# Threat model

**English** · [Türkçe](tr/threat-model.md)

**Basic assumption:** any file that a user drops may have been made by an attacker.

## Scope

**What is protected**

| No | Asset |
|---|---|
| V1 | Original files and the user's other files |
| V2 | Content of files, recognized text, metadata of documents |
| V3 | Content of the clipboard, passwords of PDF files |
| V4 | History and bookmarks, which contain file names and paths |
| V5 | Privacy and integrity of the log |
| V6 | That redacted content cannot be recovered |
| V7 | The app bundle and the way it is built |

**Attackers:** someone who sends a harmful file (the main threat), another app in the same user account, a compromised dependency or CI action, someone who later receives a result or an exported diagnostics file.

**Out of scope:** an attacker with root rights, a compromised macOS, physical access to an unlocked Mac.

## Trust boundaries

```
[Finder / clipboard / shelf] ──S1──▶ [App] ──S2──▶ [XPC service] ── Apple's decoders
                                      │  ▲              │
                                      │  └──────S3──────┘  (result, progress, log events)
                                      ├──S4──▶ [Target folder, other apps]
                                      └──S5──▶ [Log, history, exported diagnostics]
```

- **S1:** Files and clipboard content are untrusted.
- **S2:** The service accepts only this app and checks every request again.
- **S3:** The service may be compromised. The app treats everything it sends as untrusted.
- **S4:** Someone else may change the target folder during the work.
- **S5:** These files may be given to others.

## Rights

| Process | Entitlement | Reason |
|---|---|---|
| App | `com.apple.security.app-sandbox` | Isolation |
| App | `com.apple.security.files.user-selected.read-write` | To read dropped files and write to chosen folders |
| App | `com.apple.security.files.bookmarks.app-scope` | To remember the permission for a folder |
| XPC service | `com.apple.security.app-sandbox` | Isolation. It has no file rights and receives only file descriptors (FD) |

There is no network, Accessibility, Input Monitoring or Apple Events permission and no exception to the Hardened Runtime. `scripts/verify-bundle.sh` fails for any other entitlement.

## Threats (STRIDE)

The risk is the one before any protection.

| No | Kind | Threat | Risk | Protection |
|---|---|---|---|---|
| T01 | Spoofing | Another process connects to the service | Medium | The service is inside the bundle. Each connection is checked for Team ID and bundle ID with `setCodeSigningRequirement` |
| T02 | Spoofing | A file with a wrong extension reaches the wrong reader | High | Type check by content, refused when it differs |
| T03 | Spoofing | Invisible or direction-changing characters hide the real extension | Medium | Such characters are removed from the new name, and the extension comes from the catalogue |
| T04 | Tampering | The file changes between check and use | High | Opened once with `O_NOFOLLOW`, `fstat`, FD passed on, private copy |
| T05 | Tampering | A symbolic link points to another file or folder | High | Links are not followed. In folders they are skipped and reported |
| T06 | Tampering | `../`, an absolute path or a link in an archive writes elsewhere | High | Archives inside documents are never unpacked to disk. **Extract** normalizes names and refuses to leave its folder. Links in ZIP are refused. In TAR, symbolic links and devices are skipped and counted, and hard links are resolved only to files in the archive |
| T07 | Tampering | The result overwrites a file | High | `RENAME_EXCL`, or `O_EXCL` where it is not available |
| T08 | Tampering | The original is changed or deleted | High | Read-only FD. Only **Move** can write, and between volumes the source is deleted only after the copy was compared |
| T09 | Tampering | Text from a file forges a line in the log | Medium | Fixed messages, allowlist, JSON encoder |
| T10 | Tampering | A compromised service sends false results, logs or identifiers | Medium | The app checks identity, size, rate and schema. Only `Core` decides the state of a job |
| T11 | Repudiation | A job disappears without a reason | Medium | One result event per job. After a crash the app writes `failed`. Lost records are counted |
| T12 | Information disclosure | The log reveals a name, path, content or password | High | Allowlist of fields, no raw system errors, modes `0600` and `0700` |
| T13 | Information disclosure | XXE or a remote source in a document sends data out | High | No network right, XML with DOCTYPE is refused, no external entities, templates or pictures are loaded |
| T14 | Information disclosure | A movie refers to another local file | Medium | `AVAssetReferenceRestrictions.forbidAll` and a check that each track `isSelfContained`. The first alone was not enough in a test |
| T15 | Information disclosure | Redacted data stays as a layer, thumbnail, metadata, depth map or sound | Critical | Pixels and samples are changed and encoded anew. Side data and extra tracks are not carried over |
| T16 | Information disclosure | Content of a password manager is taken from the clipboard | High | Read only when the user pastes. Types are checked first, and content marked as concealed is refused |
| T17 | Information disclosure | Temporary files stay behind | Medium | `0700` folder, deleted after every result and at the next start |
| T18 | Information disclosure | Exported diagnostics or the history reveal personal data | Medium | The export is shown before it is saved. The history is not part of it and has mode `0600` |
| T19 | Information disclosure | The result carries a location unnoticed | Medium | Metadata is kept, but the user is told about a location. The **Metadata** tool removes it |
| T20 | Denial of service | Zip bomb, huge pictures, endless pages, growing entities | High | Header check before unpacking, counters while reading, watch over time and memory |
| T21 | Denial of service | A reader crashes or hangs | High | Separate process, one file after another, process ended after the time limit |
| T22 | Denial of service | The disk fills up | Medium | Space is checked first, results are limited, half-written files are deleted |
| T23 | Elevation of privilege | A flaw in a reader runs code | Critical | The service has only the sandbox right, no paths, no network, Hardened Runtime, and quits when idle |
| T24 | Elevation of privilege | A harmful file is read in the app itself, for a preview | High | The app shows only raw pixels from the service, after checking their size. The one exception is AVPlayer for media that the service has checked |
| T25 | Elevation of privilege | Quarantine information is lost and Gatekeeper is bypassed | Medium | The sandbox adds it to every result, and its presence is checked |
| T26 | Elevation of privilege | Markdown, HTML, EPUB, RTF or a table carries active content | Medium | Escaping, allowed link schemes, no raw HTML. Text that looks like a formula gets an apostrophe in CSV, and the user is told |
| T27 | Tampering | A dependency, CI or the build is compromised | High | Only two encoders, with their source in the repository and checksums compared in each check. They run only in the service and never see a foreign file. CI actions are pinned to a commit. SBOM and bundle check |

## Limits

All of them are in one place, `Limits.swift`. The limit for pictures is based on a measurement: 196 megapixels needed 2.4 GB of memory at most.

| Limit | Value |
|---|---|
| Files in one operation | 500 |
| Picture | 1 GB, 200 megapixels |
| PDF | 1 GB, 2,000 pages |
| DOCX and similar documents and tables | 200 MB packed, 1 GB unpacked, 10,000 entries, ratio 100:1 above 10 MB, 100 MB for one part |
| TXT, MD, HTML, SVG, CSV, TSV, SRT, VTT | 50 MB |
| ZIP, TAR, GZ | 4 GB packed, 20 GB unpacked, 10,000 files, ratio 100:1 above 10 MB |
| MKV, WEBM | 12 million frames |
| Movies and sound | 50 GB, 6 hours; 8K (8,192 × 4,320 pixels) in tools |
| Time without progress | 60 seconds, 180 for text documents, 15 for one frame of a movie |
| Items visited in a folder | 50,000 |
| Preview | 1,024 pixels on the longer side; 2 MB for text, 20 MB for DOCX, 2 GB for movies, 500 MB for others |
| Memory of the service | 4 GB. This is where a watch ends the process, not a hard limit of the system |

## Remaining risks

**Reading files**

- Unknown flaws in Apple's decoders cannot be prevented, only contained by the service. A flaw that escapes the sandbox goes beyond this.
- The readers for RTF, HTML, EPUB, Office files, tables, subtitles, MKV, WEBM, TAR and GZ are code of this project. They use Swift's checked arrays and run only in the service. Every format is tried with files damaged at random (`scripts/damage.sh`), but no fuzzer that measures coverage was used.
- ImageIO opens truncated pictures without an error. Whether the end is missing is checked separately, but damaged bytes inside a picture are noticed only in PNG.
- The service lives until it was idle for 15 seconds. A file that takes it over could see the files that arrive in this time.
- Media that passed the check is also decoded in the app by AVPlayer. The player opens the file by its path, so a file changed after the check is played unchecked. The saved result still comes from a new copy in the service.

**Privacy**

- The clipboard is only as private as the app that filled it: a password that is not marked looks like any text.
- A password cannot be erased from memory with certainty.
- Deleted temporary files may physically remain on an SSD. FileVault is recommended.
- The history contains names, paths and read-only bookmarks. Its mode `0600` does not protect it from programs of the same user outside a sandbox.
- With AirDrop, macOS sends the file. With Universal Clipboard, macOS may fetch pasted content from another device.
- Pixelated and blurred areas can sometimes be recovered. Solid black is the default, and the window warns about the others. **Redact** does not change the file name and does not follow moving objects in a movie.
- The **Metadata** tool lists what ImageIO knows. Unknown blocks of a manufacturer may be missing from the list, but they are not carried over, because each picture is encoded anew.

**Files and folders**

- Permission for a folder covers all folders in it. If the app itself were taken over, they could be reached.
- **Move** needs permission to write to the source folder. Between the last check and the deletion there is a very short time in which another file with the same name could be deleted, because macOS cannot delete through an FD.
- **Extract** puts foreign files into the user's folder. They are not made executable, and quarantine information is required when the archive has it.

**Building**

- T01 needs a Team ID. It was tested that an app with another signature is refused. In an ad hoc build only the name can be checked.

## Basis

The parts of NIST SSDF and OWASP ASVS that fit a desktop app served as references. The code was reviewed within the project, from the view of an attacker and with damaged files. No independent audit has been made. This document does not claim conformity or certification.
