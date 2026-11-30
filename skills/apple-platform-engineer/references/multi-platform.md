# Structure an app for several Apple platforms

Use this when an app supports, or is about to support, more than one of iOS, iPadOS, watchOS, macOS, tvOS and visionOS, including a foldable iPhone. It says what goes in shared packages, what each platform keeps, how the targets are laid out and how platform-only code is gated. Write the result into the [design before the split](before-coding.md#2-design-before-splitting-the-work); [local packages](../../swift-package-manager/references/local-packages.md) owns the package mechanics and [design-system packages](../../apple-platform-ui/references/design-system-package.md) the shared UI.

The project's supported platforms come from its targets and the request, not from this list: do not add a platform, a target or a deployment-target change that the task did not ask for.

## What is shared and what each platform keeps

| Shared, in local packages | Kept by each platform's target |
| --- | --- |
| Domain: models, rules, use cases, validation, formatting | App entry point and scenes (window groups, settings, menu bar extras, immersive spaces) |
| Data: persistence, networking, sync, caching | The navigation shell: tabs, sidebar, split view, stack |
| Feature state: view models, reducers, routing decisions | Input handling: touch, pointer and keyboard, Digital Crown, remote focus, gaze and pinch |
| Design tokens and the views that every platform shows with the same UI framework | Platform frameworks: widgets and complications, watch connectivity, menus and windows, top shelf, volumes |
| Strings, shared assets, test fixtures | Entitlements, capabilities, `Info.plist`, icons, store metadata and screenshots |

Sharing follows the UI framework. Views are built once for the platforms that render them with the same framework, laid out from the space they are given. Where two platforms use different frameworks (UIKit beside AppKit) or a platform needs its own presentation, share the state and logic and record the views as a platform seam.

## What each platform asks for

| Platform | Target and structure | What differs |
| --- | --- | --- |
| iPhone | The iOS app target | Compact width, one column, touch. |
| Foldable iPhone | The same iOS target; no separate build | The window changes size and shape while the app runs, when the device opens, closes or rests half open. Lay out from the current size and size class, keep state across the change, and check each posture on the foldable Simulator the selected Xcode provides. An app pinned full screen (`UIRequiresFullScreen`) cannot adapt; report the key instead of working around it. |
| iPad | The same iOS target | Regular width, columns, resizable and multiple windows, pointer, hardware keyboard and its shortcuts, drag and drop. |
| Mac | A native macOS destination or target (SwiftUI or AppKit) for a new app. An app that already ships with Mac Catalyst keeps it unless an accepted decision changes that. | Menus and commands, a Settings scene, several windows, keyboard-first use, denser layout, no touch. |
| Apple Watch | Its own watchOS app target, with widgets for complications | Glanceable screens, Digital Crown, short sessions, background limits; data from the phone or the cloud. Link only light packages. |
| Apple TV | Its own tvOS target, with a top shelf extension when needed | The focus engine and remote, ten-foot type and spacing, no direct touch, little guaranteed local storage. |
| Apple Vision Pro | A native visionOS destination or target; a compatible iPad app is the smaller step | Windows, volumes and immersive spaces, ornaments, hover effects, larger targets, depth. |

Each row's detail belongs to Apple's guidance for that platform; read it through [Apple official-first routing](../../xcode-project-workflow/SKILL.md#apple-official-first-routing) before designing for one you have not built for in this project.

## Lay out the targets

Keep app targets thin: entry point, scenes, the platform's shell and its platform-only integrations. Everything else is a package product they link.

```text
Packages/
  AppCore/          every platform
  AppData/          every platform
  DesignSystem/     every platform; tokens may differ per platform
  FeatureNotes/     state for every platform, views for those sharing a UI framework
Apps/
  MyApp/            iOS and iPadOS (and macOS or visionOS when one target has those destinations)
  MyAppMac/         macOS, when it is a separate target
  MyAppWatch/       watchOS app, plus its widget extension
  MyAppTV/          tvOS
Shared extensions   widgets, intents, share: each links only the packages it needs
```

One target with several destinations suits platforms that share scenes and most UI. A separate target per platform suits platforms with their own shell. Either way the packages are the same. Choosing or changing this layout for an existing app is a significant decision: record it as an [ADR](../../agent-harness/references/architecture-decisions.md) and get it accepted before moving code.

Each package's `platforms:` lists every platform a consumer builds for. A target that a watch app or a widget links must not pull in dependencies those cannot use; split the package rather than gating half of it.

## Gate platform-only code

Prefer, in this order:

1. **A platform-only target or file set.** Code that only one platform uses lives in that platform's target or package, where it needs no condition.
2. **`#if canImport(UIKit)`** (or `AppKit`, `WatchConnectivity`, `ActivityKit`) when the question is whether a framework exists.
3. **`#if os(watchOS)`** when the question is the platform's behavior, with `#if targetEnvironment(macCatalyst)` or `targetEnvironment(simulator)` for those cases.
4. **`@available` and `if #available`** for OS versions. Never use `#if` for a version.
5. **`.when(platforms:)`** in `Package.swift` for a dependency or setting that only some platforms take.

Keep conditions at the seam. One small wrapper (a `PlatformImage` typealias, a pasteboard or haptics protocol with one implementation per platform) is a seam; `#if os` scattered through view bodies and view models is a second implementation in disguise. A larger difference is a protocol in the shared package with an implementation injected by each platform's target.

```swift
#if canImport(UIKit)
  import UIKit
  public typealias PlatformImage = UIImage
#elseif canImport(AppKit)
  import AppKit
  public typealias PlatformImage = NSImage
#endif
```

## Verify across platforms

A change to a shared package can break a platform that was not opened. Before calling it done:

- Build every app target that links the changed product. A host `swift build` proves macOS only.
- Run the logic tests once, on the Mac, from the package. Do not repeat them per platform.
- Check the UI on each platform whose presentation the change can affect, at its narrow and wide sizes, and on a foldable iPhone in each posture when the app supports one.
- Take each build and each Simulator through the [resource queue](../../agent-harness/references/resource-queue.md): several platforms means several builds, one after another, not several at once.
- Report a platform that was not built or checked as unverified, by name.

## Sequence the work

Extending a feature to another platform moves what can be shared into packages first and switches the existing platform over, in a pull request that leaves every target building. The new platform's shell and seams follow in the next one. [Before coding](before-coding.md#2-design-before-splitting-the-work) owns that order and the worker brief.
