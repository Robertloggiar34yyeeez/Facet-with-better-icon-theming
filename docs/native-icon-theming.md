# Native icon theming

## Feature and compatibility report

| Surface | Available in this branch | Verification boundary |
| --- | --- | --- |
| App Icons | Files folder import for flat bundle-ID PNGs, `.theme` folders and `IconBundles`. Installed-app matching, previews, search, per-app overrides, saved selection, one explicit batch, individual and bulk restoration, and respring. | Uses the existing application catalog backend. It scans installed user app bundles, checks for supported catalog renditions before a batch write, and verifies the reopened catalog against the full intended bytes. SpringBoard rendering, app launch, and restoration still require iPhone 15 Pro testing. System app bundles, loose app icons, and full layered-icon replacement are outside the verified scope. |
| Settings Icons | Folder and archive import, matching of loose named PNGs to 12 Settings rows, manual PNG overrides, variant selection, saved selection, preview reset, and exportable inventory. | Facet previews user-provided artwork. The tab performs zero Settings system writes. The existing app-icon writer targets application icon renditions and does not establish a Settings row replacement path. |
| Control Center | Folder and archive import, matching of loose named PNGs to nine module labels, manual overrides, saved variants and selections, preview reset, and a compiled-resource inventory. | Facet detects imported artwork. Live module enumeration and system icon replacement are unverified. A compiled catalog or animation listing is metadata only. |

The target is iPhone 15 Pro with iOS 27.0.1, build `24A446`. Apple supports the firmware on this device. Facet’s upstream verification notes cover other model/build combinations, so they cannot confirm this update’s native catalog workflow for the iPhone 15 Pro. The native tab uses Facet’s existing runtime system-access gate. The new tab UI does not create WebClips or Shortcuts. [Apple developer release listing](https://developer.apple.com/news/releases/) · [Apple firmware compatibility](https://support.apple.com/en-us/100100) · [Facet’s vendored compatibility notes](../Sources/Terminus/UPSTREAM_README.md)

Facet matches a backup to its original catalog path and app build before apply or restore. If an app has been updated, or a previous Facet build created a backup without version metadata, Facet preserves the backup and refuses to write from it. Batch apply stops on the first failure or unverified write. Earlier writes remain eligible for restoration. Bulk restore attempts each available installed backup and reports skipped or failed targets. A catalog verification message describes the saved bytes. Check the rendered icon after respring.

### Theme inputs

- **App Icons.** In Files, choose a folder containing square PNGs such as `com.example.app.png`, or a theme folder containing `IconBundles/com.example.app@3x~iphone.png`. Facet prefers the plain bundle-ID PNG, then the highest supported scale, and tries other candidates if the preferred artwork is unreadable. An app must appear in Facet’s installed catalog list to match. Touch and hold a matched row to choose an override.
- **Settings Icons.** Use loose artwork named for a row, such as `Wi-Fi.png` or `General@3x.png`. A package or folder can contain `SettingsIcons` or `PreferencesIcons`. A loose PNG within the observed legacy Misaka Settings artwork layout can be inventoried. If its filename is abbreviated, choose it manually for a row. Facet reads artwork and never executes package directives.
- **Control Center.** Use a folder or archive containing `ControlCenterIcons` or a Plampy-style `Icon` folder, or choose individual PNGs for module previews. Files such as `Flashlight.png` or `Screen Recording.png` can match by name. Recognized compiled catalogs and animations appear in the resource inventory.

The published Classic Settings 1.1 `.misaka` sample uses ZIP packaging and lists 59 PNG entries under its artwork folder. All 59 entries are encrypted, so this sample cannot be previewed as distributed. Import loose artwork exported by the package author or an unencrypted artwork-only package. The format documentation describes template directives and configuration that Facet does not interpret. [Classic Settings catalog listing](https://github.com/EPOS05/eposbox/blob/main/misaka.json) · [Public Misaka format documentation](https://github.com/jailbreakly/misaka26/blob/main/Document.md)

## Building and packaging

The installed NX2Apple launcher is at `%USERPROFILE%\OneDrive\Desktop\NX2Apple\NX2Apple.exe`. Its Windows compiler path targets NX2Apple’s game-port projects. It uses a UIKit port of NX2Apple’s own launcher on Windows and provides no Facet-style SwiftUI/Xcode project import. The installed engine includes `dm/ios/tools/pack_ipa.py`, which packages a compiled bundle through a separate command-line interface. [NX2Apple Windows build documentation](https://github.com/LNPANDY/NX2Apple/blob/main/frontend-qt/README.md)

This checkout needs an Apple silicon Mac or an authorized remote Mac with Xcode 27 and its iOS SDK. The checked-in project contains the targets and device architecture settings. The local Windows Swift toolchain can run host checks but has no iOS SDK. The inactive macOS 14 VM configured on this computer is below Xcode 27’s supported macOS minimum. [Xcode system requirements](https://developer.apple.com/xcode/system-requirements/) · [Xcode 27 release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes)

From the repository on that Mac, build both targets, retaining the Xcode log. The signing team and installation identity are specific to the device and Apple developer account.

```bash
set -o pipefail
mkdir -p build
xcodebuild -project Facet.xcodeproj -scheme Facet \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath "$PWD/build/DerivedData" CODE_SIGNING_ALLOWED=NO build \
  2>&1 | tee build/xcodebuild.log
```

Run the installed NX2Apple engine packer on the compiled app. Use a POSIX filesystem to preserve executable modes and any framework symlinks. The Windows packer smoke check showed that its ZIP entries carry the local file mode, which had no execute bits.

```bash
APP="$PWD/build/DerivedData/Build/Products/Release-iphoneos/Facet.app"
test -x "$APP/Facet" && test -x "$APP/PlugIns/FacetWidgets.appex/FacetWidgets" &&
  python3 /path/to/nx2apple/engine/dm/ios/tools/pack_ipa.py \
    "$PWD/build/Facet.ipa" "Payload/Facet.app=$APP"
```

After packaging, verify the ZIP and both bundled binaries. For signing, inspect a separately signed copy through Xcode or your device signing workflow and verify that the app and widget use matching provisioning.

```bash
unzip -t build/Facet.ipa
VERIFY_DIR="$(mktemp -d)"
unzip -q build/Facet.ipa -d "$VERIFY_DIR"
APP="$VERIFY_DIR/Payload/Facet.app"
WIDGET="$APP/PlugIns/FacetWidgets.appex"
for binary in "$APP/Facet" "$WIDGET/FacetWidgets"; do
  test -x "$binary" || exit 1
  xcrun lipo -verify_arch arm64e "$binary" || exit 1
  xcrun vtool -show-build "$binary"
  xcrun otool -L "$binary"
done
plutil -p "$APP/Info.plist"
plutil -p "$WIDGET/Info.plist"
find "$APP" -name '*.framework' -print
```

Confirm that `vtool` reports the iOS device platform for both executables, both property lists name the correct executables, and the extension declares the WidgetKit extension point. Compare `otool` dependencies with the embedded bundles and the iOS SDK’s system libraries. Retain the SHA-256 of the exported IPA and keep the build and verification logs together. The unsigned IPA is an intermediate artifact.

## Installation and on-device test

1. Use Xcode Devices and Simulators or Apple Configurator to install a properly provisioned build on the connected iPhone. Confirm the phone is already on iOS 27.0.1 and record the displayed build. A compatible iOS version and successful launch do not by themselves establish native backend access. If Facet reports that access is unavailable, the Settings and Control Center preview tests remain independent.
2. Verify the five tabs and confirm that More opens the existing Backups and About pages. Check search, Dynamic Type and VoiceOver, including selected rows and import errors.
3. Use a removable test app with catalog-backed artwork. Record its original Home Screen icon. Import a theme with matching and nonmatching bundle IDs, a corrupt PNG, and a second valid artwork variant. Verify the match count, override a single icon, exercise Select All and Deselect All, relaunch, and check the saved selection.
4. Apply to one test app first. After a verified catalog write, respring and compare the Home Screen icon. Launch the themed app. Then try a second eligible app in the same batch. Exercise restoration for one app and Restore All, respring, compare both original icons, and relaunch both apps.
5. In Settings Icons and Control Center, verify folder, archive and individual artwork imports, report export, selection persistence and preview reset. Check the actual iOS surfaces to confirm that the preview workflows leave their icons intact. Check that bad input preserves the last saved preview.

See the [Windows build and test log](native-icon-theming-build.md) for what ran on the development computer.
