# KeiOS Local Integration Points

## Core implementation files

1. Official local catalog  
   `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusOfficialTemplateCatalog.kt`

2. JSON builder facade  
   `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusNotificationTemplate.kt`

3. Local model layer  
   `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusNotificationModels.kt`

4. Human-oriented local guide  
   `KeiOS/readme/MI_FOCUS_NOTIFICATION_TEMPLATES.md`

## What each file owns

### `MiFocusOfficialTemplateCatalog.kt`

Use this file for:
- official template numbering
- summary and small-island preset entry points
- expanded template directory and OS support notes
- local naming for template families

### `MiFocusNotificationTemplate.kt`

Use this file for:
- public `miui.focus.param` JSON building
- picture registration
- action registration
- summary and expanded component serialization
- compatibility patches when `focus-api` lacks a public structure, such as small-island `imageTextInfoRight(type = 6)`

### `MiFocusNotificationModels.kt`

Use this file for:
- local model shape
- helper presets
- private override models
- summary and expanded component boundaries

### `MI_FOCUS_NOTIFICATION_TEMPLATES.md`

Use this file for:
- human-readable quick reference
- official and APK boundary notes
- template and action mapping
- local usage guidance for follow-up implementation

## APK evidence boundary

When a Xiaomi APK shows behavior beyond the official templates:

- keep public structure in the local official catalog and template builder
- model private polish explicitly in local override types
- avoid treating a stale third-party `focus-api` wrapper as the source of truth

## Current local direction

KeiOS already moved toward:

- official docs and PDF as public structure authority
- APK findings as private enhancement evidence
- module-local catalog and docs as the long-term knowledge base

Follow that direction when adding more templates or private polish later.
