# Add Android to a Swift app with Skip

Use this when an app built for Apple platforms should also run on Android. The route is [Skip](https://skip.dev/docs/) on top of the official [Swift SDK for Android](https://www.swift.org/documentation/articles/swift-sdk-for-android-getting-started.html), with Swift packages that build for Android. This reference gives the structure, the gating, the build and test steps and the limits.

Versions, commands and limits below were read from the linked pages on 2026-11-30 ([Skip 1.9.23](https://github.com/skiptools/skip/releases), Swift 6.4.3, Android NDK r30). Both projects move quickly: read the linked page again before relying on a version, a flag or a limit, and prefer `skip --help` and `skip checkup` over this text when they differ. Supporting Android is a platform strategy decision: record it as an [ADR](../../agent-harness/references/architecture-decisions.md), and get approval before installing Skip, a second Swift toolchain, the Android SDK or an emulator on the user's Mac.

## Choose the route

Skip's documentation advises against converting an existing Xcode app project in place ([project types](https://skip.dev/docs/project-types/)). It offers two routes, and both start by moving the app's code into Swift packages, lowest module first ([local packages](../../swift-package-manager/references/local-packages.md)):

| Route | What you build | Choose it when |
| --- | --- | --- |
| Dual-platform app | A Skip app project created with `skip init`, whose SwiftUI runs on iOS as written and on Android through Jetpack Compose. The existing code moves in. | The app is new, or its UI is ordinary SwiftUI within [what Skip supports](https://skip.dev/docs/modules/skip-ui/). |
| Shared framework | The Xcode app stays as it is. Its model and logic packages become dual-platform Skip frameworks, exported for a separate Android app written in Kotlin and Compose. | The app leans on Apple-only UI or frameworks, or Android needs its own design. |

## Pick the mode per module

Each module sets its mode in `Sources/<Module>/Skip/skip.yml`; a module that does not set one is transpiled ([modes](https://skip.dev/docs/modes/)).

| Mode | What happens on Android | Use it for |
| --- | --- | --- |
| Skip Fuse (`mode: 'native'`) | Swift is compiled for Android with the Swift SDK for Android; generated JNI bridging connects it to Kotlin and Java. | Most modules. Skip recommends it for most apps. |
| Skip Lite (`mode: 'transpiled'`) | Swift source is transpiled to Kotlin and built by the Kotlin compiler. | A module that must call Kotlin or Java APIs directly, or where app size matters most. |

Apps often mix them: native model and UI modules, plus a small transpiled module around an Android API.

## What is shared, transpiled and bridged

| Part | iOS | Android |
| --- | --- | --- |
| Domain, data and feature state in Swift packages | Swift | The same Swift, compiled natively (Fuse) or transpiled (Lite) |
| Foundation, Dispatch, the standard library | Apple's | The Swift SDK's own (Fuse); SkipFoundation and SkipLib on the Kotlin side (Lite) |
| SwiftUI views (dual-platform route) | SwiftUI | SkipUI, a reimplementation of SwiftUI on Jetpack Compose; in Fuse, `import SwiftUI` resolves to SkipFuseUI, which forwards to it |
| `@Observable` models | Observation | Bridged to Compose state by SkipModel and SkipFuse |
| Calls into Kotlin or Java | Not compiled | `#if SKIP` blocks (always transpiled), a transpiled module with bridging, or `AnyDynamicObject`, which is unchecked at compile time |
| Swift API used from hand-written Kotlin (shared-framework route) | Not used | `bridging` with the `kotlincompat` option in `skip.yml`, which exposes Kotlin-native types |
| Apple frameworks with no Android port (StoreKit, HealthKit, PhotoKit, Combine, Core Graphics, Core Animation) | Used directly | Unavailable: a platform seam with an Android implementation, or one of Skip's own modules where one exists |

Skip's documentation does not cover CloudKit, Core Data, SwiftData, WidgetKit, App Intents, or watchOS, tvOS and visionOS targets. Treat each as work each platform keeps: the Apple targets stay in Xcode as they are, and the Android app gets its own persistence, sync, widgets and store integration behind the shared package's protocols.

## Project layout

A Skip app project ([project types](https://skip.dev/docs/project-types/)):

```text
Package.swift            modules, and the Skip build plugin
Skip.env                 name, version and bundle identifier shared by both apps
Project.xcworkspace
Sources/<Module>/        Swift sources
Sources/<Module>/Skip/   skip.yml (mode, bridging, Gradle additions) and any .kt files
Tests/<Module>Tests/
Darwin/                  the Xcode project, xcconfig, Info.plist, entry point
Android/                 the Gradle project: settings.gradle.kts, app/, AndroidManifest.xml
```

Building the app scheme in Xcode also runs the Gradle build and installs on the one running emulator or device; the `SKIP_ACTION` build setting (`launch`, `build` or `none`) controls that. A framework package has no `Darwin` or `Android` folder: Xcode builds its Apple side, and its Android side is built when its tests run or it is exported.

Add dependencies by editing `Package.swift`, not through Xcode's package dialog. A native module takes source dependencies only, no binary targets. A transpiled module can only depend on packages that carry their own `Skip/skip.yml`; any other dependency is left out of the Android build. [Apple's packages](../../swift-package-manager/references/apple-packages.md#versions-and-platforms) (swift-collections, swift-algorithms, swift-async-algorithms) are source packages, so they belong in native modules. Check that a package builds for Android before adopting it, for example with the [Swift Package Index Android filter](https://swiftpackageindex.com/search?query=platform%3Aios%2Candroid).

## Set up

With approval for each install:

```sh
brew install skip                 # Skip's CLI and the dependencies its formula declares
skip checkup --native             # verifies Xcode, the Swift Android SDK, Gradle and the emulator
skip android sdk install          # the matching open-source toolchain, Swift SDK for Android and NDK
skip android emulator create      # then: skip android emulator launch
```

`skip android sdk install` wraps the official flow. Done by hand, that is an open-source Swift toolchain whose version matches the SDK exactly (the guide calls for an open-source toolchain, installed with `swiftly`), then `swift sdk install <bundle URL> --checksum <checksum>` with the values from the [getting-started guide](https://www.swift.org/documentation/articles/swift-sdk-for-android-getting-started.html), and the Android NDK it names with `ANDROID_NDK_HOME` set.

Create projects with `skip init`:

```sh
skip init --native-app --appid=com.example.myapp my-app MyApp MyAppModel
skip init --native-model my-lib MyModule        # a shared framework
```

`--transpiled-app` and `--transpiled-model` create the Lite forms ([CLI reference](https://skip.dev/docs/skip-cli/)).

## Gate platform code

| Condition | In a native (Fuse) module | In a transpiled (Lite) module |
| --- | --- | --- |
| `#if os(Android)` | Swift compiled for Android; it cannot call Kotlin or Java | Transpiled, the same as `#if SKIP` |
| `#if !os(Android)` | Apple platforms only | Apple platforms only |
| `#if SKIP` | Always transpiled, so it can call Kotlin and Java | The same |
| `#if !SKIP` | Native Swift on both platforms | Apple platforms only |
| `#if !SKIP_BRIDGE` | Not used | Wraps the code of a transpiled module that has bridging on |
| `#if canImport(Darwin)`, `canImport(Android)`, `canImport(FoundationNetworking)` | Ordinary Swift, for framework differences | Ordinary Swift |

Transpiled tests run under Robolectric, where `os(Android)` is false; use `#if os(Android) || ROBOLECTRIC` there. In `Package.swift`, limit an Apple-only dependency with `condition: .when(platforms: [.iOS, .macOS])` and an Android-only one with `.when(platforms: [.android])`. The preference order in [multi-platform structure](multi-platform.md#gate-platform-only-code) still holds: a platform-only module first, a condition at a seam second.

## Build and test

```sh
swift build && swift test            # the Apple side of the packages, on the Mac
skip test                            # Apple and Android tests, with a parity report
skip test --android-serial auto      # the Android tests on a running emulator or device
skip app launch --android            # build, install and launch the app
skip export                          # .aar for a framework, .apk and .aab for an app
```

- In a native module only Swift Testing tests run on Android; XCTest cases are not executed there. Transpiled modules run XCTest and Swift Testing as JUnit under Robolectric ([testing](https://skip.dev/docs/testing/)).
- `skip android build` cross-compiles a plain Swift package without Skip's app structure, which is the quickest check that a package builds for Android at all.
- For the shared-framework route, `skip export` writes the `.aar` files the Android app's Gradle project takes; add the framework's own Android dependencies to that app's `build.gradle.kts`.
- A Gradle build is heavy work and an emulator is a second simulator for the host. Take them through the [resource queue](../../agent-harness/references/resource-queue.md): `heavy` for the build, and a key such as `android-emulator` for the emulator.
- Report the Android result separately from the Apple one. An iOS build that passes says nothing about Android.

## Limits to plan for

- **SwiftUI coverage.** SkipUI lists what it supports and how fully; an API it does not list is probably unsupported. Check every screen's APIs against [the table](https://skip.dev/docs/modules/skip-ui/) before promising a dual-platform screen.
- **Bridging.** Some Swift shapes do not cross the bridge, among them key paths, custom subscripts, `inout` and variadic parameters and `OptionSet`, and tuples and closures are capped in size ([bridging](https://skip.dev/docs/bridging/)). Keep a bridged API small and plain.
- **Transpiled Swift.** No macros beyond `@Observable`, no custom property wrappers, no custom operators, no Grand Central Dispatch ([Swift support](https://skip.dev/docs/swiftsupport/)).
- **Size.** A native module adds roughly 60 MB to the Android bundle for the Swift runtime and Foundation; a transpiled app stays near 5 MB.
- **Tooling.** Swift breakpoints do not work from Android Studio, and SwiftUI views in a native module cannot be `private`.
- **Targets.** Skip's documentation gives iOS 16 and Android API 28 as minimums. Do not raise the app's deployment target to adopt Skip without approval.
- **Licence.** Skip has needed no licence key since version 1.7 ([announcement](https://skip.dev/blog/skip-is-free/), 2026-01-21). Its FAQ and its repositories name different open-source licences, so read the `LICENSE` file of the version in use before making a licensing statement.

## Sources

Skip: [modes](https://skip.dev/docs/modes/), [project types](https://skip.dev/docs/project-types/), [CLI](https://skip.dev/docs/skip-cli/), [platform customization](https://skip.dev/docs/platformcustomization/), [dependencies](https://skip.dev/docs/dependencies/), [testing](https://skip.dev/docs/testing/), [SkipUI](https://skip.dev/docs/modules/skip-ui/), [bridging](https://skip.dev/docs/bridging/), [porting](https://skip.dev/docs/porting/), [FAQ](https://skip.dev/docs/faq/). Swift: [Swift SDK for Android getting started](https://www.swift.org/documentation/articles/swift-sdk-for-android-getting-started.html), [Swift 6.3 release](https://www.swift.org/blog/swift-6.3-released/) (first official Android SDK), [swift-android-examples](https://github.com/swiftlang/swift-android-examples), [swift-java](https://github.com/swiftlang/swift-java), [PackageDescription platforms](https://docs.swift.org/swiftpm/documentation/packagedescription/platform).
