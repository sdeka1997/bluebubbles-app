# widgets/message/ — Message Rendering (54+ files)

A message renders as a composition of specialized sub-widgets.

## Component Routing
| Directory | Renders | Details |
|-----------|---------|---------|
| `message_holder/` | Outer bubble, alignment, tail, sender name | → CLAUDE.md inside |
| `text/` | Text content inside bubble | |
| `attachment/` | Images, video, audio, stickers, contact cards | → CLAUDE.md inside |
| `reaction/` | Tapback emoji display and picker | → CLAUDE.md inside |
| `reply/` | Quoted reply bubble and reply line | → CLAUDE.md inside |
| `timestamp/` | Delivery status, read receipts, date separators | → CLAUDE.md inside |
| `typing/` | Typing indicator | |
| `popup/` | Long-press context menu / action sheet | → CLAUDE.md inside |
| `interactive/` | Apple Pay, Game Pigeon, URL previews, maps, embedded media | → CLAUDE.md inside |
| `chat_event/` | System messages (member added, subject changed) | |
| `misc/` | Message editing, selection, swipe-to-reply dispatcher, bubble effect overlay (`bubble_effects.dart`) | → CLAUDE.md inside |
| `parts/` | Per-part-type renderers (a message can have multiple parts) | |
| `shared/` | Shared utilities across message widgets | |

## Message Clones

`MessagePopup` re-renders the bubble it was opened from against the **same** `MessageState`, so
while the popup is open there are two complete copies of every widget in that message — each with
its own state and its own listeners on the shared observables. Anything that reacts to a shared
signal by *doing work* (rather than just drawing) must check
`MessageCloneScope.of(context)` in `initState` and skip subscribing, or the work runs twice.
`previewRefreshKey` is the case this was built for: "Refresh Preview" is dispatched before the
popup closes, so both listeners fire.

See `shared/message_clone_scope.dart`.

## Related
- Reactive state: `lib/app/state/message_state.dart`
- DB model: `lib/database/io/message.dart`
- Animations: `lib/app/animations/`
- Full-screen send effect overlay + picker (balloon, confetti, etc.): sibling directory `conversation_view/widgets/effects/` → `CLAUDE.md` inside
- Popup action handlers: `popup/actions/` (menu behavior extracted from `popup/message_popup.dart`)

## Timeline headers

`MessageHolder` has one header sequence: a recorded transport change, then the
date/time separator, then message content. Keep that order in this existing
column. Both labels use `timestamp/separator_spacing.dart` for their base text
style and a single 14 logical pixel gap; adjacent separators collapse the second
leading padding using the actual transport label's resolved presence. Date emphasis remains in the timestamp's
rich text. Unknown/transient/group-event transport guards still apply. The
rendered order, typography and single-label spacing cases are covered by
`message_chronology_update_test.dart`.

## Reply context invalidation

MessageHolder observes its message's `MessagesService.messageUpdateTrigger`
revision alongside part/status observables. A quoted parent can become available
without changing the reply's text or parts; dependent-row invalidation must
render that context without remounting the holder or waiting for an unrelated
list rebuild. The late-parent chronology widget test covers that contract.

## Pending and quoted palettes
iOS outgoing text, quoted text and reaction badges use the shared
`ColorSchemeHelpers.outgoingPalette` with the message's recorded service. Known
transports keep their configured fill while pending; unknown pending transport
uses the theme loading surface without inferring service from its filing chat.
Quoted rendering observes later hydration. TailPainter invalidates color and
geometry changes. In-thread reaction badges do not paint a flat surface-colored
backing rim over the conversation backdrop; the settings picker retains its
separate selection styling.
