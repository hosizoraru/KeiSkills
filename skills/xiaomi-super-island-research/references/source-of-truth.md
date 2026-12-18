# Xiaomi Super Island Source Of Truth

## Canonical official sources

1. Development and protocol guide  
   URL: `https://dev.mi.com/xiaomihyperos/documentation/detail?pId=2131`  
   Role: public protocol, access flow, `miui.focus.param`, `miui.focus.actions`, `miui.focus.pics`, custom `RemoteViews` keys, OS gating.

2. Expanded-state template guide  
   URL: `https://dev.mi.com/xiaomihyperos/documentation/detail?pId=2142`  
   Role: expanded-state template families, button component mapping, OS2 and OS3 structure differences, official numbering.

3. Summary-state template guide  
   URL: `https://dev.mi.com/xiaomihyperos/documentation/detail?pId=2143`  
   Role: summary-state template families, big-island and small-island structure guidance, short-text layout rules.

4. Official PDF template library  
   Web direct link: `https://mag-admin.cnbj1.mi-fds.com/mag-admin/island/小米超级岛模板库20260129.pdf`  
   Local repo path (when cached): `KeiOS/docs/小米超级岛模板库20260129.pdf`  
   Role: long-form visual reference, page-by-page examples, appendices, JSON snippets, component constraints.

## Current page freshness markers

These dates came from the official Xiaomi pages during the July 9, 2026 refresh pass:

- `pId=2131`: updated `2026-01-29 10:51:01`
- `pId=2142`: updated `2026-01-29 10:49:01`
- `pId=2143`: updated `2025-10-23 14:20:03`

Always recheck the live page when current public behavior matters.

## Local KeiOS entry points

- `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusOfficialTemplateCatalog.kt`
- `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusNotificationTemplate.kt`
- `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusNotificationModels.kt`
- `KeiOS/readme/MI_FOCUS_NOTIFICATION_TEMPLATES.md`

## Decision rule

- Need current official support or updated numbering: read Web.
- Need page layout, appendix details, or example screenshots: read PDF.
- Need KeiOS implementation details: read the local code and README.
- Need private Xiaomi polish ideas: compare APK evidence after the official sources.
