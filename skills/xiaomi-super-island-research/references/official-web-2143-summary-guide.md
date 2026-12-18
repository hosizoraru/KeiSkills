# Official Web 2143 Summary Guide

Source URL: `https://dev.mi.com/xiaomihyperos/documentation/detail?pId=2143`

Page role: official summary-state template guide.

## What to look up here

- big-island template families
- small-island template families
- short text and visual density constraints
- summary-state component recommendations

## High-signal takeaways

1. Big-island reference templates are organized into 9 official families.
2. Small-island reference templates are organized into 3 official families.
3. Summary-state favors short, highly legible text over full content.
4. The official small-island template 3 is the icon-plus-text pattern built from `imageTextInfoRight(type = 6)`.

## Practical mapping for KeiOS

Use this page when choosing or naming:

- `MiFocusOfficialTemplatePresets.summaryTemplate1IconOnly(...)`
- `MiFocusOfficialTemplatePresets.summaryTemplate2Text(...)`
- `MiFocusOfficialTemplatePresets.summaryTemplate3IconText(...)`
- `MiFocusOfficialTemplatePresets.summaryTemplate4TerminalIconText(...)`
- `MiFocusOfficialTemplatePresets.summaryTemplate5ProgressText(...)`
- `MiFocusOfficialTemplatePresets.summaryTemplate6Countdown(...)`
- `MiFocusOfficialTemplatePresets.summaryTemplate7FixedDigit(...)`
- `MiFocusOfficialTemplatePresets.summaryTemplate8LargePicture(...)`
- `MiFocusOfficialTemplatePresets.summaryTemplate9DualImageText(...)`
- `MiFocusOfficialTemplatePresets.smallTemplate1Icon(...)`
- `MiFocusOfficialTemplatePresets.smallTemplate2ProgressIcon(...)`
- `MiFocusOfficialTemplatePresets.smallTemplate3IconText(...)`

Then compare with:
- `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusOfficialTemplateCatalog.kt`
- `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusNotificationTemplate.kt`

## Freshness note

Refresh pass on July 9, 2026 recorded page update time `2025-10-23 14:20:03`.
