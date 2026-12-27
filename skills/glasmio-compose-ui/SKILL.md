---
name: glasmio-compose-ui
description: >-
  Build, migrate, and audit iOS 27 Liquid Glass Android Jetpack Compose interfaces
  using Glasmio (`io.github.neoruaa.glasmio`). Covers MeiloX-style source composite
  builds (`glasmio.source=true`, `glasmio.sfcompose.sourceRoots`), `GlasmioAdaptiveNavigationScaffold`,
  `GlasmioNavigationScaffold`, `GlasmioDecoratedNavDisplay`, `GlasmioFloatingSearch`,
  backdrop layer ownership, SFCompose icons, preferences/sheets/menus/swipe actions,
  real-device visual pitfalls, and a MIUIX-to-Glasmio mental-model crosswalk.
---

# Glasmio Compose UI (iOS 27 Liquid Glass)

Use the consuming project's resolved Glasmio revision (source composite checkout or published Maven version) as the baseline. Glasmio brings an iOS 27 Liquid Glass design and interaction system to Android Compose; do **not** treat it as a reskinned Material 3 or MIUIX drop-in.

## Core Principles

1. **Always use the Glasmio scaffold stack, never hand-stacked bars**:
   - Never sandwich `GlasmioTopBar` + `Box(weight(1f))` + `GlasmioNavigationBar` in a `Column` with `safeDrawingPadding()`. Content must scroll underneath both bars so Liquid Glass refraction, 10 dp progressive edge blur, breakpoint Large Title collapse, and scroll-compacting bottom bars actually work.
   - Pull `glasmio-scaffold` and `glasmio-preference` (not just `glasmio-ui`). Wire `GlasmioAdaptiveNavigationScaffold` → `GlasmioFloatingSearch` → `GlasmioNavigationBackMenu` → `GlasmioNavigationScaffold` → `GlasmioDecoratedNavDisplay`, with per-page `GlasmioPageBody` + `GlasmioPageTitle(entryKey)`.
2. **Keep backdrop recording and glass consumers strictly separated**:
   - Never record a glass control into its own backdrop. Use one shared `navigationBackdrop` owned by `GlasmioNavigationScaffold`, derive `bottomBackdrop = rememberSharedGlassBackdrop(navigationBackdrop, navigationBackdrop)` outside `if (!topTabs)` so it exists in both `BottomBar` and wide `TopTabs` layouts, and derive `modalBackdrop = rememberDetachedSharedGlassBackdrop(bottomBackdrop) { true }` off `bottomBackdrop` (`rememberDetachedSharedGlassBackdrop` requires a `SharedGlassBackdrop`—passing raw `navigationBackdrop` silently falls back to non-detached sampling).
   - Hoist `GlasmioBottomSheet` and `GlasmioAlertDialog` outside `GlasmioDecoratedNavDisplay(retainedTabKeys = ...)` wrapped in **`GlasmioBackdropProvider(rememberCanvasBackdrop(LocalGlassColors.current.groupedBackground)) { CompositionLocalProvider(LocalBlurBackdrop provides modalBackdrop) { ... } }`**—do **not** pass `modalBackdrop` directly into `GlasmioBackdropProvider(...)`, because `GlasmioBottomSheet` does not override `LocalGlassBackdrop` for `SheetContent()`, causing Dialog-hosted `GlasmioButton` lenses to sample main-window detached textures in mismatched coordinates (refracting inverted status-bar artifacts onto sheet buttons). Collect `StateFlow` with `collectAsStateWithLifecycle()`.
   - For solid grouped-background pages, prefer `GlasmioBackdropHost(sampledColor = LocalGlassColors.current.groupedBackground)` so scrolling controls can reuse cached glass recordings.
3. **Respect Glasmio's native iOS 27 component contracts**:
   - Follow [Architecture, build sync, and scaffolds](references/architecture-and-scaffolds.md) for Gradle composite setup, SFCompose symbol trimming, edge-to-edge startup bootstrap, adaptive phone/landscape/tablet navigation, and Navigation3 state retention.
   - Follow [Components, pitfalls, and MIUIX crosswalk](references/components-pitfalls-and-miuix-crosswalk.md) for grouped lists, preferences, segmented controls, badges, swipe actions, sheets, liquid menus, and avoiding MIUIX/Material habits that break Glasmio ergonomics.

## Reference & Verification Discipline

- **Inspect upstream Demo first, treat third-party dual-UI projects as secondary references**: When uncertain about a motion, spacing, or overlay contract, verify directly against Glasmio's own `:sample` app source and runtime behavior on a real device/emulator. Dual-UI apps (such as `HyperPods-X` with both MIUIX and Glasmio) are useful for contrasting architecture, never absolute authority to copy verbatim.
- **Verify on real targets in both Light and Dark modes**: Check resting top fold, mid-scroll state (Large Title collapse + progressive top blur + bottom bar compaction), detail push/pop and swipe-back, modal overlays (menus, sheets, alerts, floating search above IME), and wide/landscape adaptive layouts.
- **Check license boundaries**: `NEORUAA/Glasmio` is Apache-2.0. Companion reference apps may carry different licenses (for example GPL-3.0); apply concepts and public Glasmio APIs without copying incompatible source code.
