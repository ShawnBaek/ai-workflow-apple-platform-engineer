# Share code through local Swift packages

Write a piece of logic once. When a second place needs it, both places use the same code; when a second build target needs it, that code lives in a local Swift package in the repository. This reference owns where shared code goes and how the package is managed. [Design-system packages](../../apple-platform-ui/references/design-system-package.md) cover shared UI, and [multi-platform structure](../../apple-platform-engineer/references/multi-platform.md) covers which targets share what.

## Decide where the code goes

Search before writing: the type, function or formatter the change needs may exist under another name (search the symbol, the string literals it would contain, and the packages' public API). A data structure or sequence algorithm may already exist in [Apple's packages](apple-packages.md).

| The logic is needed | Do this |
| --- | --- |
| Once | Keep it where it is used. Do not extract for a use that may never come. |
| A second time in the same target | Use one function or type in that target from both places. Do not copy it. |
| By a second build target (an extension, a widget, a watch app, another platform's app, another feature module) | Move it into a local package and link the product to each target. Do not add the source file to a second target's membership instead: that compiles it twice, under two targets' settings. |
| By a second repository | It is a versioned remote package: a separate decision with its own release and compatibility cost. Ask first. |

Two pieces of code are the same logic when they change for the same reason. Code that only looks alike today, such as two screens' unrelated validation rules, stays separate; merging it couples things that will diverge. Say which case applies when a reviewer asks.

A move the task needs (the second target appears in this change) is part of the task. A duplicate noticed in code the task does not touch is a reported follow-up, not a drive-by refactor ([before coding](../../apple-platform-engineer/references/before-coding.md#5-think-before-writing-code)).

## Lay out the package

Follow the project's convention when it has one. Otherwise put local packages in `Packages/` at the repository root, one package per layer or feature, each with its own tests:

```text
Packages/
  AppCore/            domain models, use cases, validation, formatting; no UI imports
  AppData/            persistence, networking, sync; depends on AppCore
  DesignSystem/       tokens and reusable views; no domain types
  FeatureNotes/       one feature's state and views; depends on the three above
MyApp.xcodeproj       thin app targets: entry point, scenes, platform shell
```

Dependencies point one way: features depend on the design system, data and core; data depends on core; core depends on nothing of the app. A lower layer never imports a higher one, and two features do not import each other; what both need moves down. A cycle is a design error, not something to break with a protocol added for the purpose.

One package can hold several targets when they version and ship together. Split into several packages when a target has heavy dependencies that other consumers (a watch app, a widget) must not link.

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "AppCore",
  defaultLocalization: "en",
  platforms: [.iOS(.v17), .macOS(.v14), .watchOS(.v10)],
  products: [
    .library(name: "AppCore", targets: ["AppCore"])
  ],
  targets: [
    .target(name: "AppCore", resources: [.process("Resources")]),
    .testTarget(name: "AppCoreTests", dependencies: ["AppCore"]),
  ]
)
```

- **Platforms.** List every platform a consuming target builds for, at the project's minimum versions. Do not raise a deployment target to make a package compile.
- **Dependencies between local packages** use a relative path: `.package(path: "../AppCore")`. A local package has no version and no `Package.resolved` pin.
- **Access.** Only the API other modules call is `public`. Use `package` access for what the package's own targets share, and leave the rest internal. A type made `public` only for a test is a sign the test belongs in the package.
- **Resources.** Declare them in the target and load them with `Bundle.module`; string catalogs need `defaultLocalization`.
- **Extensions.** Code a widget or app extension links must not call APIs that are unavailable there, such as `UIApplication.shared`. Keep that code in the app target or mark it `@available(iOSApplicationExtension, unavailable)`.

## Add it to the Xcode project

Adding a package or linking a product edits the project file, so it goes through `xcode-project-workflow`'s project gate and format rules. Add the folder as a local package (File > Add Package Dependencies… > Add Local…, or the project format's equivalent edit), then add the library product to each target that uses it under Frameworks, Libraries, and Embedded Content. Link a product only to the targets that import it.

## Test and build it

A package without UIKit or AppKit-only code builds and tests on the Mac with no Simulator:

```sh
swift build --package-path Packages/AppCore
swift test --package-path Packages/AppCore
```

That run still takes the host's `heavy` turn in the [resource queue](../../agent-harness/references/resource-queue.md), but no Simulator, which is one reason logic belongs in packages. A package target that imports UIKit, or code behind `#if os(iOS)`, is not compiled by that host build: build or test it through the app's scheme for each platform that consumes it.

## Move existing code

1. Move the files with `git mv` so history follows them, together with their tests.
2. Change nothing else in that commit: same names, same behavior. Adjust access (`public`, `package`) and imports only as far as the move requires.
3. Switch every existing caller to the package in the same pull request, and delete the old copy. Two live copies after the move is the failure this rule exists to prevent.
4. Build every target that links the product, not only the one being worked on.

## What stays out of a package

- The app entry point, scenes, and code bound to one target's entitlements, `Info.plist` or capabilities.
- A screen that exists once and shares nothing.
- Glue that only wires packages together for one app.

## Review signals

- The diff adds a function, formatter, parser, validator or view whose body matches one elsewhere in the repository.
- A source file gains membership in a second target instead of moving to a package.
- A package imports a higher layer, or a `public` appears with no caller outside the module.
- A shared package change was built for one platform only.

Sources: [Organizing your code with local packages](https://developer.apple.com/documentation/xcode/organizing-your-code-with-local-packages), [Bundling resources with a Swift package](https://developer.apple.com/documentation/xcode/bundling-resources-with-a-swift-package), [PackageDescription](https://docs.swift.org/swiftpm/documentation/packagedescription/), [SE-0386 `package` access](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0386-package-access-modifier.md).
