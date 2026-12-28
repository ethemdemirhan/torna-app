<div align="center">

<h1>
<picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-dark.png">
<img src="docs/images/logo-light.png" width="360" alt="Torna">
</picture>
</h1>

**Transform Or Reshape Nearly Anything**

A file converter for macOS that runs in a sandbox and never goes online.
Drag a file, hold a key, drop it on the wheel.

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black)
![Swift 6](https://img.shields.io/badge/Swift-6-orange)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

**English** · [Türkçe](README.tr.md)

</div>

| Shift: convert | Command: tools | Control: file actions |
|:---:|:---:|:---:|
| <img src="docs/images/wheel-convert-en.png" width="240" alt="Wheel with output formats"> | <img src="docs/images/wheel-tools-en.png" width="240" alt="Wheel with tools"> | <img src="docs/images/wheel-actions-en.png" width="240" alt="Wheel with file actions"> |

## Security first

Files from other people can be harmful, and a converter opens a lot of them. Torna is built around this:

| | |
|---|---|
| 🔒 **Everything runs in a sandbox** | macOS keeps the app and its converter away from your other files. Torna reaches only the files and folders you give it. |
| 🧱 **Files are opened in a separate process** | The converter has even fewer rights than the app: no network, no file paths, no access to your folders. If a harmful file takes it over, it is locked in there. |
| 📡 **No network, enforced by macOS** | Torna has no network permission, so it cannot send your files anywhere. No account, no telemetry, no update check. |
| 🔍 **No file is trusted** | The type is checked by content, not by name. Limits stop zip bombs and huge pictures. Links and scripts in a document are never loaded. |
| 📄 **Originals stay as they are** | Results are new files, and nothing is overwritten. Only the **Move** action moves an original. |
| 🕶️ **A log without your data** | File names, paths, content and passwords are never logged. The log stays on your Mac. |

You do not have to take our word for it. This lists every permission of the installed app, and there is no network among them:

```sh
codesign -d --entitlements - /Applications/Torna.app
codesign -d --entitlements - /Applications/Torna.app/Contents/XPCServices/ConversionService.xpc
```

The [threat model](docs/threat-model.md) lists 27 threats, what is done about each, and the risks that remain. No software is free of flaws, and no independent audit has been made. If you find a problem, please [report it privately](SECURITY.md).

## Also good to know

- **It tells you what was lost.** When a footnote, a formula or a second sound track cannot be carried over, the result says so.
- **The shelf collects files.** Put files from several folders on it, convert them together, and drag the results where you need them.
- **English and Turkish**, with keyboard and VoiceOver support.

## Formats

| Kind | Reads | Writes |
|---|---|---|
| Picture | JPG, PNG, HEIC, TIFF, BMP, WEBP, AVIF, GIF, SVG | JPG, PNG, HEIC, TIFF, BMP, WEBP, AVIF, PDF |
| Document | PDF, DOCX, TXT, MD, RTF, RTFD, HTML, EPUB, PAGES, PPTX, PPT | PDF, DOCX, TXT, MD, RTF, HTML, EPUB; from PDF also XLSX and PPTX |
| Table | XLSX, XLS, ODS, CSV, TSV | XLSX, ODS, CSV, TSV, PDF |
| Subtitles | SRT, VTT | SRT, VTT |
| Sound | WAV, M4A, AIFF, MP3, FLAC, OGG, OPUS | the same (OGG holds Opus) |
| Movie | MOV, MP4, MKV, WEBM, AVI | MOV, MP4, MKV, GIF, M4A, MP3 |
| Archive | ZIP, TAR, GZ | ZIP, TAR, GZ |

The wheel shows only what is possible for the files you chose. The [user guide](docs/user/en.md) describes the limits.

## Tools

| For | Tools |
|---|---|
| Pictures | Edit, Crop, Annotate, Frame, Collage, Redact, Make PDF, Read QR |
| PDF | Merge, Split, Pages |
| Movies | Trim, Crop, Speed, Join, Split, Snapshot, Mute, Redact |
| Sound | Trim, Normalize, Channels, Redact, Audio to Video |
| Several kinds | Compress, Metadata, Extract |

## Installation

1. Download `Torna-0.1.4.dmg` from the [latest release](https://github.com/ethemdemirhan/torna-app/releases/latest). It runs on macOS 14 or later, on Apple silicon and Intel.
2. Open it and drag Torna to **Applications**. Any other folder works too, for example one in your home folder.
3. Open Torna. macOS will say that it could not verify the app, see below.
4. Open **System Settings → Privacy & Security**, scroll down and click **Open Anyway** next to Torna. This is needed once per version. macOS may ask for an administrator password, and an organization can forbid this step on the Macs it manages.

**Why the warning?** Apple checks only apps of developers with a paid membership, and this project has none yet. The app is therefore not notarized. If you do not want to trust a download, build the app from its source. To compare your download with the published checksum:

```sh
shasum -a 256 ~/Downloads/Torna-0.1.4.dmg
```

### Building from source

You need macOS 14 or later and Xcode 26 or later.

```sh
git clone https://github.com/ethemdemirhan/torna-app.git
cd torna-app
scripts/build.sh Release
open .build/Release/Torna.app
```

Version 0.1.0 was tested on Apple silicon with macOS 26 and 27, versions 0.1.1 to 0.1.4 with macOS 27. macOS 14, macOS 15 and Intel Macs have not been tested yet, so reports are welcome.

### Updating

Torna never looks for updates itself. New versions are on the [releases page](https://github.com/ethemdemirhan/torna-app/releases), and **Watch → Custom → Releases** on GitHub tells you about them.

Your files and settings stay. The shelf list is emptied, because Torna has to quit.

- **Downloaded app:** quit Torna, install the new `.dmg` as above and choose **Replace**.
- **Built from source:** run this in the `torna-app` folder. It quits Torna, gets the newest version, builds it and opens it:

```sh
osascript -e 'quit app "Torna"' &&
  git pull --ff-only &&
  scripts/build.sh Release &&
  open .build/Release/Torna.app
```

If you copied the app to **Applications**, replace that copy with the new one from `.build/Release`. macOS may ask once whether Terminal may control Torna, and after an update it may ask for folder permissions again.

## Documentation

| Document | Content |
|---|---|
| [User guide](docs/user/en.md) | Converting, tools, settings, troubleshooting |
| [Architecture](docs/architecture.md) | Processes, modules, the way of a file |
| [Threat model](docs/threat-model.md) | What can go wrong, what is done about it, remaining risks |
| [Logging](docs/logging.md) | Events and error codes |
| [Release](docs/release.md) | Packaging, signing, notarization |
| [Changelog](CHANGELOG.md) | What changed |

## Contributing

Bug reports and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md). Please report security problems privately, as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE). The MP3 encoder (LAME, LGPL) and the WEBP encoder (libwebp, BSD) keep their own licenses, see [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
