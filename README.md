# DCTM iOS app

iOS WKWebView shell around the DCTM static site
(`Gipsy-The-Sheller/Gipsy-The-Sheller.github.io`), mirroring the Android app:
bundled offline web baseline, offline JSON snapshot + Sync, local PDF library,
overlay JSON share sheet, and GitHub Pages web hot updates.

- **Bundled baseline** — CI checks out the website repository and runs
  `scripts/build_android_assets.py` from that repository with
  `--dest DCTM/WebAssets` (the script is platform-neutral despite its name).
  Assets are served by a loopback-only HTTP server on `127.0.0.1:46821`, so
  IndexedDB/localStorage persist under a stable web origin and `fetch()` works
  normally inside WKWebView. A fallback port is tried only if the primary port
  is occupied.
- **Bridge parity** — a `WKUserScript` injects `window.DctmAndroid` at document
  start. Small getters come from cached values pushed by native; operations
  return Promises resolved by the native `WKScriptMessageHandler` (`dctm`).
  The website's PDF library, hot-update, offline share and platform JS accept
  both Android's synchronous bridge and iOS's Promise bridge.
- **Web hot updates** — `WebHotUpdateManager.swift` checks
  `https://gipsy-the-sheller.github.io/android-web-update/latest.json`,
  downloads `dctm-web.zip`, verifies byte count and SHA-256, extracts with
  strict path allowlists and limits, and atomically switches the active version
  stored under Application Support (`web-hot/`). Files from the active hot
  directory override `DCTM/WebAssets`, falling back to bundled files. Changing
  the native app build number discards hot files created for the previous
  shell.
- **PDF library / opening PDFs / sharing** — PDFs live in app-private
  Application Support (`pdfs/`). The app registers as a PDF viewer; PDFs opened
  from Files or another app are imported and surfaced in “我的”. Overlay JSON
  exports open the iOS share sheet. External `http(s)` links open in Safari.

## Versioning

`version.properties` holds `VERSION_NAME` and `VERSION_CODE` (used as
`CFBundleShortVersionString` / `CFBundleVersion` by CI). Keep the build number
in sync with the min app version code required by web hot updates
(`min_app_version_code` in the shared hot-update manifest).

## Build / CI

Local macOS requirements: Xcode 15+, XcodeGen (`brew install xcodegen`),
Python 3, and a sibling checkout of the website repository. Build the web
assets before generating the project:

```bash
python ../Gipsy-The-Sheller.github.io/scripts/build_android_assets.py \
  --repo ../Gipsy-The-Sheller.github.io --dest DCTM/WebAssets
xcodegen generate
open DCTM.xcodeproj
```

`.github/workflows/ci.yml` runs on macOS, builds the bundled web assets,
generates the Xcode project with XcodeGen, compiles an **unsigned** Release IPA
for `iphoneos`, verifies `DCTM.app/WebAssets/dctm/index.html`, uploads
`DCTM-<version>-unsigned.ipa` + `.sha256` as a workflow artifact, and runs the
simulator unit tests (`DCTMTests`) covering bundled asset lookup, `PdfStore`,
the loopback HTTP server, and an end-to-end hot-update
download/verify/extract/activate/reset flow against a local fixture.

## Signing / distribution

This repository does not include Apple signing credentials. The CI artifact is
an unsigned IPA intended for signing on a Mac or with a sideloading tool:

- **Free Apple ID / personal team**: sign the unsigned IPA with Sideloadly,
  AltStore or Xcode (7-day provisioning, limited app IDs/devices).
- **Paid Apple Developer Program**: open `DCTM.xcodeproj` on a Mac, select a
  team and provisioning profile, or add certificate/profile secrets to a
  release workflow to export a signed IPA for Ad Hoc / TestFlight / App Store.
- App Store review: web hot updates that change HTML/CSS/JS should be reviewed
  against Apple's guidelines for downloaded code; keep payloads to web content
  and ensure the bundled baseline remains functional.

## Notes

- Deployment target iOS 15.0; package dependency: ZIPFoundation (SPM).
- App bundle id: `org.gipsythesheller.dctm`.
- The loopback server only binds `127.0.0.1` and serves GET/HEAD from
  `DCTM/WebAssets` or the active hot-update directory with path traversal
  checks.
- `DCTM/WebAssets/` and `DCTM.xcodeproj/` are generated and ignored by git.
