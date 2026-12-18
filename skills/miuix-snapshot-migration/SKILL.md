---
name: miuix-snapshot-migration
description: Upgrade a Gradle Android or Compose Multiplatform project to the latest published compose-miuix-ui MIUIX snapshot. Use for MIUIX or Miuix snapshot updates, commit-range audits, OS4 Glass migrations, and replacing app-side workarounds with verified upstream fixes. Also use to assess new Glass components and upstream examples during a MIUIX upgrade.
---

# MIUIX Snapshot Migration

## Confirm the source and publication

1. Read the project's instructions and find the version source, repository configuration, platforms, modules, and verification workflow. Record the current resolved version. Identify previous migration notes, shared UI wrappers, and temporary patches before editing.
2. Use the upstream [source](https://github.com/compose-miuix-ui/miuix) and [package workflow](https://github.com/compose-miuix-ui/miuix/actions/workflows/publish.yml) to identify the newest published snapshot for the intended branch. Note that since `24d7f2a2`, snapshot publishing is path-filtered to library changes (`miuix-*/src/*Main/**` and `miuix-*/build.gradle.kts`) and uses `kotlin.publicationFormat=KOTLIN_ARCHIVE` (`6880c55f`), so docs/example/CI commits on `main` will not produce a newer snapshot—verify the latest successful `publish_snapshot` job, full SHA, and version naming logic rather than assuming `main` HEAD is published. Maven's `latest` can order hash-bearing versions differently from Git history. Build or inspect the latest sample if available and record its source identity.
3. Update the project's common MIUIX version. Resolve the real compile and runtime configurations for each affected platform. Check direct and transitive MIUIX selection, unresolved modules, and published variant identity. Compile the app to prove binary availability. See [release and dependency checks](references/verification.md#publication-and-dependencies) for examples.

## Apply the upstream changes at their owners

- Read the full commit range, titles, bodies, source diff, component docs, and affected examples at the candidate SHA. Group the changes by app impact: automatic fixes, actionable APIs, default-argument/visual shifts (e.g. `progressiveBlur`, `BandOverhang`, `ProgressiveBlurRadius`, `InsideMargin`), workaround retirement, and changes limited to other platforms, build, or samples.
- Review the upstream Glass showcase against the affected app and shared components. Consult the [version-specific audit](references/version-specific-audit.md) for changed controls, icons, backdrop/shaders, dependency resolution, or baseline profile tooling. Apply only what the selected revision actually supports.
- For each relevant patch, match the old failure to the upstream implementation and the app's actual call path. Remove the app-side workaround when the upstream component owns the same behavior. Preserve app-owned contracts such as user state, localized accessibility, focus, navigation, and saved queries. Record why any remaining shim is still needed.
- Prefer new Glass components when the exact API supports the page's behavior. Reuse shared theme, adaptive chrome, popup/sheet host, insets, and backdrop ownership. Trace material on, blur off, and unsupported shader branches. Avoid sampling a page recording from a child recorded into that same layer. Keep custom layout and accessibility behavior whose upstream equivalent still has gaps.

## Verify and record

- Run the project checks that cover changed call sites. Include compact and expanded layouts when chrome changes, plus representative light/dark, large text, scrolling/drag, keyboard/Back, and blur-off cases as relevant. Inspect motion and settled frames. After bumping a MIUIX snapshot (when device baseline instrumentation is part of the app's toolchain), regenerate `baseline-prof.txt` and `startup-prof.txt` on a `nonMinifiedRelease` build covering the updated Glass overlays, segmented tabs, search overlays, live previews, and hero chrome so ART precompilation matches the new snapshot bytecode. Use the project's authorized deployment workflow when device validation is in scope.
- Record old and new full SHAs, snapshot coordinates, publication and compare links, applied changes, retained patches, and actual checks. Keep dependency resolution, compilation, installation, and runtime results distinct. Follow the user's instructions for commits, pushes, and publication.

Use the [verification reference](references/verification.md) for concrete commands and recurring UI checks. When the upgrade changes Glass chrome, overlays, or adaptive page behavior, pair with `$miuix-os4-adaptation` if available. Give it the selected SHA and the affected app call sites so its integration decisions use the same source baseline. This skill covers publication, dependency selection, and source-range review. Keep project-specific fixes and paths in the project's own notes.

Consult the [Mishka reference skill](../miuix-glass-mishka-reference/SKILL.md) when a real application's Glass migration can clarify a changed call site. Compare its guide revision with the selected MIUIX and Compose versions. Use the published library source and sample at the selected SHA to establish defaults and available APIs.

For selectable navigation chrome, compare every style against the same shared
pager contract. A temporary crossfade can hide an intermediate-page defect while
changing the expected motion. Inspect the transition frames and the settled page
for compact and expanded layouts before choosing a different animation model.
