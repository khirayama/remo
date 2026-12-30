import java.util.Properties

import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.oss.licenses)
}

val apiBaseUrl = providers.gradleProperty("apiBaseUrl")
val debugApiBaseUrl = apiBaseUrl.orElse("http://10.0.2.2:8787").get()
val releaseApiBaseUrl = apiBaseUrl.orElse("https://remo-api.just-do-it-my-life.workers.dev").get()
val localProperties = Properties().apply {
    val propertiesFile = rootProject.file("local.properties")
    if (propertiesFile.isFile) propertiesFile.inputStream().use(::load)
}
val mapsApiKey = providers.gradleProperty("mapsApiKey")
    .orElse(providers.environmentVariable("MAPS_API_KEY"))
    .orElse(providers.provider { localProperties.getProperty("mapsApiKey", "") })
    .get()

// Release signing comes from gradle properties, environment variables or
// local.properties (releaseStoreFile, releaseStorePassword, releaseKeyAlias,
// releaseKeyPassword). Without them, release builds fail fast. Pass
// -PallowDebugSigning=true to explicitly sign with the debug key for local
// verification only (never for distribution).
fun signingValue(name: String): String? = providers.gradleProperty(name)
    .orElse(providers.environmentVariable("REMO_" + name.replace(Regex("([A-Z])"), "_$1").uppercase()))
    .orElse(providers.provider { localProperties.getProperty(name) ?: "" })
    .get().takeIf(String::isNotBlank)
val releaseStoreFile = signingValue("releaseStoreFile")
val allowDebugSigning = providers.gradleProperty("allowDebugSigning").orNull == "true"
val releaseSigningFields = listOf("releaseStoreFile", "releaseStorePassword", "releaseKeyAlias", "releaseKeyPassword")
val missingReleaseSigningFields = releaseSigningFields.filter { signingValue(it) == null }
// Android Studio's Generate Signed Bundle passes these properties to Gradle.
val hasInjectedReleaseSigning = listOf(
    "android.injected.signing.store.file",
    "android.injected.signing.store.password",
    "android.injected.signing.key.alias",
    "android.injected.signing.key.password",
).all { providers.gradleProperty(it).isPresent }
val releaseSigningConfigured = hasInjectedReleaseSigning || missingReleaseSigningFields.isEmpty()

fun buildConfigString(value: String): String =
    "\"${value.replace("\\", "\\\\").replace("\"", "\\\"")}\""

android {
    namespace = "com.remo.app"
    // Compose needs the 37.1 APIs to compile; targetSdk below decides the runtime behavior.
    compileSdk { version = release(37) { minorApiLevel = 2 } }

    defaultConfig {
        applicationId = providers.gradleProperty("applicationId").orElse("com.remo.timeline").get()
        minSdk = 24
        targetSdk = 36
        // Each store upload needs a higher code: pass -PversionCode=<n> (and
        // -PversionName=<x.y.z>) from the release pipeline.
        versionCode = providers.gradleProperty("versionCode").map(String::toInt).orElse(1).get()
        versionName = providers.gradleProperty("versionName").orElse("0.1.0").get()
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        manifestPlaceholders["MAPS_API_KEY"] = mapsApiKey
    }

    // The translations and the licenses every platform reads.
    sourceSets["main"].assets.srcDirs("../../../shared/locales", "../../../shared/licenses")

    signingConfigs {
        if (releaseStoreFile != null) {
            create("release") {
                storeFile = rootProject.file(releaseStoreFile)
                storePassword = signingValue("releaseStorePassword")
                keyAlias = signingValue("releaseKeyAlias")
                keyPassword = signingValue("releaseKeyPassword")
            }
        }
    }

    // Fail fast (only when a release build is requested) instead of silently
    // producing a debug-signed release, or one whose map never loads.
    if (!allowDebugSigning && (!releaseSigningConfigured || mapsApiKey.isBlank())) {
        gradle.taskGraph.whenReady {
            if (allTasks.any { it.project == project && it.name.contains("Release", ignoreCase = true) && (it.name.startsWith("assemble") || it.name.startsWith("bundle") || it.name.startsWith("package") || it.name.startsWith("sign")) }) {
                if (!releaseSigningConfigured) {
                    throw GradleException(
                        "Release signing is not configured (missing: ${missingReleaseSigningFields.joinToString()}). Set releaseStoreFile, releaseStorePassword, releaseKeyAlias and " +
                            "releaseKeyPassword (gradle property, REMO_* environment variable or local.properties), or pass " +
                            "-PallowDebugSigning=true for local-only verification builds.",
                    )
                }
                throw GradleException(
                    "mapsApiKey is not set, so the release build would show a blank map. Set mapsApiKey (gradle property, " +
                        "MAPS_API_KEY environment variable or local.properties), or pass -PallowDebugSigning=true for local-only verification builds.",
                )
            }
        }
    }

    buildTypes {
        debug { buildConfigField("String", "API_BASE_URL", buildConfigString(debugApiBaseUrl)) }
        release {
            buildConfigField("String", "API_BASE_URL", buildConfigString(releaseApiBaseUrl))
            isMinifyEnabled = true
            isShrinkResources = true
            signingConfig = when {
                releaseStoreFile != null -> signingConfigs.getByName("release")
                allowDebugSigning -> {
                    logger.warn("allowDebugSigning=true: signing the release build with the debug key (not for distribution).")
                    signingConfigs.getByName("debug")
                }
                else -> null
            }
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlin { compilerOptions { jvmTarget.set(JvmTarget.JVM_17) } }
    buildFeatures { buildConfig = true; compose = true }
    packaging { resources { excludes += "/META-INF/{AL2.0,LGPL2.1}" } }
}

dependencies {
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.androidx.activity.compose)
    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.ui.graphics)
    implementation(libs.androidx.compose.ui.tooling.preview)
    implementation(libs.androidx.compose.material3)
    implementation(libs.androidx.compose.material.icons.extended)
    implementation(libs.play.services.maps)
    implementation(libs.play.services.location)
    implementation(libs.androidx.work.runtime)
    implementation(libs.androidx.health.connect)
    // Only for making the low resolution copy of a video; playback uses the platform player.
    implementation(libs.androidx.media3.common)
    implementation(libs.androidx.media3.container)
    implementation(libs.androidx.media3.effect)
    implementation(libs.androidx.media3.transformer)
    testImplementation(libs.junit)
    // android.jar only has org.json stubs; the golden test parses the shared fixture.
    testImplementation("org.json:json:20261213")
    testImplementation("org.robolectric:robolectric:4.18.1")
    androidTestImplementation(libs.androidx.junit)
    androidTestImplementation(libs.androidx.espresso.core)
    androidTestImplementation(platform(libs.androidx.compose.bom))
    androidTestImplementation("androidx.compose.ui:ui-test-junit4")
    debugImplementation("androidx.compose.ui:ui-test-manifest")
    debugImplementation(libs.androidx.compose.ui.tooling)
}
