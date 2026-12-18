# KeiSkills

Shared agent skills maintained as a single source of truth for Android, HyperOS, Xposed (`libxposed`), and MIUIX development. Designed to sync across coding agents (Antigravity, Codex, Claude Code) via [Magpie](https://usemagpie.ai) or to be copied as a one-way snapshot into consumer repositories' `.agents/skills/`.

## Included Skills

| Skill | Scope |
| --- | --- |
| [`android-arm64-native-hook`](skills/android-arm64-native-hook/) | ARM64 native hooks in Xposed/LSPosed modules: `native_init`, near-`mmap` detours, stripped C++/Rust `.so` hooks, Flutter/Dart AOT `libapp.so` bridges, and Binder `socketpair` IPC across API 102 reloads. |
| [`android-file-uri-engineering`](skills/android-file-uri-engineering/) | Android file, URI, `ContentProvider`, `MediaStore`, `FileProvider`, clipboard/share staging, single-FD `ImageDecoder`, cache sweeping, and large-file zero-copy/streaming (`SeekableByteChannel`, `ProxyFileDescriptorCallback`, HTTP Range + strong `ETag`) patterns. |
| [`dexkit-android-xposed`](skills/dexkit-android-xposed/) | LuckyPray DexKit (`org.luckypray:dexkit`) in Android/Xposed modules: `:resolver` isolation, caching, FlatBuffers/hot-reload leak fixes, query optimization, and LGPL 3.0 compliance notes. |
| [`libxposed-api102-hotreload`](skills/libxposed-api102-hotreload/) | `libxposed` API 102 `autoHotReload`: lifecycle contracts, hook retirement, ClassLoader/DEX leak triage, and `RemotePreferences` reload diagnostics. |
| [`miuix-os4-adaptation`](skills/miuix-os4-adaptation/) | HyperOS 4 Glass interface adaptation for Android / Compose Multiplatform using MIUIX: backdrop sampling, chrome/overlays, and responsive settings/status layouts. |
| [`miuix-snapshot-migration`](skills/miuix-snapshot-migration/) | Upgrading Gradle Android / CMP projects to newer `compose-miuix-ui` MIUIX snapshots: commit-range audits, Glass migration, and workaround retirement. |
| [`xiaomi-super-island-research`](skills/xiaomi-super-island-research/) | HyperOS / Xiaomi Super Island and Focus Notification research: official Web/PDF template cross-references, `miui.focus.*` protocol lookup, and APK-example boundaries. |

## Repository Layout

```text
KeiSkills/
├── scripts/
│   └── sync-to-magpie.sh   # Copy skills/* to Magpie library and run `magpie library sync`
└── skills/
    ├── android-arm64-native-hook/
    ├── android-file-uri-engineering/
    ├── dexkit-android-xposed/
    ├── libxposed-api102-hotreload/
    ├── miuix-os4-adaptation/
    ├── miuix-snapshot-migration/
    └── xiaomi-super-island-research/
```

## Usage & Sync

### Option 1: Update via Magpie from GitHub (Recommended)

Once skills from `hosizoraru/KeiSkills` are tracked in Magpie, pull the latest published changes directly from GitHub:

```bash
magpie library skill update
```

### Option 2: Local Copy Fallback (`scripts/sync-to-magpie.sh`)

For offline environments or previewing uncommitted local edits before pushing to GitHub, copy all skills into your local Magpie skills library and distribute them to configured agents:

```bash
./scripts/sync-to-magpie.sh
```

> **Note:** Copying locally overwrites the Magpie library folders directly and does not record a GitHub commit hash. Prefer **Option 1** (`git push` + `magpie library skill update`) for normal updates.

Supported environment overrides:

- `MAGPIE_SKILLS_DIR`: target Magpie skills directory (default: `~/.config/magpie/library/skills`)
- `MAGPIE_SKILL_AGENTS`: comma-separated agent targets (default: `agy,antigravity,claude,codex`)

### Option 3: Direct Copy

Copy any folder under `skills/` directly into your project's `.agents/skills/` (or your agent's global skills directory).

## Workflow (Single Source of Truth)

1. Edit and commit skill updates **only** in this repository under `skills/`.
2. Push changes to GitHub (`git push`), then run `magpie library skill update` so Magpie pulls from `hosizoraru/KeiSkills` and updates your local agents cleanly.
3. For consumer repositories that bundle skills for Fork/PR contributors (such as `KeiHome`), copy updated folders from `skills/` into the target repo's `.agents/skills/` as a one-way snapshot rather than editing both places.

## Scope & Attribution

- Third-party upstream skills (such as `miuix-glass-mishka-reference` from `YuKongA/Mishka`) and agent-specific utilities are intentionally excluded from this repository.
- Referenced upstream projects, specifications, and docs belong to their respective authors and organizations:
  - [`compose-miuix-ui/miuix`](https://github.com/compose-miuix-ui/miuix) (MIUIX)
  - [`LuckyPray/DexKit`](https://github.com/LuckyPray/DexKit) (Kotlin/Java wrapper: Apache 2.0; native `Core/`: LGPL 3.0)
  - [`libxposed`](https://github.com/libxposed) API 102 documentation and source
  - [`wxxsfxyzm/InstallerX-Revived`](https://github.com/wxxsfxyzm/InstallerX-Revived) (GPL-3.0; large-file descriptor, block-cache, and HTTP Range streaming design concepts — check license compatibility before reusing upstream code)
  - Xiaomi HyperOS Super Island & Focus Notification official documentation (`dev.mi.com`)
- Some skill notes reference example implementation paths in companion projects (`KeiHome`, `KeiMi`, `KeiOS`) as optional context; verify against your own target repository and resolved dependencies.

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
