# Third-party notices

The [MIT License](LICENSE) covers the code written for this project. It does not cover the two libraries below, which are in `Engines/Sources` and keep their own licenses.

| Library | Version | Used for | License | Text |
|---|---|---|---|---|
| [LAME](https://lame.sourceforge.io) | 4.1 | Writing MP3 | LGPL-2.0-or-later | [COPYING](Engines/Sources/Mp3Encoder/COPYING), [LICENSE](Engines/Sources/Mp3Encoder/LICENSE) |
| [libwebp](https://chromium.googlesource.com/webm/libwebp) | 1.6.0 | Writing WEBP | BSD-3-Clause | [COPYING](Engines/Sources/WebPEncoder/COPYING), [PATENTS](Engines/Sources/WebPEncoder/PATENTS) |

- The source files of both libraries are unchanged. What was left out and what was added is listed in [Engines/README.md](Engines/README.md).
- LAME is linked into the conversion service. To use a changed version, replace [its source](Engines/Sources/Mp3Encoder) and build the app again with `scripts/build.sh Release`. Everything needed for that is in this repository.
- The license texts are also inside the built app, in `Contents/Resources`.
