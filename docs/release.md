# Release

**English** · [Türkçe](tr/release.md)

A release, a tag and `git push` need the approval of the project owner. The steps marked **membership** have not been done yet, because they need a paid Apple Developer membership.

## For this Mac

`scripts/package.sh` makes a Release build, checks the bundle and puts a `.dmg`, an SBOM and SHA-256 checksums into `dist/`. macOS refuses this file on other Macs, because Apple has not approved it.

## For others, without a membership

`SIGN_ID=- scripts/package.sh` signs ad hoc. Never publish a build signed with an Apple Development certificate: the certificate contains the developer's email address. Users have to allow the app once in **System Settings → Privacy & Security**. The service can then check only the name of the app, not its team (T01 in the [threat model](threat-model.md)), and macOS may ask for folder permissions again after an update.

## For others, with a membership

1. **(membership)** Join the Apple Developer Program. Create a **Developer ID Application** certificate in Xcode → Settings → Accounts → Manage Certificates.
2. **(membership)** Store the notarization credentials in the keychain. Type the password only when the command asks for it, and never put it into a file: `xcrun notarytool store-credentials release`
3. Raise the version numbers in `Config/Shared.xcconfig` and update `CHANGELOG.md`.
4. `scripts/test.sh`, `scripts/damage.sh 60`, `scripts/analyze.sh`, `scripts/sanitize.sh` and `scripts/vulnerabilities.sh` have to pass.
5. Try the new build on the screen by hand: the three wheels, one conversion of each kind, some tools, shelf, history and settings.
6. `SIGN_ID="Developer ID Application: …" NOTARY_PROFILE=release scripts/package.sh`
7. Download the `.dmg` in another user account or on another Mac and open it. There must be no warning, and `spctl --assess` has to pass.

Step 6 could not be tested without the membership. Folder permissions survive a new signature when the Team ID stays the same.

## After a release

- Run `scripts/vulnerabilities.sh` regularly. When libwebp or LAME is updated, `Engines/README.md` and `SHA256SUMS` change together.
- LAME is linked into the service. The LGPL asks that people can build the app with a changed LAME, so publish the complete source of every release. The license texts are inside the bundle.
- Security reports arrive through GitHub, see [SECURITY.md](../SECURITY.md). **Private vulnerability reporting** has to be switched on in the repository settings.
