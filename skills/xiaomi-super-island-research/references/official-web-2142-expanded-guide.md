# Official Web 2142 Expanded Guide

Source URL: `https://dev.mi.com/xiaomihyperos/documentation/detail?pId=2142`

Page role: official expanded-state template guide.

## What to look up here

- expanded template numbering
- OS2 and OS3 template availability
- official button component families
- combinations of base text, picture, IM, cover, progress, and button structures

## High-signal takeaways

1. This page is the primary current source for expanded-state public template families.
2. Official button family mapping is:
   - `button2`
   - `button3`
   - `button4` equals `textButton`
   - `button5` equals `highlightInfoV3`
3. The page reflects numbering drift that moved beyond the PDF tail numbering. Web includes a `模版22` family for the new image-text plus picture plus progress structure.
4. OS3 adds newer button and new-image-text structures beyond the OS2 baseline families.

## Practical mapping for KeiOS

Use this page when choosing or naming:

- `MiFocusExpandedComponent.button2Hint(...)`
- `MiFocusExpandedComponent.button3IconText(...)`
- `MiFocusExpandedComponent.button4TextButtons(...)`
- `MiFocusExpandedComponent.button5Highlight(...)`
- `MiFocusExpandedSpec.dualTextButtons(...)`
- `MiFocusExpandedSpec.highlightCapsuleAction(...)`

Then compare with:
- `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusOfficialTemplateCatalog.kt`
- `KeiOS/readme/MI_FOCUS_NOTIFICATION_TEMPLATES.md`

## Freshness note

Refresh pass on July 9, 2026 recorded page update time `2026-01-29 10:49:01`.
