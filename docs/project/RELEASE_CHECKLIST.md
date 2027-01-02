# Release checklist (Android)

How a PaperWarden APK is made and published. iOS is not released yet.

## The signing key

- One key signs every release. Android installs an update only if it is signed
  with the same key as the app already there, so a lost key means every user
  has to remove the app, with its settings, and install it again.
- One maintainer holds the key, in a password-protected keystore outside the
  repository, with a backup on a separate device or drive. The password is kept
  apart from both.
- No build, script, CI job or repository secret holds the key or its password.
  Gradle signs with the debug key only, and `scripts/release_android.py sign`
  signs the finished APK again with `apksigner`, which asks for the password.
- A leaked key is a security incident: stop publishing, tell users through a
  security advisory, and make a new key.

The key is made once:

```sh
keytool -genkeypair -keystore <outside the repository>/paperwarden-release.jks \
  -alias paperwarden -keyalg RSA -keysize 4096 -validity 10000 -dname "CN=PaperWarden"
```

Its certificate's SHA-256, which anyone can compare with
`apksigner verify --print-certs`, is recorded in the notes of the first release
and must be the same in every later one.

## Before

- [ ] `version` in `apps/mobile/pubspec.yaml` is new, its build number is higher
      than the last one, and `appVersion` matches.
- [ ] `CHANGELOG.md` and `docs/project/releases/<version>.md` are written.
- [ ] The pull request with them is approved by the other maintainer and merged.
- [ ] Every required check on `main` passes for that commit.
- [ ] The Release gate workflow passes for that commit.

## Build, sign and try

From a clean checkout of that commit, with `ANDROID_HOME` and `JAVA_HOME` set:

```sh
python scripts/release_android.py build
python scripts/release_android.py sign --keystore <path to the keystore>
```

`build` refuses changes that are not committed, a missing engine or OCR model, a
permission the invariants forbid, and a library for an ABI the app was not built
for. `sign` refuses the debug key. The signed APK and `SHA256SUMS` are in
`apps/mobile/build/release`.

- [ ] `commit.txt` there names the merged commit.
- [ ] The signed APK installs on a real phone, over the last release if there is
      one, and keeps its data.
- [ ] On that phone: open and search a PDF, scan a page, and run Convert, Merge,
      Redact, Fill in form, Batch, Security check and App Lock.

## Publish

- [ ] Tag the commit `v<version>`.
- [ ] Make a GitHub release from the tag, marked as a pre-release while the
      version is below 1.0, with the notes, the APK and `SHA256SUMS`.
- [ ] Download the APK from the release and compare its SHA-256.
