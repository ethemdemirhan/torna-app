# Engines

Third-party encoders, approved on 2026-12-23. They only receive pixels and samples that the conversion service has already decoded, never a file from outside.

| Library | Version | Source | SHA-256 of the archive | License |
|---|---|---|---|---|
| libwebp | 1.6.0 | https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.6.0.tar.gz | `e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564` | BSD-3-Clause |
| LAME | 4.1 | https://sourceforge.net/projects/lame/files/lame/4.1/ | `9e429838b6f7d222c1c8b13aba22adf51a3dbb5e85ef835a1a9dc3d17967bb11` | LGPL-2.0-or-later |

Both hashes match the ones that Homebrew uses.

- The source files are unchanged. `SHA256SUMS` lists all of them and `scripts/lint.sh` compares them.
- Left out: every decoder, tools, tests, and code for processors that a Mac does not have. Some headers with `dec` in their name remain, because the encoder includes them.
- Written here: `Package.swift`, `Mp3Encoder/config.h`, `Mp3Encoder/include/module.modulemap` and `WebPEncoder/include/WebPEncoder.h`.
- Both encoders are linked into the conversion service. The license of LAME asks that people can use a changed version of it: the whole source of the app is public, so they replace `Sources/Mp3Encoder` and build again. A release must therefore always have its source code and the license text of LAME next to it.

To update a library: get approval, check the archive against two sources, copy the same files, run `find Sources ... | shasum -a 256` again, update this table and `scripts/sbom.sh`.
