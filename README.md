# KeiSkills

Shared agent skills maintained as a single source of truth for Android, HyperOS, Xposed (`libxposed`), and MIUIX development. Designed to sync across coding agents (Antigravity, Codex, Claude Code) via [Magpie](https://usemagpie.ai) or to be installed directly into global or project skills directories.

## Included Skills

| Skill | Scope |
| --- | --- |
| [`android-arm64-native-hook`](skills/android-arm64-native-hook/) | ARM64 native hooks in Xposed/LSPosed modules: `native_init`, near-`mmap` detours, stripped C++/Rust `.so` hooks, unified Phone/Pad Flutter/Dart AOT `libapp.so` bridges, and Binder `socketpair` IPC across API 102 reloads. |
| [`android-compose-typography`](skills/android-compose-typography/) | Android Jetpack Compose & MIUIX typography and visual hierarchy: proximity spacing over divider clutter, Pad/foldable reading measure, `LineBreak.Heading`/`Paragraph`, `tnum` tabular numerals, NBSP value-unit pairs, inline monospace optical scaling, and font-scale safety. |
| [`android-file-uri-engineering`](skills/android-file-uri-engineering/) | Android file, URI, `ContentProvider`, `MediaStore`, `FileProvider`, clipboard/share staging, single-FD `ImageDecoder`, cache sweeping, and large-file zero-copy/streaming (`SeekableByteChannel`, `ProxyFileDescriptorCallback`, HTTP Range + strong `ETag`) patterns. |
| [`dexkit-android-xposed`](skills/dexkit-android-xposed/) | LuckyPray DexKit (`org.luckypray:dexkit`) in Android/Xposed modules: `:resolver` isolation, caching, FlatBuffers/hot-reload leak fixes, query optimization, and LGPL 3.0 compliance notes. |
| [`glasmio-compose-ui`](skills/glasmio-compose-ui/) | iOS 27 Liquid Glass Android Jetpack Compose UI with Glasmio: MeiloX-style composite-build & SFCompose symbol trimming, `GlasmioAdaptiveNavigationScaffold` / `GlasmioNavigationScaffold` / `GlasmioDecoratedNavDisplay` / `GlasmioFloatingSearch`, backdrop ownership, real-device pitfalls, and MIUIX crosswalk. |
| [`libxposed-api102-hotreload`](skills/libxposed-api102-hotreload/) | `libxposed` API 102 `autoHotReload`: lifecycle contracts, hook retirement, ClassLoader/DEX leak triage (including `FileObserver` multiplexing), and `RemotePreferences` reload diagnostics. |
| [`miuix-os4-adaptation`](skills/miuix-os4-adaptation/) | HyperOS 4 Glass interface adaptation for Android / Compose Multiplatform using MIUIX: backdrop sampling, chrome/overlays, shared pager transitions across chrome styles, adaptive sheets, and responsive settings/status layouts. |
| [`miuix-snapshot-migration`](skills/miuix-snapshot-migration/) | Upgrading Gradle Android / CMP projects to newer `compose-miuix-ui` MIUIX snapshots: commit-range audits, Glass migration, shared pager transition verification, and workaround retirement. |
| [`xiaomi-super-island-research`](skills/xiaomi-super-island-research/) | HyperOS / Xiaomi Super Island and Focus Notification research: official Web/PDF template cross-references, `miui.focus.*` protocol lookup, and APK-example boundaries. |

## Repository Layout

```text
KeiSkills/
├── LICENSE
├── scripts/
│   └── sync-to-magpie.sh   # Offline / local-preview fallback copy script
└── skills/
    ├── android-arm64-native-hook/
    ├── android-compose-typography/
    ├── android-file-uri-engineering/
    ├── dexkit-android-xposed/
    ├── glasmio-compose-ui/
    ├── libxposed-api102-hotreload/
    ├── miuix-os4-adaptation/
    ├── miuix-snapshot-migration/
    └── xiaomi-super-island-research/
```

## Usage & Sync

### Option 1: Install & Update via Magpie from GitHub (Recommended)

1. Open Magpie's **Library** page and add skills from `hosizoraru/KeiSkills` (select the agents you want to receive them).
2. Whenever this repository is updated, pull only the updated skill(s) from GitHub (avoid running bare `magpie library skill update`, which checks every other GitHub-tracked skill in your library and consumes extra API calls/tokens):

```bash
magpie library skill update <skill-name>
```

To update all skills in this repository (and nothing else):

```bash
for d in skills/*; do
  [ -d "$d" ] && magpie library skill update "$(basename "$d")"
done
```

> **Note:** `magpie library skill update` skips skills whose local library folder was edited by hand (to protect local modifications). If you previously ran the local copy script or edited a skill inside `~/.config/magpie/library/skills/`, pass `--replace-edits` to overwrite it from GitHub, or keep using GitHub-managed updates only.

### Option 2: Direct Copy (No Magpie)

Copy any folder under `skills/` directly into your project's `.agents/skills/` (or your agent's global skills directory). Treat that copy as a **read-only snapshot** and re-copy when pulling updates.

### Option 3: Local Copy Fallback (`scripts/sync-to-magpie.sh`)

Only for **offline environments** or **previewing uncommitted local edits** before pushing to GitHub:

```bash
./scripts/sync-to-magpie.sh
```

Supported environment overrides:

- `MAGPIE_SKILLS_DIR`: target Magpie skills directory (default: `~/.config/magpie/library/skills`)
- `MAGPIE_SKILL_AGENTS`: comma-separated agent targets (default: `agy,antigravity,claude,codex`)

> **Warning:** This script deletes and replaces (`rm -rf` + `cp -R`) each matching folder inside `MAGPIE_SKILLS_DIR` and does not record a GitHub commit hash. For normal updates, use **Option 1** (`git push` → `magpie library skill update <skill-name>`).

## Important Caveats

- **Verify against your target project:** These skills encode battle-tested rules for specific HyperOS, MIUIX, `libxposed` API 102, and DexKit versions. Always double-check against your actually resolved dependencies, upstream source, and device behavior before applying a pattern.
- **Avoid dual-editing:** Never edit synced copies inside `~/.gemini/config/skills/`, `~/.codex/skills/`, or consumer repos' `.agents/skills/` directly—changes will drift or be overwritten on the next sync.
- **License boundaries:** This repository is licensed under Apache-2.0, while some referenced upstream projects use different licenses (for example, DexKit native `Core/` is LGPL-3.0 and `InstallerX-Revived` is GPL-3.0). Check license compatibility before reusing upstream code.

## Maintenance Workflow (Single Source of Truth)

1. Edit and commit skill updates **only** in this repository under `skills/`. Keep files free of local machine paths (e.g. `/Users/...`) and personal emails.
2. Push changes to GitHub (`git push origin main`), then run `magpie library skill update <skill-name>` only for the changed skill(s) so Magpie pulls from `hosizoraru/KeiSkills` without checking unrelated repositories.
3. For consumer repositories (such as `KeiHome`, `KeiMi`, `KeiNet`, `KeiGH`, `KeiOS`), prefer linking contributors to this repository rather than duplicating shared skills into workspace `.agents/skills/` (workspace copies shadow global skills and drift out of date). Keep only repo-exclusive skills in workspace `.agents/skills/`, or treat any deliberate fork/offline copy as a one-way read-only snapshot.

## Scope & Attribution

- Third-party upstream skills (such as `miuix-glass-mishka-reference` from `YuKongA/Mishka`) and agent-specific utilities are intentionally excluded from this repository.
- Referenced upstream projects, specifications, and docs belong to their respective authors and organizations:
  - [`compose-miuix-ui/miuix`](https://github.com/compose-miuix-ui/miuix) (MIUIX)
  - [`NEORUAA/Glasmio`](https://github.com/NEORUAA/Glasmio) (Glasmio, Apache-2.0)
  - [`LuckyPray/DexKit`](https://github.com/LuckyPray/DexKit) (Kotlin/Java wrapper: Apache 2.0; native `Core/`: LGPL 3.0)
  - [`libxposed`](https://github.com/libxposed) API 102 documentation and source
  - [`wxxsfxyzm/InstallerX-Revived`](https://github.com/wxxsfxyzm/InstallerX-Revived) (GPL-3.0; large-file descriptor, block-cache, and HTTP Range streaming design concepts — check license compatibility before reusing upstream code)
  - Xiaomi HyperOS Super Island & Focus Notification official documentation (`dev.mi.com`)
  - [Notes by Cuvii — Typography](https://cuvii.dev/notes/zh/typography/), W3C CLREQ, and Matthew Butterick's *Practical Typography* (adapted for Android Jetpack Compose & MIUIX)
- Some skill notes reference example implementation paths in companion projects (`KeiHome`, `KeiMi`, `KeiOS`) as optional context; verify against your own target repository and resolved dependencies.

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
