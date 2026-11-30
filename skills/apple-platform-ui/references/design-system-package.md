# Build repeated UI from a design-system package

Views that repeat across screens are built once, in a local package, and screens are composed from them. This reference says what belongs in that package, how its components are shaped, and where the rule stops. [Local packages](../../swift-package-manager/references/local-packages.md) owns the package mechanics.

## What the rule covers

Not every screen can be assembled from shared parts, and the rule does not ask for that. It targets what repeats:

| Belongs in the package | Stays in the feature or app |
| --- | --- |
| Tokens: colors, type styles, spacing, radii, durations | A screen's own layout and composition |
| Control styles: button, toggle, text field, label styles | Navigation, sheets and routing |
| List parts: rows, cells, section headers, swipe-action sets | Feature state, view models and domain types |
| Cards, badges, avatars, chips, progress and rating views | A one-off view such as a hero, an editor canvas or onboarding art |
| Empty, loading and error states | Platform chrome: menus, toolbars' contents, window scenes |

Apply it at the second use. A row, card or control that appears on a second screen is built once and both screens use it: in the project's design-system package where it has one, or under the project's own convention for shared views. In a project with neither, the two screens share one view in their target, and the package is proposed once a second target or feature module needs it ([local packages](../../swift-package-manager/references/local-packages.md#decide-where-the-code-goes)). A view used once stays in its feature, still built from the package's tokens. A bespoke screen is fine; a second hand-built copy of an existing row is not.

Do not migrate an existing app wholesale. Move a component when the task touches its second use, and report the other duplicates as follow-ups.

## Shape the package

```text
Packages/DesignSystem/
  Sources/DesignSystem/
    Tokens/        Spacing.swift, Radius.swift, Typography.swift, Palette.swift
    Styles/        PrimaryButtonStyle.swift, FieldStyle.swift
    Components/    ListRow.swift, SectionHeader.swift, StatusBadge.swift, EmptyState.swift
    Resources/     Colors.xcassets
  Tests/DesignSystemTests/
```

- **No domain types.** A component takes plain values and view slots, never the app's models. The feature maps its model to the component, so the package depends on nothing above it and every feature can use it.
- **Style before wrapper.** For a system control, ship a `ButtonStyle`, `LabelStyle`, `ToggleStyle` or `ViewModifier` rather than a wrapper view, so the control keeps its behavior and accessibility.
- **Slots for the parts that vary.** Leading and trailing content are generic view parameters, not an enum of every case a screen has needed so far.
- **Layout from the space given.** A component sizes from its container, Dynamic Type and size class, never from a device name or screen size, so one component serves a phone, a resizable or folded window, a Mac window and a watch.
- **Accessibility inside.** Labels, traits, minimum hit targets, Dynamic Type up to accessibility sizes, dark appearance and right-to-left layout are part of the component, not left to each screen.
- **Tokens mirror the design source.** Name tokens after the design file's styles and variables, so a design change is one edit. The project's design source stays the authority: where the project changes its design file first, change it there before the token.

```swift
import SwiftUI

public enum Spacing {
  public static let small: CGFloat = 8
  public static let medium: CGFloat = 16
}

public struct ListRow<Leading: View, Trailing: View>: View {
  private let title: String
  private let subtitle: String?
  private let leading: Leading
  private let trailing: Trailing

  public init(
    title: String, subtitle: String? = nil,
    @ViewBuilder leading: () -> Leading = { EmptyView() },
    @ViewBuilder trailing: () -> Trailing = { EmptyView() }
  ) {
    self.title = title
    self.subtitle = subtitle
    self.leading = leading()
    self.trailing = trailing()
  }

  public var body: some View {
    HStack(spacing: Spacing.medium) {
      leading
      VStack(alignment: .leading, spacing: Spacing.small / 2) {
        Text(title).font(.body)
        if let subtitle {
          Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
        }
      }
      Spacer(minLength: Spacing.small)
      trailing
    }
    .accessibilityElement(children: .combine)
  }
}
```

A screen then composes it and keeps its own knowledge of the model:

```swift
List(notes) { note in
  ListRow(
    title: note.title, subtitle: note.preview,
    leading: { Image(systemName: note.isPinned ? "pin.fill" : "note.text") })
}
```

## UIKit and mixed projects

The rule is the same with other tools: shared cells, content configurations (`UIContentConfiguration`), control subclasses and color and font providers live in the package, and view controllers compose them. A SwiftUI component can serve a UIKit list through `UIHostingConfiguration`. Keep the feature's storyboard, programmatic or hybrid construction; a design-system package does not justify converting it ([storyboards and hybrid UI](storyboards-and-hybrid.md)).

## Preview every component

Each component has a `#Preview` in the package that shows the states a screen can put it in: default, long text, missing optional parts, an accessibility text size and dark appearance. A package preview builds the package, not the app, so it renders sooner than a screen preview. `xcode-preview-design` owns the preview loop and the review of what it shows.

## Across platforms

One component serves every platform that uses the same UI framework. A platform difference inside a component is a small, named seam (`#if os(watchOS)` around one modifier, or a token with per-platform values), not a second component. Platform-only presentation, such as a tvOS focus treatment or a visionOS ornament, wraps the shared component from the platform's own target. [Multi-platform structure](../../apple-platform-engineer/references/multi-platform.md) decides what is shared.

## Review signals

- A screen builds a row, card, badge or empty state by hand that the package already has, or that another screen also builds by hand.
- A literal color, font size, spacing or radius appears in a screen where a token exists.
- A component imports a domain module, takes a model type, or reaches a singleton.
- A component was added without a preview, or checks the device or screen size.
