# Official Web 2131 Development Guide

Source URL: `https://dev.mi.com/xiaomihyperos/documentation/detail?pId=2131`

Page role: public development and protocol guide for Xiaomi HyperOS Super Island and Focus Notification delivery.

## What to look up here

- `miui.focus.param`
- `miui.focus.actions`
- `miui.focus.pics`
- custom `RemoteViews` keys such as `miui.focus.rvBar` and `miui.focus.rvBarNight`
- protocol payload structure
- permission and access flow
- OS support requirements

## High-signal takeaways

1. This page is the primary public source for protocol fields and delivery wiring.
2. The public client route still centers on `Notification.extras`.
3. Official button and picture content are wired through the public focus payload instead of app-private channels.
4. Custom `RemoteViews` support exists in the protocol surface, but it is a different concern from standard template JSON.

## How to use this with KeiOS

Read this page first when the question is:
- which public bundle key should be written
- whether a field is part of the supported public protocol
- whether a capability belongs in `miui.focus.param`, `actions`, `pics`, or host-side post-processing

Then compare with:
- `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusNotificationTemplate.kt`
- `KeiOS/core-notification/src/main/java/os/kei/core/notification/focus/MiFocusNotificationModels.kt`

## Freshness note

Refresh pass on July 9, 2026 recorded page update time `2026-01-29 10:51:01`.
