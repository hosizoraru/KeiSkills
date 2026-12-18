---
name: miuix-os4-adaptation
description: Adapt MIUIX OS4 Glass interfaces in Android or Compose Multiplatform projects. Use for Glass component adoption, regressions in backdrop, chrome or overlays, and responsive MIUIX settings or status layouts.
---

# MIUIX OS4 Glass Adaptation

Use the consuming project's resolved MIUIX version as the baseline. When the task includes selecting or upgrading a Snapshot, pair with `$miuix-snapshot-migration` if available. Use its full published SHA and affected call sites to review component source, docs, and examples at that revision. An OS4 interface task can also start from the project's existing dependency.

## Choose the affected path

- Trace the page through theme, system-bar immersion, Scaffold, scroll container, navigation and overlay ownership (including sheet headers and footers). Keep recording and sampling separate; don't introduce a second host or let a Glass consumer capture itself.
- Start with the matching section of the [Glass integration cases](references/glass-integration-cases.md): backdrop/chrome/search/overlays, motion and idle behavior, or adaptive layout and status feeds. Use its version-specific examples only after checking the resolved API.
- Match the change to the app's real interaction before retiring a wrapper. Preserve task-specific constraints: effective appearance, accessibility, input and focus, IME/Back, save/restore and blur-off or unsupported-device fallbacks. Read the consuming repo's instructions for its design and device requirements.

## Evidence

Compare the affected interaction with the original contract, not just a compile or one settled screenshot. For motion inspect the transition and the settled result; for backdrop verify recognizable sibling content is sampled without sampling itself. Use compatible phone, expanded and fallback cases as required by the change; if runtime evidence is blocked, report what compiled or was inspected separately. Use [the full verification cases](references/glass-integration-cases.md#verify-the-affected-behaviors) for the requested surface.

## Shared navigation chrome

When a compact bottom bar and an expanded rail are selectable styles for the same
screen, keep both surfaces attached to one pager state and one destination
request. Let the pager own the content transition and let the chrome own only its
indicator, press feedback and pointer tracking. Verify rapid taps, reversed
requests, an interrupted drag and the settled page in each style. Record the
motion evidence separately from the final selected item because a final state
cannot reveal an intermediate-page flash.
