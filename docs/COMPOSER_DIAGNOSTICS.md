# Local composer diagnostics v2

This is evidence collection, not a fix or a reproduction of the blank-field/Gboard issue.

## Retrieval and retention

Settings > Troubleshooting > export app logs (existing ZIP action) includes
`composer-diagnostics-v2.json`. No ADB is required. This is a separate archive
member, not messages appended to the general logger. The exporter runs on the
UI isolate, where the ring lives; exporting from another isolate would be empty.
The existing app logs alongside this member are NOT guaranteed content-free:
for example, existing mention matching logs include the query. Review/redact
those separately before sharing. This instrumentation introduces no text logs.

Always-on process-local FIFO: newest 128 rows, each exactly 16 clamped integers
(-1..2147483647). No strings/identifiers, controller/span objects or text snapshots
are retained. JSON is at most 20,865 UTF-8 bytes at maximum numeric widths. Nothing is
written to disk until the user exports. Restart loses evidence; Clear Logs clears
this ring too. Previously exported ZIPs/share destinations follow existing retention
and are not revoked by Clear Logs. No network calls/automatic uploads are added.

At sustained four samples/second, 128 rows retain about 32 seconds of activity
for one composer; sends or concurrent composers shorten that window. Idle time
adds no rows. After an incident, stop typing and export promptly without restarting.
The existing export UI and exporter require ordinary log files to exist; a nonempty
diagnostic ring alone does not currently enable a diagnostics-only archive.

## Schema (array indices)

0 event bitmask: 1 controller notification, 2 focus change, 4 pointer-down within
field, 8 mount/controller-or-focus-node replacement; 16 accepted normal-conversation
send intent (separate immediate row, before async preparation).
1 controller UTF-16 length; 2 monotonic milliseconds since diagnostics singleton
creation; 3 selection extent (-1 invalid); 4 composing-active flag; 5 focus flag;
6 existing RenderEditable span UTF-16 length (WidgetSpan counts as one);
7/8 RenderEditable width/height rounded logical pixels; 9 minimum known effective
text-span alpha (0..255, -1 unknown); 10 milliseconds since the surrounding proxy's
last completed paint call (-1 never observed); 11 traversal limit reached;
12 coalesced event count; 13 Android Battery Saver (0 off, 1 on);
14 battery percentage (0..100); 15 power snapshot age in milliseconds, measured
from request start. Unknown/unavailable values are -1. Send rows only supply
event/length/time; other fields have defaults and are not a layout snapshot.

## Cost and lifecycle

One non-resetting 250ms timer per mounted instrumented field while events arrive;
no idle polling. Up to four sampled rows/second per active field. Input listeners
only OR flags/increment a bounded count and start a timer if absent. Sampling visits
only the field subtree (64 processed render nodes) and up to 128 inline span nodes;
no text concatenation, buildTextSpan calls, glyph rasterization or selection-box
layout requests. Span lengths read existing strings' O(1) lengths. Child traversal
callbacks after the render-node cap return immediately. A large sibling list can
still incur callbacks; the production TextField subtree is framework-controlled.

The proxy reads a stopwatch after its normal paint; no frame callbacks, repaint
requests, forced GC, screenshots, persistent timing listeners or new repaint
boundaries. Timers/listeners are cancelled/removed on replacement and dispose.
Records survive disposal for export, but do not retain the disposed field.

## Power snapshot policy

Only mount and app resume request a two-number snapshot through the existing Android
method channel. No battery dependency, new permission, retained native receiver,
broadcast subscription, per-keystroke request or periodic/background polling is added.
PowerManager.isPowerSaveMode is read independently of battery percentage (from the
sticky ACTION_BATTERY_CHANGED intent with a null receiver). This is Battery Saver,
NOT Doze/device-idle state, charging status, or a low-percentage heuristic.

Each probe caches only two integers and a monotonic request timestamp. A two-second
one-shot timeout bounds waiting; failures, unsupported/non-Android platforms, invalid
values and pending requests stay unknown. Lifecycle departure invalidates the cache
and late responses; disposal removes the lifecycle observer and rejects late results.
Power updates do not schedule frames or add ring rows. Existing sampling copies the
cache; send-intent rows keep unknown power fields. The cache may become stale while
remaining foregrounded (including an in-place Saver toggle); inspect snapshot age.
This deliberately sparse policy does not promise to capture every Saver transition.

## Interpretation and limits

Compare controller vs existing span length, size and alpha, then paint age.
Mention replacement spans can intentionally differ in length from the controller.
Sampling occurs in a timer, not synchronized to post-frame: a snapshot may precede
a pending layout/paint and show the prior span. Repeated samples are stronger
than one mismatch. Zero alpha is suspicious, but shaders/ancestor opacity/clips,
font fallback and background contrast are not characterized.

Proxy paint progress is NOT proof that RenderEditable glyphs painted or that the
GPU/Android compositor presented a frame. Descendant repaint boundaries can paint
without repainting this proxy. No raster/frame-presentation telemetry is claimed.
Focus changes and field pointer intent are captured, but native IME show requests,
show acknowledgments and Gboard state are NOT instrumented. Creator-send intent,
subject fields and inline edits are not separately covered. Concurrent composers
share one ring without identifiers; attribution can be ambiguous. A stalled UI
isolate also stalls the sampling timer. Export before killing/restarting the app.

No message/clipboard contents, contact/participant IDs, key names, screenshots,
platform InputConnection payloads, or server identifiers are added by this feature.
Lengths, selection positions and timing are metadata and should still be treated
as private. Host tests do not establish native Gboard behavior or phone overhead.

## Sparse native editor boundary (`composer-editor-v1.json`)

Additional independent FIFO: 64 rows of exactly 22 integers (-1..2147483647),
maximum 15617 bytes. Export and Clear Logs include both rings; v2 is unchanged.
No content, target/client IDs, addresses, raw object hashes, key events or
InputConnection payloads. Four native weak-reference slots retain only the last
observed connection/editable/plugin/view, with saturating anonymous generations.
Zero generation means absent; -1 unknown. Generations identify consecutive observed
objects only (not durable identity), never contacts. No strong editor retention.

Requests occur only on mount/rebind (bit 1), focus notification (2), accepted main
TextField onTap (4), and resume (8), coalesced in a fixed 100ms window. No requests
from controller notifications, pointer-down, periodic sampling, paint or frames.
Initial lifecycle must be resumed; inactive or unknown (null) mounts wait for resume.
This native-editor gate does not change the separate mount/resume power policy.
One request at a time per probe; two-second timeout. Departure/rebind/disposal
invalidates pending replies. No focus/show/restart/createInputConnection calls,
engine patch, native method interception or batching changes. Focus notifications
can include focus-property changes, not just focus acquisition. Accepted tap uses
existing TextField.onTap semantics; it does not change onTapAlwaysCalled.

Indices: 0 request-start time on the same monotonic clock as v2; 1 event mask;
2 Flutter hasFocus; 3 canRequestFocus; 4 primaryFocus is this node;
5 hasPrimaryFocus. Missing probe node gives -1, not false.
Native fields (6..21): status; attached; window focus; view self-focus;
target enum (0 none, 1 framework, 2 virtual display, 3 physical display);
configuration present; restart pending; adapter batch depth; editable batch depth;
notification depth; connection generation; editable generation; plugin generation;
view generation; plugin-view match; traversal exhausted.
Status: 0 read succeeded, 1 no FlutterView found, 2 reflection/schema failure,
3 wrong thread, 4 plugin absent. Missing/old bridge/timeout/malformed response gives
all native fields -1. Reflection failure clears private-field results to unknown.

Native snapshot runs on Android's main thread, searches at most 64 view nodes and
16 superclass levels. There are no native subscriptions. This observes current
connection lifecycle state and replacement between sparse observations, NOT every
begin/end/close event or causal close ordering. A stable editable generation with
positive depth while replacement adapter depth is zero is evidence consistent
with a batch leak, not proof of cause. Legal in-progress batches are possible.
Dart flags precede asynchronous native capture; v2 and native rows are correlated
by request time, not an atomic frame snapshot; concurrent composers remain ambiguous.

Release/R8 may rename private fields/classes: explicit unknown is intentional;
no broad keep rules or engine retention/behavior changes are introduced. A phone
snapshot and minified-release reflection success remain unverified. Host native
checks use the pinned embedding with API35 Robolectric; no phone installation.
