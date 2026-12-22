# The harness build's instrumented-test APK (minified because the app is).
# Test libraries refer to optional classes that aren't on the device; they're never loaded.
-dontwarn androidx.concurrent.futures.SuspendToFutureAdapter
-dontwarn javax.lang.model.**
-dontwarn com.google.errorprone.annotations.**
# Keep the tests themselves: the runner finds them by reflection.
-keep class com.willschulz.agenda.** { *; }
-keep class androidx.test.** { *; }
-keep class org.junit.** { *; }
-keep class androidx.compose.ui.test.** { *; }
