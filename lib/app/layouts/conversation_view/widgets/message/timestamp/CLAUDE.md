# timestamp/ — Delivery Status & Date Separators

Shows when a message was sent and its delivery/read status.

## Files

| File | Purpose |
|------|---------|
| `message_timestamp.dart` | Timestamp label (iOS: slides in from right on tap; Samsung: always visible) |
| `delivered_indicator.dart` | Delivery status checkmarks (sent / delivered / read) |
| `separator_spacing.dart` | Shared 14 logical pixel padding and base text style for date/time and transport separators |
| `transport_separator.dart` | Labels native transport runs, sharing date/time separator spacing |
| `timestamp_separator.dart` | Full-width date header between messages from different days ("Today", "Yesterday", etc.) |

## Skin Behavior

| Skin | Timestamp visibility | Delivered indicator |
|------|---------------------|---------------------|
| iOS | Slides in from right on tap | Shown below the last sent message |
| Material | Shown inline in message row | Shown below the message |
| Samsung | Always visible (left of bubble) via `SamsungTimestampObserver` | Shown below the message |

## Reactivity

```dart
Obx(() {
  final dateCreated = controller.messageState?.dateCreated.value ?? message.dateCreated;
  // ... render timestamp
})
```

Reactive so edit timestamps update in real time.

## Date Separator

`MessageHolder` renders a recorded transport change before `TimestampSeparator`, then the message content. `TimestampSeparator` compares creation times: the ordinary skins use a gap over 30 minutes; Samsung uses a calendar-day boundary. Date/time text uses the existing formatting helpers. Both separator widgets use the same base label style, wallpaper-aware color and shared spacing from `separator_spacing.dart`: ordinary outer padding is14; a timestamp following a rendered transport label omits its leading padding so their shared gap remains14 rather than28; timestamp date emphasis remains intentional.

## Delivered Indicator

`DeliveredIndicator` only renders for the last sent message in a run of consecutive sent messages. Uses `MessageState.isDelivered`, `isRead`, and `isSending` to choose the icon/label.

Transport uses `resolvedLabel` for both rendering and adjacent-spacing decisions.
`startsLoadedHistory` describes the beginning of the loaded window, not a claim
that the server has no older rows. Unknown services/gaps never inherit a guessed
chat transport. Initial cached header presence and bubble position across a held
network response/reopen are covered by the chronology tests.

The iOS conversation timestamp uses `buildSeparatorDateIOS` rather than compact
chat-list `buildDate`: Today/Yesterday or abbreviated weekday/month/day, adding
the year for a different calendar year, then "at" and the existing12/24-hour
time. Other skins retain their existing date formatting and separator thresholds.
