# Exact notification identity regression

Run on Air: `bash test/native/archive_notification/run.sh`.

The isolated harness compiles the current production DeleteNotificationHandler and
MethodCallHandlerImpl, with only Constants/logging substituted. Robolectric 4.14.1
API35 exercises NotificationManager posting, active identities, cancellation and
summary retention. The collision test deliberately targets the second active
same-ID notification because Android does not guarantee enumeration order.

Uses cached Air SDK35, Flutter embedding, Kotlin 1.9.22, JDK21 and Gradle 8.14;
no app installation or shared checkout build. Scripting compiler dependencies
are excluded because this harness contains no Kotlin scripts and their runtime
is not cached. Compile against SDK android.jar, not android-all: the latter
introduces nullable annotations absent in the app SDK compilation.

This covers cancellation, not durable DartWorker success/error/timeout or races
between checking message identity and cancellation. The run prints an isolated
temporary directory containing JUnit XML; it intentionally retains evidence.
