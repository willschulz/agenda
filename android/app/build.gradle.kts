plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
    alias(libs.plugins.ksp)
}

// Release signing, only from the environment (android/tools/build-release.sh);
// no keystore or password is ever kept in the repository.
val releaseKeystore: String? = System.getenv("AGENDA_ANDROID_KEYSTORE")?.takeIf { it.isNotBlank() }

android {
    namespace = "com.willschulz.agenda"
    compileSdk = 36
    buildToolsVersion = "36.1.0"

    defaultConfig {
        applicationId = "com.willschulz.agenda"
        minSdk = 31
        targetSdk = 36
        versionCode = 1
        versionName = "0.1.0"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        // Plain http to the device's own loopback (adb reverse to a dev server): debug and harness builds only.
        buildConfigField("boolean", "ALLOW_LOCAL_HTTP", "false")
    }

    signingConfigs {
        if (releaseKeystore != null) {
            create("release") {
                storeFile = file(releaseKeystore)
                storePassword = System.getenv("AGENDA_ANDROID_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("AGENDA_ANDROID_KEY_ALIAS")
                keyPassword = System.getenv("AGENDA_ANDROID_KEY_PASSWORD") ?: System.getenv("AGENDA_ANDROID_KEYSTORE_PASSWORD")
            }
        }
    }

    buildTypes {
        debug {
            // Installs beside a release build, so a tester can keep both.
            applicationIdSuffix = ".debug"
            versionNameSuffix = "-debug"
            buildConfigField("boolean", "ALLOW_LOCAL_HTTP", "true")
        }
        release {
            // R8 shrinks and obfuscates; keep rules in proguard-rules.pro, tested
            // by running the harness on the `harness` build below. The mapping
            // (build/outputs/mapping/release/mapping.txt) turns a tester's stack trace back.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            // A real key from the environment; otherwise unsigned, unless
            // build-release.sh --debug-signed asks for the SDK's debug key.
            signingConfig = when {
                releaseKeystore != null -> signingConfigs.getByName("release")
                System.getenv("AGENDA_ANDROID_DEBUG_SIGNED") == "1" -> signingConfigs.getByName("debug")
                else -> null
            }
        }
        // The release build, shrunk by R8 exactly as release is, but debug-signed,
        // installable beside the others, and allowed to reach a dev server over
        // adb reverse: the walkthrough and end-to-end tests run on it to prove
        // the keep rules (android/tools/e2e.sh --build harness).
        create("harness") {
            initWith(getByName("release"))
            applicationIdSuffix = ".harness"
            versionNameSuffix = "-harness"
            signingConfig = signingConfigs.getByName("debug")
            buildConfigField("boolean", "ALLOW_LOCAL_HTTP", "true")
            matchingFallbacks += listOf("release")
            // The instrumented tests reach into the app (its container, repository).
            proguardFiles("proguard-harness.pro")
            // The test APK is shrunk too; its libraries refer to classes it never loads.
            testProguardFiles("proguard-harness-test.pro")
        }
    }

    // Which build the instrumented tests run against: debug, or harness (-Pagenda.testBuildType=harness).
    testBuildType = (project.findProperty("agenda.testBuildType") as String?) ?: "debug"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    sourceSets {
        // The shared contract test vectors, read straight from the Swift
        // package so every implementation tests against the same file.
        getByName("test").resources.srcDir(
            rootProject.file("../apple/AgendaSyncCore/Tests/AgendaSyncCoreTests/Fixtures")
        )
        // The recorded starter board, for the emulator smoke test's fake Mac.
        getByName("androidTest").assets.srcDir("src/test/resources")
        // The harness build talks to a dev server like debug does.
        getByName("harness").res.srcDir("src/debug/res")
        // ...but its code is release's (no debug audio input: it records like a release build).
        getByName("harness").java.srcDir("src/release/java")
    }

    testOptions {
        unitTests.isReturnDefaultValues = true
        unitTests.all {
            // LiveMacTest runs only when this names a dev server; rerun when it changes.
            it.inputs.property("agendaLiveUrl", System.getenv("AGENDA_LIVE_URL") ?: "")
            it.environment("AGENDA_LIVE_URL", System.getenv("AGENDA_LIVE_URL") ?: "")
        }
    }

    lint {
        abortOnError = true
        warningsAsErrors = false
        checkDependencies = true
        // Newer library versions are adopted deliberately, not by lint.
        disable += setOf("GradleDependency", "NewerVersionAvailable", "AndroidGradlePluginVersion")
    }

    packaging {
        resources.excludes += setOf("META-INF/{AL2.0,LGPL2.1}", "META-INF/LICENSE*", "META-INF/NOTICE*")
    }
}

kotlin {
    jvmToolchain(21)
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}

ksp {
    arg("room.schemaLocation", "$projectDir/schemas")
}

dependencies {
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.androidx.lifecycle.process)
    implementation(platform(libs.compose.bom))
    implementation(libs.compose.ui)
    implementation(libs.compose.ui.tooling.preview)
    implementation(libs.compose.material3)
    implementation(libs.compose.material.icons)
    implementation(libs.room.runtime)
    implementation(libs.room.ktx)
    ksp(libs.room.compiler)
    implementation(libs.camera.core)
    implementation(libs.camera.camera2)
    implementation(libs.camera.lifecycle)
    implementation(libs.camera.view)
    implementation(libs.zxing.core)
    implementation(libs.okhttp)
    implementation(libs.kotlinx.serialization.json)
    implementation(libs.kotlinx.coroutines.android)

    debugImplementation(libs.compose.ui.tooling)
    debugImplementation(libs.compose.ui.test.manifest)

    testImplementation(libs.junit)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.okhttp.mockwebserver)

    androidTestImplementation(libs.androidx.test.junit)
    androidTestImplementation(libs.androidx.test.runner)
    androidTestImplementation(libs.androidx.test.rules)
    androidTestImplementation(libs.espresso.core)
    androidTestImplementation(platform(libs.compose.bom))
    androidTestImplementation(libs.compose.ui.test.junit4)
    androidTestImplementation(libs.okhttp.mockwebserver)
}
