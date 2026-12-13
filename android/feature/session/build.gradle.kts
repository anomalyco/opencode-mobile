import javax.inject.Inject

plugins {
    id("opencode.android.feature")
}

android {
    namespace = "ai.opencode.feature.session"
    // Robolectric resolves the composer's drawables and fonts (ComposerIdentityTests hosts SessionView).
    testOptions.unitTests.isIncludeAndroidResources = true
}

// The graph is acyclic: media, voice, system < transcript, composer, settings < session < drawer <
// app.
dependencies {
    api(project(":feature:transcript"))
    api(project(":feature:composer"))
    api(project(":feature:voice"))
    api(project(":feature:media"))
    api(project(":feature:system"))
    // PredictiveBackHandler / LocalOnBackPressedDispatcherOwner for SessionPageStack's back.
    implementation(libs.androidx.activity.compose)
    // ProviderIcon: OpenCode's provider logos ship, drawn by Coil.
    implementation(libs.coil.compose)
    implementation(libs.coil.svg)
    // android.icu (SessionContextText's compact window) in the ported SessionSheetTests line.
    testImplementation(libs.robolectric)
}

// The terminal's xterm.js (MIT) comes from its webjar, unpacked into generated assets: nothing is
// vendored and nothing loads at run time.
val xtermWebjar: Configuration by configurations.creating {
    isCanBeConsumed = false
    isTransitive = false
}

dependencies {
    xtermWebjar(libs.xterm.webjar)
}

abstract class UnpackXterm : DefaultTask() {
    @get:InputFiles
    @get:PathSensitive(PathSensitivity.NONE)
    abstract val webjar: ConfigurableFileCollection

    @get:OutputDirectory
    abstract val outputDir: DirectoryProperty

    @get:Inject
    abstract val files: FileSystemOperations

    @get:Inject
    abstract val archives: ArchiveOperations

    @TaskAction
    fun unpack() {
        val jars = webjar.files
        files.sync {
            for (jar in jars) {
                from(archives.zipTree(jar)) {
                    include("META-INF/resources/webjars/xterm__xterm/*/lib/xterm.js")
                    include("META-INF/resources/webjars/xterm__xterm/*/css/xterm.css")
                    include("META-INF/resources/webjars/xterm__xterm/*/LICENSE")
                    eachFile {
                        relativePath = if (name == "LICENSE") {
                            RelativePath(true, "licenses", "xterm-LICENSE.txt")
                        } else {
                            RelativePath(true, "terminal", name)
                        }
                    }
                }
            }
            into(outputDir)
            includeEmptyDirs = false
        }
    }
}

val unpackXterm = tasks.register<UnpackXterm>("unpackXterm") {
    webjar.from(xtermWebjar)
    outputDir.set(layout.buildDirectory.dir("generated/xterm"))
}

androidComponents {
    onVariants { variant ->
        variant.sources.assets?.addGeneratedSourceDirectory(unpackXterm, UnpackXterm::outputDir)
    }
}
