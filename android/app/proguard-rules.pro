# R8 rules for release builds (and the `harness` build, which tests them).
#
# The libraries bring their own rules: kotlinx.serialization (its generated
# serializers), Room, OkHttp, CameraX and Compose. Agenda reads JSON through
# explicit serializers and JsonElement, and uses no reflection of its own, so
# little is needed here. If a release build misbehaves where debug doesn't,
# run android/tools/e2e.sh --build harness and look here first.

# Readable stack traces from testers: line numbers stay; the mapping file
# (app/build/outputs/mapping/release/mapping.txt) restores the names.
-keepattributes SourceFile,LineNumberTable
-renamesourcefileattribute SourceFile

# kotlinx.serialization: keep each @Serializable class's companion serializer()
# lookups working when the class is obfuscated (belt and braces over the
# library's own rules).
-keepattributes *Annotation*, InnerClasses
-keepclassmembers @kotlinx.serialization.Serializable class com.willschulz.agenda.** {
    *** Companion;
    *** INSTANCE;
    kotlinx.serialization.KSerializer serializer(...);
}
-keepclasseswithmembers class com.willschulz.agenda.** {
    kotlinx.serialization.KSerializer serializer(...);
}
