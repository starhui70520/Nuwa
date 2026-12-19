plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "com.rankchord.nuwa.nativeapp"
    compileSdk = 36

    defaultConfig {
        val resolvedAppId = System.getenv("NUWA_APPLICATION_ID")?.takeIf { it.isNotBlank() }
            ?: "com.rankchord.nuwa.nativedebug"
        applicationId = resolvedAppId
        minSdk = 26
        targetSdk = 36
        versionCode = System.getenv("NUWA_VERSION_CODE")?.toIntOrNull() ?: 40002
        versionName = System.getenv("NUWA_VERSION_NAME")?.takeIf { it.isNotBlank() } ?: "0.4.2"
        manifestPlaceholders["appLabel"] = System.getenv("NUWA_APP_LABEL")?.takeIf { it.isNotBlank() }
            ?: if (resolvedAppId == "com.rankchord.nuwa") "Nuwa" else "Nuwa 原生"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    val scaleLab = defaultConfig.applicationId == "com.rankchord.nuwa.scalelab"
    val keystoreFileEnv = System.getenv("NUWA_KEYSTORE_FILE")?.takeIf { !scaleLab && it.isNotBlank() }?.let { file(it) }
    val hasReleaseKeystore = keystoreFileEnv != null && keystoreFileEnv.isFile &&
        !System.getenv("NUWA_KEYSTORE_PASSWORD").isNullOrBlank() &&
        !System.getenv("NUWA_KEY_ALIAS").isNullOrBlank() &&
        !System.getenv("NUWA_KEY_PASSWORD").isNullOrBlank()

    // Both the instrumentation target and its minified cold-start build stay
    // offline, without largeHeap, backups or access to release signing keys.
    if (scaleLab) {
        sourceSets.getByName("release").manifest.srcFile("src/scaleLab/AndroidManifest.xml")
        sourceSets.getByName("debug").apply {
            manifest.srcFile("src/scaleLab/debug/AndroidManifest.xml")
            java.srcDir("src/scaleLab/debug/java")
        }
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                storeFile = keystoreFileEnv
                storePassword = System.getenv("NUWA_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("NUWA_KEY_ALIAS")
                keyPassword = System.getenv("NUWA_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            // Missing or incomplete production credentials yield an unsigned local artifact.
            signingConfig = if (hasReleaseKeystore) signingConfigs.getByName("release") else null
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    // Instrument UI performance without debug tooling. AndroidJUnitRunner needs
    // symbols removed by R8, so compare with the external probe on the release APK.
    if (scaleLab && System.getenv("NUWA_SCALE_PROFILE") == "true") {
        buildTypes.create("benchmark") {
            initWith(buildTypes.getByName("release"))
            // Only the isolated instrumentation variant needs an installable test signature.
            signingConfig = signingConfigs.getByName("debug")
            isDebuggable = false
            isMinifyEnabled = false
            isShrinkResources = false
            matchingFallbacks += "release"
        }
        sourceSets.getByName("benchmark").manifest.srcFile("src/scaleLab/AndroidManifest.xml")
        testBuildType = "benchmark"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    packaging {
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1}"
        }
    }
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2025.06.01"))
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")

    implementation("androidx.core:core-ktx:1.16.0")
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.9.0")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.9.0")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.9.0")
    implementation("androidx.browser:browser:1.8.0")
    implementation("androidx.webkit:webkit:1.14.0")

    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")

    val cameraxVersion = "1.4.2"
    implementation("androidx.camera:camera-core:$cameraxVersion")
    implementation("androidx.camera:camera-camera2:$cameraxVersion")
    implementation("androidx.camera:camera-lifecycle:$cameraxVersion")
    implementation("androidx.camera:camera-view:$cameraxVersion")

    testImplementation("junit:junit:4.13.2")
    testImplementation("com.vaadin.external.google:android-json:0.0.20131108.vaadin1")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
    androidTestImplementation("androidx.test:runner:1.6.2")

    debugImplementation("androidx.compose.ui:ui-tooling")
}
