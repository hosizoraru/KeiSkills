---
name: xiaomi-super-island-research
description: Use when HyperOS or Xiaomi Super Island and Focus Notification work across KeiOS, KeiMi, or KeiHome needs official template selection, protocol lookup, PDF and Web cross-reference, APK-example comparison, or module updates without re-discovering source links.
argument-hint: "[template, component, behavior, APK clue, or question]"
user-invocable: true
---

# Xiaomi Super Island Research

## When to use

Use this when:
1. A task mentions Xiaomi HyperOS Super Island, 焦点通知, Focus Notification, `miui.focus.*`, or official template numbers.
2. You need the official Xiaomi source of truth for summary-state, expanded-state, protocol fields, or template selection.
3. You want the default PDF, Web, and KeiOS/KeiMi/KeiHome integration entry points without asking the user for links again.
4. You need to compare official templates with real APK examples before touching KeiOS, KeiMi, or KeiHome module code.

Do not use this for:
1. Generic Android notification work with no Xiaomi Super Island or Focus Notification behavior.
2. Pure app-internal UI refactors that do not depend on HyperOS template rules.
3. Cases where the question is already fully answered by current KeiOS local code and no official rule check is needed.

## Default source stack

Read sources in this order:

1. `references/source-of-truth.md`
2. `references/pdf-web-crosswalk.md`
3. The specific official Web summary:
   - `references/official-web-2131-development-guide.md`
   - `references/official-web-2142-expanded-guide.md`
   - `references/official-web-2143-summary-guide.md`
4. `references/keios-local-integration-points.md`
5. Official PDF when structure details or page-level examples matter (download from the direct link in `references/source-of-truth.md` if not cached locally, e.g. under `KeiOS/docs/`):
   - `KeiOS/docs/小米超级岛模板库20260129.pdf`

## Procedure

1. Identify the question type:
   - protocol and field wiring
   - summary-state template choice
   - expanded-state template choice
   - APK behavior comparison
   - KeiOS module implementation
2. Read the matching reference files first instead of broad search.
3. If the question depends on exact official wording, current support, or current template numbering, reopen the official Web page and check the page `更新时间`.
4. If the question depends on page layout, example cards, appendix constraints, or component JSON examples, inspect the local PDF after reading the local summaries.
5. If the task touches KeiOS implementation, read these repo files before editing:
   - `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusOfficialTemplateCatalog.kt`
   - `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusNotificationTemplate.kt`
   - `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusNotificationModels.kt`
   - `KeiOS/readme/MI_FOCUS_NOTIFICATION_TEMPLATES.md`
6. If the task references a real APK or private Xiaomi behavior, compare official docs with APK analysis findings and keep the boundary explicit:
   - official docs define public protocol and supported structures
   - APK findings define private override patterns and host-side polish ideas

## Refresh policy

Treat local reference `.md` files as the fast path.

Reopen official Web pages when any of these is true:
1. The task asks for the latest or current official status.
2. The task depends on template numbering that may drift across revisions.
3. The page may have changed after the last local summary.
4. The user asks for a direct source-backed answer.

When Web and local summaries differ:
1. Trust the official Web page for current public behavior.
2. Trust the local PDF for stable page layout, examples, and appendix organization.
3. Call out the difference explicitly in the answer.

## APK and private-behavior rule

Use APK findings to learn private enhancement patterns such as:
- custom action icons
- label chips
- subtitle-right emphasis
- background artwork
- split text strategies

Use official docs to decide what is stable public input versus private host-side post-processing.

## Evidence to retain

Identify the requested template, component or field. Distinguish official Web/PDF contracts from local implementation and observed APK behavior; state the recheck date when freshness affects the answer. When changing KeiOS, keep reusable presets and protocol notes in the relevant module. Keep undocumented host behavior in explicit host-side or override models.
