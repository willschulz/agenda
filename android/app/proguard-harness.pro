# Only for the `harness` build: the instrumented tests call into the app
# directly (its container, repository, pairing and feedback outbox), so those
# entry points keep their names there. Everything they use underneath, and
# every library, is shrunk exactly as in release.
-keep class com.willschulz.agenda.AppContainer { *; }
-keep class com.willschulz.agenda.AppContainerKt { *; }
-keep class com.willschulz.agenda.AgendaApplication { *; }
-keep class com.willschulz.agenda.data.BoardRepository { *; }
-keep class com.willschulz.agenda.data.BoardData { *; }
-keep class com.willschulz.agenda.data.SyncStatus { *; }
-keep class com.willschulz.agenda.data.Connection { *; }
-keep class com.willschulz.agenda.data.SyncIssue { *; }
-keep class com.willschulz.agenda.model.** { *; }
-keep class com.willschulz.agenda.pairing.** { *; }
-keep class com.willschulz.agenda.feedback.FeedbackOutbox { *; }
-keep class com.willschulz.agenda.feedback.Screenshot { *; }
-keep class com.willschulz.agenda.ui.MainActivity { *; }

# Libraries the test APK uses from the app's classpath (the test APK doesn't carry its own
# copy of anything the app already has, so R8 must not strip them here). These all ship
# their own consumer rules for release; keeping them whole only affects the harness build.
-keep class androidx.tracing.** { *; }
-keep class androidx.compose.ui.** { *; }
-keep class androidx.compose.runtime.** { *; }
-keep class androidx.activity.** { *; }
-keep class androidx.lifecycle.** { *; }
-keep class kotlinx.coroutines.** { *; }
-keep class kotlinx.serialization.** { *; }
-keep class okhttp3.** { *; }
-keep class okio.** { *; }
-keep class kotlin.** { *; }
