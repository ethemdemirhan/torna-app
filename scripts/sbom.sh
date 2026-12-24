#!/bin/bash
# Writes a CycloneDX SBOM to standard output. The components are those in Engines/README.md;
# scripts/lint.sh fails when another one is added.
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(sed -n 's/^MARKETING_VERSION = //p' Config/Shared.xcconfig)
bundle=$(sed -n 's/^APP_BUNDLE_ID = //p' Config/Brand.xcconfig)
cat <<JSON
{
  "bomFormat": "CycloneDX",
  "specVersion": "1.6",
  "version": 1,
  "metadata": {"component": {"type": "application", "bom-ref": "$bundle", "name": "$bundle", "version": "$version"}},
  "components": [
    {"type": "library", "bom-ref": "libwebp", "name": "libwebp", "version": "1.6.0", "purl": "pkg:generic/libwebp@1.6.0",
     "cpe": "cpe:2.3:a:webmproject:libwebp:1.6.0:*:*:*:*:*:*:*", "licenses": [{"license": {"id": "BSD-3-Clause"}}],
     "externalReferences": [{"type": "distribution", "url": "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.6.0.tar.gz",
       "hashes": [{"alg": "SHA-256", "content": "e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564"}]}]},
    {"type": "library", "bom-ref": "lame", "name": "lame", "version": "4.1", "purl": "pkg:generic/lame@4.1",
     "cpe": "cpe:2.3:a:lame_project:lame:4.1:*:*:*:*:*:*:*", "licenses": [{"license": {"id": "LGPL-2.0-or-later"}}],
     "externalReferences": [{"type": "distribution", "url": "https://downloads.sourceforge.net/project/lame/lame/4.1/lame-4.1.tar.gz",
       "hashes": [{"alg": "SHA-256", "content": "9e429838b6f7d222c1c8b13aba22adf51a3dbb5e85ef835a1a9dc3d17967bb11"}]}]}
  ],
  "dependencies": [{"ref": "$bundle", "dependsOn": ["libwebp", "lame"]}]
}
JSON
