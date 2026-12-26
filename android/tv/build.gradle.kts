import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    kotlin("android")
}

android {
    namespace = "dev.anypods.tv"
    compileSdk = 35
    defaultConfig {
        applicationId = "dev.anypods.tv"
        minSdk = 25          // Fire OS 6
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0"
    }
    buildFeatures { buildConfig = true }
    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
    // The model names and Fast Pair IDs are the Mac app's own files.
    sourceSets["main"].assets.srcDir("../../Sources/AnyPodsCore/Resources")
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            signingConfig = signingConfigs.getByName("debug")   // for sideloading; a store release needs its own key
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }
    lint { warningsAsErrors = true; disable += setOf("GradleDependency", "AndroidGradlePluginVersion", "OldTargetApi", "NewerVersionAvailable", "IconMissingDensityFolder") }
}

kotlin { compilerOptions { jvmTarget = JvmTarget.JVM_17; allWarningsAsErrors = true } }

dependencies { implementation(project(":core")) }
