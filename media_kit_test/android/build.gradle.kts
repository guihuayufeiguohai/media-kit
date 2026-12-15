allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

// wakelock_plus 1.7.x skips applying the Kotlin Gradle plugin on AGP >= 9
// (expecting AGP's built-in Kotlin), but Flutter sets android.builtInKotlin=false
// so its top-level `kotlin { compilerOptions { ... } }` block fails to resolve.
// Apply KGP explicitly for it; the plugin version comes from settings.gradle.kts.
subprojects {
    if (name == "wakelock_plus") {
        pluginManager.apply("org.jetbrains.kotlin.android")
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
