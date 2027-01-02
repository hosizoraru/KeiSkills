---
name: android-compose-typography
description: Design, implement, and audit typography, reading measure, visual hierarchy, line breaking, tabular numerals, and CJK/Latin/code mixing in Android Jetpack Compose and MIUIX interfaces across phones, tablets, and foldables. Use when building or polishing settings, status cards, sheets, dialogs, release notes, metrics, or responsive layouts, or when eliminating divider clutter, jittery numbers, awkward line wraps, or font-scale clipping.
---

# Android Compose & MIUIX Typography

Apply typographic structure, optical alignment, and scale-safe text layout to Android Jetpack Compose and MIUIX OS4 apps without fighting platform fonts or design-system tokens.

## Non-Goals & Platform Boundaries

- **Preserve system and OEM fonts**: Never bundle heavy third-party CJK or Latin webfonts (e.g., Inter/Geist/Noto CJK) to mimic web aesthetics. Respect HyperOS MiSans, system Roboto/Noto, and user-selected theme fonts.
- **Anchor on design-system type scales**: Prefer `MiuixTheme.textStyles` (`title*`, `headline*`, `body*`, `footnote*`, `button`) or the project's Material 3 typography tokens and semantic colors (`onSurface`, `onSurfaceSecondary`). Avoid scattered magic `sp` sizes.
- **No justified prose or manual line breaks**: Keep prose `TextAlign.Start` (narrow mobile columns turn `TextAlign.Justify` into rivers of whitespace). Never insert manual `\n` inside dynamic or localized paragraphs.

## 1. Proximity & Hierarchy Over Dividers

- **Asymmetric section spacing**: Give headings noticeably more space above than below (for example `16–20.dp` top vs `4–6.dp` bottom) so ownership is unmistakable at a glance without boxes or rules.
- **Tight inside, generous between**: Keep an item's title and supporting summary close (`2–4.dp`) while separating sibling items or groups generously (`16–24.dp`).
- **Eliminate decorative dividers**: Audit custom cards, detail sheets, dialogs, and status sections for redundant `HorizontalDivider` lines added as visual crutches. Remove dividers wherever spacing alone already separates groups (retain standard dividers owned by stock grouped-list components).
- **Avoid multi-axis over-styling**: Do not stack larger size + bold + accent color + divider on the same label. Establish hierarchy with spacing plus one or two style axes.

## 2. Reading Measure & Scale-Safe Line Height

- **Cap long-form reading width on wide screens**: On tablets, unfolded foldables, landscape panes, and wide sheets (`>= 600.dp`), constrain prose containers (release notes, help/about text, diagnostics explanations, empty-state descriptions) with `Modifier.widthIn(max = 600.dp)` (up to `640.dp`, ~40 CJK characters or 45–65 Latin characters per line) to prevent eye-tracking slips across wide lines. Leave data grids, charts, icon browsers, and multi-pane lists unconstrained.
- **Scale line height with font size**: Express `lineHeight` proportionally (`sp` matched to the token or `TextUnit.Em`) so accessibility `fontScale` never collapses vertical rhythm. Keep body prose airy (`~1.4–1.6×`); tighten large display titles and hero metrics (`~1.1–1.25×`).
- **Protect descenders and large fonts**: Never trap `Text` inside fixed `Modifier.height(xx.dp)` containers or `clip` bounds with tight line heights that slice `g`, `y`, `p`, `q`, `j` descenders or clip text at `fontScale = 1.3f`. Use `Modifier.heightIn(min = ...)` with vertical padding.
- **Optical tracking by scale**: Reserve slight negative `letterSpacing` (e.g., `-0.02.em`) for large hero numbers/display headings, and slight positive `letterSpacing` (`0.04.em..0.06.em`) for `<= 11.sp` all-caps micro badges (`VPN`, `AIDL`, `BETA`, `PRO`). Leave normal body text at default tracking.

## 3. Line Breaking & Atomic Value-Unit Pairs

- **Balanced headings**: Apply `lineBreak = LineBreak.Heading` on multi-line dialog titles, sheet headers, onboarding headlines, and empty-state titles so lines stay balanced without single-word runts.
- **Optimized paragraphs**: Apply `lineBreak = LineBreak.Paragraph` on multi-line explanations, release notes, and detail prose for smoother rag and fewer orphan words.
- **Non-breaking value + unit**: Join numbers and units or short atomic tokens with NBSP `\u00A0` (e.g., `128\u00A0MB`, `42\u00A0ms`, `API\u00A0102`, `95\u00A0%`) in string resources and formatters so units never wrap onto a new line alone.

## 4. Tabular Numerals & Mixed-Script Optical Calibration

- **Tabular figures (`tnum`)**: Set `fontFeatureSettings = "tnum"` on live latencies, throughput/speeds, storage sizes, percentages, counters, version columns, and timestamps so updating values never jitter horizontally and stacked rows align cleanly—without switching the whole string to monospace.
- **Inline monospace calibration**: When embedding `FontFamily.Monospace` spans (package names, file paths, flags, commands) inside proportional body text via `AnnotatedString`, scale the monospace `SpanStyle.fontSize` down by `~1–2.sp` (`~0.88–0.92×` of surrounding body size) so optical x-height and typographic color match the prose.
- **Centered CJK optical balance**: Omit trailing full-width periods (`。`) on centered single-line headings, empty-state captions, and dialog titles—the trailing half-em blank inside a full-width period shifts the visual center visibly left. For multi-sentence explanations that require punctuation, switch to `TextAlign.Start`.
- **CJK / Latin spacing**: Maintain clean, consistent spacing between CJK characters and ASCII/numbers in `strings.xml` rather than relying on uneven OEM autospace behavior across Android versions and custom fonts.

## 5. Audit & Verification Workflow

1. **Scoped read-only inventory**: Scan `app/src/` with `git grep` for `HorizontalDivider`, fixed `height(` around `Text`, numeric metrics lacking `tnum`, centered strings ending with `。`, wide-screen prose lacking `widthIn`, and inline `FontFamily.Monospace` spans. Filter out behavior already handled by stock MIUIX components.
2. **Fix at the owner first**: Update shared text styles, formatters, and reusable sheet/dialog/card components before touching leaf screens.
3. **Verify at real reading scale**: Compare before/after screenshots or Compose Previews across:
   - Compact Phone portrait (`~360–412.dp`)
   - Expanded Pad / foldable (`>= 600.dp`, checking reading measure)
   - Enlarged system text (`fontScale = 1.3f`, checking descenders, badges, and row wrapping)

## Attribution

Distilled for Android Jetpack Compose and MIUIX from [Notes by Cuvii — Typography](https://cuvii.dev/notes/zh/typography/), W3C *Requirements for Chinese Text Layout* (CLREQ), Matthew Butterick's *Practical Typography*, and Android Jetpack Compose `TextStyle` / `LineBreak` specifications.
