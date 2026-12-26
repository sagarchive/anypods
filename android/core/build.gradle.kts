import org.jetbrains.kotlin.gradle.dsl.JvmTarget

// No Android in here: protocols, pairing logic and control rows run and are tested on any JVM.
plugins { kotlin("jvm") }

kotlin { compilerOptions { jvmTarget = JvmTarget.JVM_17; allWarningsAsErrors = true } }
java { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }

dependencies { testImplementation("junit:junit:4.13.2") }
tasks.test { testLogging { exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL } }
