# Windows build and test log

Target device planned for verification is iPhone 15 Pro with iOS 27.0.1 (`24A446`). The Windows device inventory did not show an attached Apple Mobile Device or iPhone during this run.

## Swift compiler

```text
Swift version 6.4.4 (swift-6.4.4-RELEASE)
Target: x86_64-unknown-windows-msvc
Build config: +assertions
```

The Windows Foundation regression executable initially needed the explicit Windows Swift SDK and Visual C++ x64 developer environment. With both configured, compilation and execution passed.

```text
swiftc -sdk <Windows.sdk> -swift-version 5 Sources/Core/IconThemeNames.swift Sources/Core/IconLayout.swift Tests/IconThemeNamesTests.swift -o <temporary.exe>
PASS: bundle IDs and scale priorities, 21 icon labels, Misaka artwork classification, Control Center resources, and unsafe paths
```

The Swift compiler frontend parsed the changed application Swift sources in Swift 5 mode. The OpenStep project check confirmed that the app target includes the theming sources and depends on the widget extension. Both input property lists parsed. `git diff --check` passed.

The hardware target probe stopped at the Apple SDK boundary.

```text
swiftc -typecheck -target arm64e-apple-ios16.0 Sources/App/RootView.swift
<unknown>:0: error: unable to load standard library for target 'arm64e-apple-ios16.0'
```

The command uses Facet’s minimum deployment target. The requested runtime remains iOS 27.0.1. Windows had no `xcodebuild` or `xcrun`. Native SwiftUI and Objective-C compilation, linking, signing, installation, and SpringBoard behavior remain unverified.

## Installed NX2Apple packer

```text
pack_ipa.py --help
usage: pack_ipa.py ... out archive_path=source [archive_path=source ...]

pack: 2 entries, 29 bytes
PASS: installed NX2Apple packer smoke ZIP, CRC and content.
Windows file mode carried into ZIP: 0o666
```

The smoke check packaged a temporary text fixture into a regular ZIP and verified its contents. No Facet IPA exists from this run. An Xcode device build is required before checking the IPA’s executable architecture, frameworks and bundle metadata. See the [build and device test instructions](native-icon-theming.md).
