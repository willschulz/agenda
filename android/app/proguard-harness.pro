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
