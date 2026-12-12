# Liquid Glass

Researched 2026-12-01 against Xcode 27.2 (27B52) and the macOS 27.2 SDK (`MacOSX27.2.sdk`). Every API signature in section 3 was read from the AppKit headers in that SDK. Web claims carry a link. Statements marked **(inference)** are conclusions drawn for this app, not Apple guidance.

How the sources were read: Human Interface Guidelines (HIG) pages and developer documentation were read as text. WWDC session pages were read through a summarising fetcher, so session points below are paraphrases, not transcript quotations.

Short source names used below:

| Name | URL |
| --- | --- |
| HIG Materials | https://developer.apple.com/design/human-interface-guidelines/materials |
| HIG Color | https://developer.apple.com/design/human-interface-guidelines/color |
| HIG Layout | https://developer.apple.com/design/human-interface-guidelines/layout |
| HIG Scroll views | https://developer.apple.com/design/human-interface-guidelines/scroll-views |
| HIG Menus | https://developer.apple.com/design/human-interface-guidelines/menus |
| HIG The menu bar | https://developer.apple.com/design/human-interface-guidelines/the-menu-bar |
| HIG Buttons | https://developer.apple.com/design/human-interface-guidelines/buttons |
| HIG Toolbars | https://developer.apple.com/design/human-interface-guidelines/toolbars |
| HIG Popovers | https://developer.apple.com/design/human-interface-guidelines/popovers |
| HIG Search fields | https://developer.apple.com/design/human-interface-guidelines/search-fields |
| HIG Settings | https://developer.apple.com/design/human-interface-guidelines/settings |
| HIG App icons | https://developer.apple.com/design/human-interface-guidelines/app-icons |
| HIG Motion | https://developer.apple.com/design/human-interface-guidelines/motion |
| HIG Accessibility | https://developer.apple.com/design/human-interface-guidelines/accessibility |
| Adopting Liquid Glass | https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass |
| Liquid Glass overview | https://developer.apple.com/documentation/technologyoverviews/liquid-glass |
| Icon Composer guide | https://developer.apple.com/documentation/Xcode/creating-your-app-icon-using-icon-composer |
| WWDC25 219 | Meet Liquid Glass, https://developer.apple.com/videos/play/wwdc2025/219/ |
| WWDC25 356 | Get to know the new design system, https://developer.apple.com/videos/play/wwdc2025/356/ |
| WWDC25 310 | Build an AppKit app with the new design, https://developer.apple.com/videos/play/wwdc2025/310/ |
| WWDC26 102 | Platforms State of the Union, https://developer.apple.com/videos/play/wwdc2026/102/ |
| WWDC26 289 | Modernize your AppKit app, https://developer.apple.com/videos/play/wwdc2026/289/ |
| WWDC26 292 | Design intuitive search experiences, https://developer.apple.com/videos/play/wwdc2026/292/ |
| macOS 27 notes | https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes |
| Xcode 27 notes | https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes |

## 1. Principles

**Hierarchy, harmony, consistency.** Apple states the goal of the design as interfaces that "establish hierarchy, create harmony, and maintain consistency". Hierarchy means controls and navigation are a separate layer that defers to content; harmony means shapes follow the hardware and window shape; consistency means standard components and placements. Source: Liquid Glass overview.

**Two layers.** Liquid Glass is a functional layer for controls and navigation that floats above the content layer. Content scrolls and shows through beneath it. Source: HIG Materials.

**Glass is not for content.** Do not use Liquid Glass in the content layer; use standard materials (`NSVisualEffectView` materials, vibrancy) there. The one exception is transient interactive parts of controls such as a slider knob while it is dragged, which the system handles. Source: HIG Materials.

**Sparingly.** Standard components get the material automatically. On custom controls, limit glass to the most important functional elements. Source: HIG Materials; Adopting Liquid Glass.

**No glass on glass.** Do not stack glass elements. Elements placed on top of glass use fills, transparency and vibrancy so they read as part of the material. Avoid crowding or layering glass elements. Source: WWDC25 219; Adopting Liquid Glass ("Check for crowding or overlapping of controls").

**Regular and clear variants.** Regular blurs and adjusts the luminosity of what is behind it to keep foreground text legible; it is the default and the variant to use when the background could harm legibility or when the component carries a significant amount of text (alerts, sidebars, popovers). Clear is highly translucent and is only for components over visually rich media such as photos and video. Source: HIG Materials.

**Clear needs a dimming layer over bright content.** For clear glass over bright content the HIG suggests a dark dimming layer of 35% opacity; none is needed when the content is already dark or when AVKit's playback controls supply their own. WWDC25 219 adds three conditions that must all hold before choosing clear: the element is over media-rich content, a dimming layer does not harm that content, and the content on the glass is bold and bright. It also says not to mix regular and clear. Source: HIG Materials; WWDC25 219.

**Adaptivity.** Small glass elements (bar items) flip between a light and dark appearance according to the content beneath; large elements (sidebars, menus) are more opaque and do not flip. Symbols and text on small elements are monochrome by default. Source: HIG Color; WWDC25 219.

**Tint only for meaning.** Glass has no inherent colour. Apply colour sparingly, to status indicators or a primary action; tint the background of the primary action rather than its label; do not tint several controls. Over colourful content prefer monochrome controls. Source: HIG Color ("Liquid Glass color").

**Semantic material choice.** Choose a material or effect for its purpose, not for the apparent colour it gives, because system settings change its appearance. Use system vibrant colours (`labelColor`, `secondaryLabelColor`, ...) on materials. Source: HIG Materials ("Standard materials").

**Concentricity.** Shapes are fixed (constant radius), capsule (radius is half the height) or concentric (parent radius minus the padding). Nested elements near a container's corner should be concentric with it, with a fallback radius for when the element stands alone. Mini, small and medium macOS controls are rounded rectangles; large and extra-large are capsules. Source: WWDC25 356; WWDC25 310.

**Grouping and morphing.** Related bar items share one piece of glass; unrelated groups are separated by space. Do not put a text button and symbol buttons on one shared background. Glass shapes that are close merge, and controls morph into the menus and popovers they open. Custom glass elements that sit together belong in one container so they sample the background once, adapt together, and can merge. Source: WWDC25 356; WWDC25 310; Adopting Liquid Glass.

**Scroll edge effects instead of dividers and backings.** Where content scrolls under floating controls, a scroll edge effect keeps the controls distinct. Do not put a solid or semi-opaque background under controls for this purpose. Prefer the automatic style; use one effect per view; the effect is not decoration and is used only where a scroll view is behind floating elements. Source: HIG Layout ("Differentiate controls from content"); HIG Scroll views.

**Legibility.** Aim for at least 4.5:1 contrast for text up to 17 pt, check both appearances, and prefer system colours, which have increased-contrast variants. Give custom colours light, dark and increased-contrast variants. Source: HIG Accessibility; HIG Color.

**Motion.** Glass materialises rather than fades, flexes and lights on interaction, and morphs between states. For custom motion: purposeful, brief, cancellable, never the only carrier of information, and none on interactions that happen constantly. Source: WWDC25 219; HIG Motion.

**Accessibility and user settings.** Reduce Transparency makes glass frostier, Increase Contrast makes it mostly black or white with a border, Reduce Motion removes elastic behaviour. Standard components adapt automatically; custom elements, colours and animations must be tested under each setting and under the user's preferred glass look. Source: WWDC25 219; Adopting Liquid Glass ("Test your interface with a variety of display and accessibility settings").

## 2. What changed in macOS 27 versus macOS 26

Established from Apple sources:

- **Material tuning, automatic.** Glass diffuses complex content behind it more effectively, with a darkened edge and brighter specular highlights. Apps that already use Liquid Glass get this when run on the 27 releases without rebuilding. Source: WWDC26 102.
- **User-adjustable glass.** A system setting lets the user move glass between a clearer and a more tinted look. The HIG now says the two variants "can differ in response to certain system settings, like if people choose a preferred look for Liquid Glass". Source: WWDC26 102; HIG Materials.
- **Old design opt-out removed.** `UIDesignRequiresCompatibility` is ignored when building for macOS 27 or later. Source: https://developer.apple.com/documentation/BundleResources/Information-Property-List/UIDesignRequiresCompatibility
- **Menu item images hidden by default.** macOS 26 showed symbol images on menu items. In macOS 27, menu bar and context menus show a reduced set. For apps linked on the 27 SDK, symbol and non-symbol images are both hidden unless the item sets `preferredImageVisibility = .visible`. The system still supplies images for common items such as Settings, Share and Print. The HIG Menus page was revised on 2026-06-08: use icons "sparingly and with purpose" for the most common actions and key features, file-system locations, devices, visual concepts and user content, and give all items in a group an icon or none. Source: macOS 27 notes (AppKit, 170477566 and 179374305); HIG Menus.
- **Interactive glass.** New `NSGlassEffectView.effectIsInteractive`: the glass responds visibly when clicked. The session advises using it sparingly, on controls or glass that contains interactive controls. Source: WWDC26 289; SDK header.
- **Concentric corners in AppKit.** New `NSView.cornerConfiguration`, `NSViewCornerConfiguration`, `NSViewCornerRadius`, `NSViewCornerRadii`. A view subclass overrides `cornerConfiguration` and can ask for a radius concentric with its container, with a minimum. Source: WWDC26 289; SDK headers.
- **Scroll edge effect.** The automatic style resolves to the hard style when free text, such as a window title, sits in the bar; a uniform bar backing appears when content scrolls beneath floating bars. Source: WWDC26 289; WWDC26 102; HIG Scroll views (revised 2026-06-08).
- **Sidebars and windows.** Sidebars extend to the window edges; selected sidebar items are semibold; bordered toolbar items over a sidebar use glass; all windows share one, tighter corner radius (in macOS 26 toolbar windows had a larger radius than title-bar-only windows, per WWDC25 310). Source: WWDC26 289; WWDC26 102.
- **Segmented controls and toolbar groups** gain a `role` (`automatic`, `tabs`, `valueSelection`); the tabs role has a distinct appearance and VoiceOver description. Source: macOS 27 notes (162577742); SDK headers.
- **Titlebar accessories** may draw outside their bounds when linked on 27, to allow shadows and interactive glass. Source: macOS 27 notes (180962967).
- **Status items** that show a custom window instead of a menu get a session API (`NSStatusItemExpandedInterfaceDelegate`) so they take part in menu tracking and keyboard navigation. Items with an `NSMenu` need nothing. Source: WWDC26 289; SDK header.
- **Fixes.** `NSScrollView` no longer shows the scroll edge effect when it has no visible scrollers (159019809). SwiftUI `.glass` buttons outside toolbars now show a hover state on macOS. Source: macOS 27 notes.
- **App icons.** Icons render sharper; Icon Composer 2.0 adds a rendering mode with refraction, outside specular highlights and deeper shadows, and can preview the 26 and 27 renderings side by side. Refraction and inside/outside specular settings only take effect on the 27 releases. Source: Xcode 27 notes; Icon Composer guide.

Reported by press only, not confirmed against Apple text here: the setting is a slider under System Settings > Appearance; sidebar icons regain colour; active windows are easier to tell apart. Source: https://www.macrumors.com/2026/06/09/macos-golden-gate-liquid-glass/

Not found for 27: any new `NSWindow` corner or concentricity API; any AppKit scroll edge effect API on `NSScrollView` itself; any "prominent glass" bezel style; any AppKit changes in the 27.1 notes; the 27.2 notes list only one unrelated AppKit deprecation.

## 3. AppKit API reference

Signatures are copied from `MacOSX27.2.sdk/System/Library/Frameworks/AppKit.framework/Headers`. Swift names come from the `NS_SWIFT_NAME` annotations or the module's Swift interface.

### Glass

| API | Since | Purpose | Signature in SDK |
| --- | --- | --- | --- |
| `NSGlassEffectView` | 26.0 | Puts a content view on glass | `@interface NSGlassEffectView: NSView` |
| `contentView` | 26.0 | The view embedded in the glass. Other subviews have no guaranteed z-order | `@property (nullable, strong) __kindof NSView *contentView;` |
| `cornerRadius` | 26.0 | One radius for all corners | `@property CGFloat cornerRadius;` |
| `tintColor` | 26.0 | "The color the glass effect view uses to tint the background and glass effect toward" | `@property (nullable, copy) NSColor *tintColor;` |
| `style` | 26.0 | Regular or clear | `@property NSGlassEffectViewStyle style;` with `NSGlassEffectViewStyleRegular`, `NSGlassEffectViewStyleClear` (Swift `NSGlassEffectView.Style.regular`, `.clear`) |
| `effectIsInteractive` | **27.0** | Visual response to interaction; for glass behind or containing interactive controls. Default `NO` | `@property BOOL effectIsInteractive API_AVAILABLE(macos(27.0));` |
| `NSGlassEffectContainerView` | 26.0 | Merges and batch-renders descendant glass views | `@interface NSGlassEffectContainerView: NSView` |
| container `contentView` | 26.0 | Descendant glass is raised above it and merged when similar and close | `@property (nullable, strong) __kindof NSView *contentView;` |
| container `spacing` | 26.0 | Proximity at which merging starts. Default 0 batches without merging | `@property CGFloat spacing;` |

### Controls

| API | Since | Purpose | Signature in SDK |
| --- | --- | --- | --- |
| `NSButton.BezelStyle.glass` | 26.0 | Glass button bezel for buttons floating over content | `NSBezelStyleGlass API_AVAILABLE(macos(26.0)) = 16,` |
| `NSButton.bezelColor` | 10.12.2 | Tints the glass bezel (per WWDC25 310) | `@property (nullable, copy) NSColor *bezelColor API_AVAILABLE(macos(10.12.2));` |
| `NSButton.tintProminence` | 26.0 | Hierarchy among buttons | `@property NSTintProminence tintProminence API_AVAILABLE(macos(26.0));` |
| `NSTintProminence` | 26.0 | Levels of tint | `NSTintProminenceAutomatic = 0, NSTintProminenceNone, NSTintProminencePrimary, NSTintProminenceSecondary` |
| `NSControl.BorderShape` | 26.0 | Shape override | `NSControlBorderShapeAutomatic, NSControlBorderShapeCapsule, NSControlBorderShapeRoundedRectangle, NSControlBorderShapeCircle` |
| `borderShape` | 26.0 | On `NSButton`, `NSSegmentedControl`, `NSTextField` (and pop-up buttons, per WWDC25 310) | `@property NSControlBorderShape borderShape API_AVAILABLE(macos(26.0));` |
| `NSControl.ControlSize.extraLarge` | 26.0 | New largest size | `NSControlSizeExtraLarge API_AVAILABLE(macos(26.0)) = 4,` |
| `prefersCompactControlSizeMetrics` | 26.0 | macOS 15 control metrics for a view subtree | `@property BOOL prefersCompactControlSizeMetrics API_AVAILABLE(macos(26.0));` |
| `NSSlider.neutralValue` | 26.0 | Point the track fill starts from | `@property double neutralValue API_AVAILABLE(macos(26.0));` |
| `NSSlider.tintProminence` | 26.0 | Whether the track fill is tinted | `@property NSTintProminence tintProminence API_AVAILABLE(macos(26.0));` |
| `NSSegmentedControl.role` | **27.0** | Tabs or value selection | `@property NSSegmentedControlRole role API_AVAILABLE(macos(27.0));` with `NSSegmentedControlRoleAutomatic = 0, NSSegmentedControlRoleTabs = 1, NSSegmentedControlRoleValueSelection = 2` |
| `NSControl.Events` additions | **27.0** | UIControl-style events | `NSControlEventTrackingRepeated`, `NSControlEventValueChanged`, `NSControlEventPrimaryActionTriggered`, `NSControlEventMenuActionTriggered`, `NSControlEventApplicationReserved`, each `API_AVAILABLE(macos(27.0))` |

### Layout, corners, edges

| API | Since | Purpose | Signature in SDK |
| --- | --- | --- | --- |
| `NSView.LayoutRegion` | 26.0 | Safe area or margins, optionally inset to avoid a window corner | `+ (NSViewLayoutRegion *)safeAreaLayoutRegionWithCornerAdaptation:(NSViewLayoutRegionAdaptivityAxis)adaptivityAxis;` and `+ (NSViewLayoutRegion *)marginsLayoutRegionWithCornerAdaptation:(NSViewLayoutRegionAdaptivityAxis)adaptivityAxis;` Swift: `static func safeArea(cornerAdaptation: AdaptivityAxis? = nil) -> NSView.LayoutRegion`, `static func margins(cornerAdaptation:)` |
| layout region accessors | 26.0 | Guide, insets or rect for a region | Swift: `func layoutGuide(for region: NSView.LayoutRegion) -> NSLayoutGuide`, `func edgeInsets(for:) -> NSEdgeInsets`, `func rect(for:) -> NSRect` |
| `NSView.cornerConfiguration` | **27.0** | Override to declare the view's corner style | `@property (readonly, nullable, copy) NSViewCornerConfiguration *cornerConfiguration API_AVAILABLE(macos(27.0));` |
| `effectiveCornerRadii` | **27.0** | Resolved radii | `@property (readonly, nullable, copy) NSViewCornerRadii *effectiveCornerRadii API_AVAILABLE(macos(27.0));` |
| `viewDidChangeEffectiveCornerRadii` | **27.0** | Override to apply the radii | `- (void)viewDidChangeEffectiveCornerRadii API_AVAILABLE(macos(27.0));` |
| `invalidateCornerConfiguration` | **27.0** | Recompute | `- (void)invalidateCornerConfiguration API_AVAILABLE(macos(27.0));` |
| `NSViewCornerRadius` | **27.0** | Fixed or container-concentric radius | `+ (NSViewCornerRadius *)fixedRadius:(CGFloat)radius NS_SWIFT_NAME(fixed(_:));` `+ (NSViewCornerRadius *)containerConcentricRadiusWithMinimum:(CGFloat)minimumRadius NS_SWIFT_NAME(containerConcentric(_:));` `@property (class, copy, readonly) NSViewCornerRadius *containerConcentricRadius NS_SWIFT_NAME(containerConcentric);` |
| `NSViewCornerConfiguration` | **27.0** | Per-corner, uniform or capsule configurations | `+ (NSViewCornerConfiguration *)configurationWithRadius:(NSViewCornerRadius *)radius NS_SWIFT_NAME(corners(radius:));` `+ (NSViewCornerConfiguration *)configurationWithUniformRadius:(NSViewCornerRadius *)radius NS_SWIFT_NAME(uniformCorners(radius:));` `@property (class, copy, readonly) NSViewCornerConfiguration *capsuleCornerConfiguration NS_SWIFT_NAME(capsule);` `+ (NSViewCornerConfiguration *)capsuleCornerConfigurationWithMaximumRadius:(CGFloat)maximumRadius NS_SWIFT_NAME(capsule(maximumRadius:));` plus `uniformEdges(topRadius:bottomRadius:)`, `uniformEdges(leftRadius:rightRadius:)` and per-corner variants |
| `NSViewCornerRadii` | **27.0** | Resolved values | `@property (readonly) CGFloat topLeft;` `topRight`, `bottomLeft`, `bottomRight` |
| `NSScrollEdgeEffectStyle` | 26.1 | Automatic, soft or hard edge effect | `@property (class, strong, readonly) NSScrollEdgeEffectStyle *automaticStyle;` `softStyle`, `hardStyle` |
| `preferredScrollEdgeEffectStyle` | 26.1 | On `NSSplitViewItemAccessoryViewController` and `NSTitlebarAccessoryViewController` only | `@property (strong) NSScrollEdgeEffectStyle *preferredScrollEdgeEffectStyle API_AVAILABLE(macos(26.1));` |
| `NSBackgroundExtensionView` | 26.0 | Mirrors and blurs content under sidebars and inspectors | `@property (nullable, strong) NSView *contentView;` `@property (nonatomic, assign) BOOL automaticallyPlacesContentView;` |
| `NSSplitViewItem` accessories | 26.0 | Bars at the top or bottom of one split, with edge effect | `- (void)addTopAlignedAccessoryViewController:(NSSplitViewItemAccessoryViewController *)childViewController API_AVAILABLE(macos(26.0));` `- (void)addBottomAlignedAccessoryViewController:...` `@property BOOL automaticallyAdjustsSafeAreaInsets API_AVAILABLE(macos(26.0));` |

### Toolbars, menus, status items

| API | Since | Purpose | Signature in SDK |
| --- | --- | --- | --- |
| `NSToolbarItem.style` | 26.0 | `plain` or `prominent` (tinted, separated) | `@property NSToolbarItemStyle style API_AVAILABLE(macos(26.0), ios(26.0));` |
| `NSToolbarItem.backgroundTintColor` | 26.0 | Tint for a prominent item | `@property (nullable, copy) NSColor* backgroundTintColor API_AVAILABLE(macos(26.0));` |
| `NSToolbarItem.badge` | 26.0 | Count, text or indicator badge | `@property (nullable, copy) NSItemBadge* badge API_AVAILABLE(macos(26.0)) NS_REFINED_FOR_SWIFT;` Swift: `NSItemBadge.count(_:)`, `.text(_:)`, `.indicator` |
| `NSToolbarItemGroup.role` | **27.0** | Semantic role of a group | `@property NSToolbarItemGroupRole role API_AVAILABLE(macos(27.0));` with `NSToolbarItemGroupRoleAutomatic = 0, NSToolbarItemGroupRoleTabs = 1, NSToolbarItemGroupRoleValueSelection = 2` |
| `NSMenuItem.preferredImageVisibility` | **27.0** | Keep an item's image visible, or hide it | `@property NSMenuItemImageVisibility preferredImageVisibility API_AVAILABLE(macos(27.0));` with `NSMenuItemImageVisibilityVisible = 1`, `NSMenuItemImageVisibilityHidden = 2` and an automatic default (Swift `NSMenuItem.ImageVisibility`) |
| `NSStatusItem.expandedInterfaceDelegate` | **27.0** | For status items that show a window, not a menu | `@property (nullable, weak) id<NSStatusItemExpandedInterfaceDelegate> expandedInterfaceDelegate API_AVAILABLE(macos(27.0));` `- (void)statusItem:(NSStatusItem *)statusItem didBeginExpandedInterfaceSession:(NSStatusItemExpandedInterfaceSession *)expandedInterfaceSession;` `- (void)statusItemDidEndExpandedInterfaceSession:(NSStatusItem *)statusItem animated:(BOOL)animated;` |
| `NSStatusItemExpandedInterfaceSession` | **27.0** | Cancels the session | `- (void)cancel;` |

### Accessibility state (not new)

`NSWorkspace` properties `accessibilityDisplayShouldReduceTransparency`, `accessibilityDisplayShouldIncreaseContrast` (both 10.10), `accessibilityDisplayShouldReduceMotion` (10.12), and `NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification`, declared in `NSAccessibility.h`.

### Other 27.0 additions in AppKit, not design-specific

`NSRefreshController` and `NSScrollView.refreshController`; `NSScrollView` touch scrolling properties (`touchScrollingEnabled`, `minimumNumberOfTouchesForScrolling`, `maximumNumberOfTouchesForScrolling`, `scrollGestureForRelationships`); `NSScreen.touchCapabilities`; `NSView.exclusiveGestureBehavior`; `NSView.beginDraggingSession(items:gesture:source:)`; `NSTextSelectionManager`; `NSApplication.PresentationOptions.disableScreenCornerInteractions`.

## 4. Checklist

Do:

- Use standard controls and let them size themselves. Controls are taller than in macOS 15; do not fix their heights (WWDC25 310).
- Use `NSButton` with `.glass` for a button that floats over content, rather than a custom view wrapped in `NSGlassEffectView` (Adopting Liquid Glass, "Leverage new button styles").
- Put content into `NSGlassEffectView.contentView`. Do not place the glass behind content as a sibling (WWDC25 310).
- Put glass elements that sit near each other in one `NSGlassEffectContainerView` (WWDC25 310).
- Use regular glass unless all three conditions for clear hold (WWDC25 219).
- Keep one variant throughout a surface (WWDC25 219).
- Tint at most one control per surface, the primary action, by its background (HIG Color).
- Make nested corners concentric: inner radius = outer radius - padding, with a minimum (WWDC25 356; WWDC26 289).
- Give every symbol-only control an accessibility label (Adopting Liquid Glass).
- Use system colours and vibrant label colours on glass and materials (HIG Materials).
- Test with Reduce Transparency, Increase Contrast, Reduce Motion, light and dark, and the user glass setting at both ends (Adopting Liquid Glass).
- Decide per menu item whether its image carries meaning; set `preferredImageVisibility = .visible` only for those (macOS 27 notes).
- Supply the app icon as an Icon Composer file (HIG App icons, "Icon formats").

Do not:

- Use glass for content, or as a backdrop for content lists that is not a control or navigation surface (HIG Materials).
- Stack glass on glass (WWDC25 219).
- Mix regular and clear glass (WWDC25 219).
- Draw custom backgrounds, gradients or dividers behind bars and controls in place of the system's edge treatment (HIG Layout; Adopting Liquid Glass, "Reduce your use of custom backgrounds").
- Add an `NSVisualEffectView` or custom background to a popover's content (Adopting Liquid Glass, "Audit the backgrounds of sheets and popovers").
- Choose a material or tint for the colour it happens to produce (HIG Materials).
- Use colour as the only signal, or give labels a colour close to the content beneath (HIG Color).
- Turn on `effectIsInteractive` for every glass view (WWDC26 289).
- Show one popover from another, or anything but an alert above a popover (HIG Popovers).
- Bake highlights, shadows, blurs or a mask into icon artwork (HIG App icons).

## 5. How this app applies it

The app as it is built now. Where it departs from the guidance above, the departure is named.

**Layers.** In the overlay the recorded frame (or the live desktop at "Now") is the content layer. Everything else floats above it: the buttons, the time, the zoom control, the search panel and the timeline.

**Controls.** The floating controls are `NSButton` `.glass` bezels at the large control size, regular glass, in one `NSGlassEffectContainerView`. Sizes and symbol scales are the system's. Only "Return to Now" is tinted, as the one primary action; the Highlight Text toggle is filled with the accent only while it is on (`ProgressButton`; "A glass toggle that is on" in `Lessons.md`). Symbol-only buttons carry accessibility labels.

**Light and dark.** Section 1 says small glass elements flip with the content beneath them. In this overlay, a borderless transparent panel, they did not, so the app measures what is drawn behind each control, the frame or the black around a frame smaller than the screen, and sets its appearance (`BackdropTone`). Each control flips by itself, as bar items do. This answers open question 6 below.

**Timeline.** Two departures:

- The timeline is not on glass. It runs along the bottom edge of the screen on a soft edge, a progressive blur with a veil (`TimelineEdgeEffectView`), built from the private parts of the system's own scroll edge effect because AppKit offers that effect only for accessories over a scroll view (open question 10).
- The bars of app sessions are tinted clear glass. Bars are content rather than controls, and each is tinted, where the guidance keeps glass for controls and tint for one primary action. The tint does carry meaning: it is the app's color.

**Search panel.** One untinted regular `NSGlassEffectView` with a 22-point radius; the field and filter buttons sit on it as ordinary controls, and results scroll to the panel's edges, under a hairline wherever a row of the panel stands between them and an edge (the system's scroll edge effect is not offered for a scroll view inside a custom view). The panel and the Search button are one object in two states and morph into each other; with Reduce Motion the swap is immediate.

**Popovers and menus.** Popovers are standard `NSPopover`s with no backgrounds of their own. Menus are plain `NSMenu`s; the menu bar item uses a template symbol (`StatusIcon`). The menu bar menu's header is a view of the app's own with a regular `NSSwitch` (`StatusMenuHeaderView`), whose window is given the key appearance so that the switch is drawn in the accent colour ("A control in a menu draws as inactive" in `Lessons.md`).

**Settings.** An `NSSplitViewController` with a sidebar item (full-height glass sidebar, a search field as its top accessory with the soft scroll edge effect, a source list) and a toolbar with a navigational Back and Forward control, under which the pane shows the system's line only while rows are scrolled under it (`Lessons.md`); the pane is grouped rows on plates of `quaternarySystemFill` with a continuous 12-point corner, mini switches and standard controls; the window cannot be minimized.

**Accessibility settings.** Reduce Motion turns off the search morph and the tick trail. Reduce Transparency turns the soft edge into a nearly solid veil. Increase Contrast has not been checked.

**App icon.** An Icon Composer file, `Resources/AppIcon.icon`.

**Not done.** Concentric corners, and checks of the overlay over light, dark and photographic frames in each appearance and accessibility setting.

## 6. Open questions and unverified points

1. **Session text.** WWDC pages were read through a summariser. The 27 points attributed to sessions 102 and 289 should be checked against the transcripts before being quoted elsewhere.
2. **Release notes version.** The macOS 27 notes page did not state which build it describes. A search result described the page as a beta 7 revision; the fetched copy was not labelled.
3. **System glass setting.** Its location, name and range come from press coverage. Apple's HIG only says people can "choose a preferred look for Liquid Glass". How `NSGlassEffectView.tintColor` and `.clear` interact with that setting was not found.
4. **Window corner radius.** That all windows share one tighter radius in 27 comes from the State of the Union summary and press. No value was found, and no `NSWindow` corner API exists in the SDK.
5. **Glass buttons in a container.** The header describes `NSGlassEffectContainerView` merging "descendant glass effect views". Whether `NSButton` `.glass` bezels merge and share adaptivity inside it was not found. Found since: see "Overlapping glass does not fuse" in `Lessons.md`.
6. **Glass in a transparent, borderless panel.** Whether glass in the overlay samples other apps' windows behind the panel when the overlay is transparent, and how it adapts there, was not found in documentation. Answered in section 5, "Light and dark".
7. **Concentric radii inside glass.** Whether `NSGlassEffectView.cornerRadius` establishes the container shape that `NSViewCornerRadius.containerConcentric` resolves against is not documented. `NSGlassEffectView` itself still takes a plain `CGFloat` radius.
8. **`tintProminence` and `bezelColor` on `.glass` buttons.** WWDC25 310 says `bezelColor` tints the glass bezel. The effect of `tintProminence` on that bezel was not confirmed. Found since: see "A glass toggle that is on" in `Lessons.md`.
9. **Control metrics.** No source gave point values for the 26/27 control heights.
10. **Scroll edge effect in custom views.** AppKit exposes `NSScrollEdgeEffectStyle` only through titlebar and split-item accessory controllers. No AppKit equivalent of UIKit's `UIScrollEdgeElementContainerInteraction` was found in the SDK. Found since: its private parts work in any view; see the scroll edge entry in `Lessons.md`.
11. **"Show borders".** The State of the Union summary mentions a "show borders" environment value supported on macOS 27 for custom controls. No AppKit property with that name was found in `NSWorkspace.h` or `NSAccessibility.h`.
12. **Grouped rows in AppKit.** AppKit has no public view for the grouped form that System Settings shows; the app draws the plates itself (measures in `SettingsGroupView` and `SettingsRowView`).
13. **Popover morphing.** The design describes buttons morphing into popovers. Whether `NSPopover` shown from a `.glass` button in a borderless panel gets that transition was not verified.
14. **A dedicated WWDC26 design session on the Liquid Glass refinements** was not found; the refinements were described in sessions 102 and 289 only. Session 250, "Principles of great design", was listed but not read.
