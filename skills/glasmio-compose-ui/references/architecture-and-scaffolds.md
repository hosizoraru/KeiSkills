# Glasmio Architecture, Build Sync, and Scaffolds

Verify APIs against the consuming project's resolved Glasmio revision (`0.1.7` / `main` `fc3357b` baseline).

## 1. Module Graph & MeiloX-Style Dependency Sync

Glasmio ships six one-way Android Compose modules under `io.github.neoruaa.glasmio`:

| Module | Responsibility |
| --- | --- |
| `glasmio-core` | `GlasmioTheme`, `GlassColors`, `GlassAppearance`, `IosTypography`, `GlasmioShapes` (`ContinuousRoundedRectangle`), `IosPageHorizontalPadding` (`16.dp`), `IosCardGroupSpacing` (`20.dp`) |
| `glasmio-glass` | Backdrop hosting/recording (`GlasmioBackdropHost`, `rememberSharedGlassBackdrop`, `rememberDetachedSharedGlassBackdrop`), AGSL refraction shaders, mip pyramid, HDR, liquid menu morphs |
| `glasmio-ui` | Buttons, switches, sliders, segmented controls, text/search fields, grouped lists, swipe actions, reorderable groups, pop-ups, cascading menus, alerts, bottom sheets, toolbars, navigation bars, sidebars, badges |
| `glasmio-scaffold` | `GlasmioAdaptiveNavigationScaffold`, `GlasmioNavigationScaffold`, `GlasmioDecoratedNavDisplay` (Navigation3 + iOS swipe-back), `GlasmioNavigationBackMenu`, `GlasmioFloatingSearch`, `GlasmioPageBody`, `GlasmioPageTitle`, `GlasmioPullToRefreshBox`, `GlasmioContentUnavailableView`, `GlasmioVerticalScrollBar` |
| `glasmio-preference` | State-hoisted `GlasmioSwitchPreference`, `GlasmioListPreference`, `GlasmioEnumListPreference`, `GlasmioEditTextPreference`, `GlasmioPreferenceEntry` |
| `glasmio-icons` | `SfIcon`, `SfSymbol`, `SfSymbolCatalog` (SFCompose vector glyphs), `GlasmioIconProvider`, optional SF Pro `Typeface` override |

### Recommended Gradle Integration (Mirroring MeiloX)

1. **Depend on top-level modules**: Declare `glasmio-scaffold` and `glasmio-preference` (they expose `glasmio-ui`, `glasmio-glass`, `glasmio-core`, `glasmio-icons` transitively). Keep `androidx.navigation3:navigation3-runtime` aligned.
2. **Pin AGP to match Glasmio in composite builds**: Gradle composite builds (`includeBuild("../Glasmio")`) require the host and included Glasmio build to use the **same AGP version** (for example `9.4.1`). Do not bump the host's AGP ahead of Glasmio while using source substitution.
3. **Default to sibling source + SFCompose symbol trimming** in `gradle.properties`:
   ```properties
   org.gradle.jvmargs=-Xmx4096m -Dfile.encoding=UTF-8
   # Default to the maintained sibling source checkout; pass -Pglasmio.source=false for Maven.
   glasmio.source=true
   glasmio.sfcompose.sourceRoots=app/src/main
   # Maven fallback version; override with -Pglasmio.version=<version> when needed.
   glasmio.version=0.1.7
   ```
   - **Why `glasmio.sfcompose.sourceRoots` matters**: The published `glasmio-icons` AAR embeds the entire public SFCompose symbol catalog (~75 MB). In source builds, `glasmio-icons` scans the listed host roots (`**/*.kt`, `**/*.java`, `**/*.xml`) with Python 3 and packs only referenced symbols (~0.8 MB).
   - **Symbol discovery caveat**: Write SF Symbol names as string literals in host source files so the packager finds them; if a symbol name is assembled dynamically at runtime, list it explicitly in `glasmio.sfcompose.keep`.
4. **Support `-Pglasmio.sourceDir` and `-Pglasmio.version`** in `settings.gradle.kts` and `app/build.gradle.kts`:
   ```kotlin
   // settings.gradle.kts
   if (providers.gradleProperty("glasmio.source").orNull == "true") {
       val glasmioDirectory = file(providers.gradleProperty("glasmio.sourceDir").getOrElse("../Glasmio"))
       require(glasmioDirectory.resolve("settings.gradle.kts").isFile) {
           "-Pglasmio.source=true requires Glasmio source at $glasmioDirectory."
       }
       includeBuild(glasmioDirectory)
   }
   ```
   ```kotlin
   // app/build.gradle.kts
   val glasmioVersion = providers.gradleProperty("glasmio.version").orElse(libs.versions.glasmio)
   implementation("io.github.neoruaa.glasmio:glasmio-scaffold:${glasmioVersion.get()}")
   implementation("io.github.neoruaa.glasmio:glasmio-preference:${glasmioVersion.get()}")
   ```
5. **Version-compatibility boundary**: If the project must compile cleanly under both `-Pglasmio.source=true` (tracking `main`) and `-Pglasmio.source=false` (latest published Maven tag), check `git diff <latest-tag>..HEAD` in Glasmio before calling newly added symbols (for example `GlasmioActivityIndicator` or `GlasmioButton(loading = ...)` added after `0.1.7`; use `GlasmioProgressIndicator` when dual-mode compatibility is required).

## 2. Activity Startup & Edge-to-Edge Bootstrap

Follow Glasmio Sample's startup sequence to avoid launch flash and frame-1 top-inset jumps:

- Set `android:windowBackground` and `android:windowSplashScreenBackground` in `values/themes.xml` to `#F2F2F6` (light) and in `values-night/themes.xml` to `#000000` (dark), matching `GlasmioTheme.colors.groupedBackground`.
- Call `enableEdgeToEdge(statusBarStyle = SystemBarStyle.auto(TRANSPARENT, TRANSPARENT), navigationBarStyle = SystemBarStyle.auto(TRANSPARENT, TRANSPARENT))`.
- Wait for the first `WindowInsets` dispatch on `android.R.id.content` (`setOnApplyWindowInsetsListener` → `host.post { insetsDispatched = true }`) before mounting the navigation scaffold, painting only the matching grouped background color while waiting.
- Sync `WindowCompat.getInsetsController(window, window.decorView)` (`isAppearanceLightStatusBars = !dark`, `isAppearanceLightNavigationBars = !dark`) inside a `SideEffect` so live dark-mode changes update system icons immediately.

## 3. Canonical Multi-Tab Adaptive Navigation Shell

Compose the navigation shell in this exact outer-to-inner layering (verified against Glasmio `:sample`):

1. **`GlasmioTextSelectionHost(backdrop = navigationBackdrop, labels = ...)`**
   - Provides iOS 27 compact/expanded Edit Menu and Clear caret magnifier to all `GlasmioTextField` / `GlasmioSearchBar` / `GlasmioEditableText` descendants. Always pass localized `GlasmioTextSelectionLabels`.
2. **`GlasmioAdaptiveNavigationScaffold(state, contentBackdrop = navigationBackdrop, layout = glasmioNavigationLayout(), extendContentUnderSidebar = topTabs, sidebar = ...)`**
   - Automatically uses `BottomBar` on portrait phones and short landscape windows (`< 600.dp` tall), switching to `TopTabs` + collapsible Liquid Glass Sidebar with UIKit's TabMorph animation on wider tablet/foldable windows.
3. **`GlasmioFloatingSearch(active, query, ..., backdrop = navigationBackdrop, transition = searchTransition, sourceBoundsInWindow = searchSourceBounds, results = { padding -> ... })`**
   - Coordinates the detached Search tab / orb morphing smoothly into a bottom glass search toolbar above the IME.
4. **`GlasmioNavigationBackMenu(backStack = activeStack, pageTitle = ..., onBackStackChange = ..., backdrop = navigationBackdrop)`**
   - Supplies the leading `backAction(entryKey)` for pushed routes, including tap-to-pop and long-press ancestor jump menu.
5. **`GlasmioNavigationScaffold(contentBackdrop = navigationBackdrop, motion = headerMotion, header = ..., topBar = if (topTabs) { GlasmioTabBar(...) } else null)`**
   - Owns only shared floating glass toolbar buttons and the adaptive `GlasmioTabBar` slot. It intentionally does **not** draw page titles or shared blur across pages.
6. **`GlasmioDecoratedNavDisplay(motion, entries, retainedTabKeys, transitionEffects, onBack, transitionSpec, popTransitionSpec, predictivePopTransitionSpec)`**
   - Maintain one `SnapshotStateList<String>` per top-level tab and decorate each stack independently with `rememberDecoratedNavEntries(..., listOf(rememberSaveableStateHolderNavEntryDecorator()), entryProvider)` so parked tabs keep scroll position and local state.
   - Drive tab-vs-push `transitionEffects` from Glasmio's authoritative `headerMotion.frame` (`frame.phase != GlasmioNavigationPhase.Idle && frame.operation == GlasmioNavigationOperation.Tab` → `NavDisplayTransitionEffects(enableCornerClip = false, dimAmount = 0f, blockInputDuringTransition = false)`; `Idle` and `Push`/`Pop` → `IosNavigationTransitionEffects`) so tab switches avoid 10% black dimming & input lock without breaking predictive-back corners/dimming on detail pages.
   - Root tab switches use coordinated crossfade (`fadeIn` / `fadeOut` + optional `headerMotion.frame`-driven subtle directional glide on primary root bodies); push/pop transitions use `iosTransitionSpec`, `iosPopTransitionSpec`, and `iosPredictivePopTransitionSpec` with interactive swipe-back. **Never read `headerMotion.frame` or any nested `derivedStateOf` inside a retained tab's `Modifier.graphicsLayer {}`**: read `derivedStateOf.value` once in Composition and pass only the plain immutable value into `graphicsLayer {}` (see [Components & pitfalls](components-pitfalls-and-miuix-crosswalk.md#retained-navigation3-stack--reactive-state)).
   - Never mix `GlasmioFloatingSearch`'s `searchMorph` with an outer `AnimatedVisibility` on the bottom bar (`activeRoute != SEARCH || searchMorph < 1f` belongs inside, while any selection-mode toolbar swap stays in its own outer `AnimatedVisibility`, and `onItemBoundsChanged` only writes `searchSourceBounds` when settled at `searchMorph == 0f`).
7. **Per-entry backdrop + body + title**:
   - Wrap each `NavEntry` in `GlasmioBackdropHost(sampledColor = LocalGlassColors.current.groupedBackground)` (or `sampledContent` for wallpaper/hero pages), provide `LocalBlurBackdrop provides modalBackdrop`, attach `Modifier.nestedScroll(navigationScrollState.nestedScrollConnection)` on the active entry only, render `GlasmioPageBody(contentPadding, scrollBarState, topBarBlurProgress = { scrollEdge.value })`, and place **`GlasmioPageTitle(entryKey)` as the last sibling inside the entry's root `Box`** (outside the body's blur/mask layer).
8. **Floating Bottom Bar (when `!topTabs`)**:
   - Place `GlasmioNavigationBarWithTrailingItem` inside `GlasmioBackdropProvider(bottomBackdrop)` aligned `Alignment.BottomCenter`.
   - Use `style = glasmioNavigationBarStyle()` (`Portrait` vs `Horizontal`), `bottomBarMargin = glasmioNavigationBarBottomMargin(bottomBarInsets)`, `compactProgress = navigationScrollState.compactProgress`, `.glasmioNavigationScrollHint(navigationScrollState.scrollHintProgress)`, and fade/scale out with `searchTransition.progressState` while search is active.
   - Pass `bottomPadding = bottomBarInsets + bottomBarStyle.surfaceHeight + bottomBarMargin` into pages' `LazyColumn` `contentPadding` (never outer `Modifier.padding`) so rows glide under the floating glass bar and clear it at scroll end.

## 4. Backdrop Layer Ownership Rules

```text
navigationBackdrop  <-- recorded by GlasmioNavigationScaffold (page content + opaque base)
  └── bottomBackdrop = rememberSharedGlassBackdrop(navigationBackdrop, navigationBackdrop)
        ├── used by GlasmioNavigationBarWithTrailingItem (outside navigationBackdrop, !topTabs only)
        └── modalBackdrop = rememberDetachedSharedGlassBackdrop(bottomBackdrop) { true }
              └── provided via LocalBlurBackdrop for GlasmioAlertDialog, GlasmioBottomSheet, GlasmioMenu
```

- Always create `bottomBackdrop = rememberSharedGlassBackdrop(navigationBackdrop, navigationBackdrop)` unconditionally (even on wide/tablet `TopTabs` layouts) and pass **that `SharedGlassBackdrop`** to `rememberDetachedSharedGlassBackdrop(bottomBackdrop) { true }`. Passing raw `LayerBackdrop` (`navigationBackdrop`) silently returns the input unchanged because `GlassBackdrop.kt` casts `backdrop as? SharedGlassBackdrop ?: return backdrop`, disabling API 34+ `DeferredDetachedCapture`.
- Never double-record `navigationBackdrop` inside `GlasmioAdaptiveNavigationScaffold`'s content.
- Hoist `GlasmioAlertDialog` and `GlasmioBottomSheet` outside `GlasmioDecoratedNavDisplay(retainedTabKeys = ...)` wrapped in **`GlasmioBackdropProvider(rememberCanvasBackdrop(LocalGlassColors.current.groupedBackground)) { CompositionLocalProvider(LocalBlurBackdrop provides modalBackdrop) { ... } }`** (seeding `LocalGlassBackdrop` + `LocalControlLensHostBackdrop` with a uniform canvas backdrop so Dialog-hosted `GlasmioButton` lenses do not sample main-window detached textures in mismatched coordinates, while keeping `LocalBlurBackdrop` on `modalBackdrop`). Keep alerts/sheets composed and toggle their `visible` boolean so cross-window backdrops survive dismissal animations cleanly.
- Inside retained tabs, always use `collectAsStateWithLifecycle()` rather than `collectAsState()` so parked tabs (`Lifecycle.State.CREATED`) stop collecting hot flows when off-screen.
- Inside a `LazyColumn` inside `GlasmioPageBody`, always pair `flingBehavior = rememberGlasmioFlingBehavior()`, `Modifier.glasmioHorizontalEdgeToEdge()`, and `contentPadding = glasmioHorizontalContentPadding(padding)` so horizontal hardware-safe margins and adaptive sidebar avoidance work seamlessly.
