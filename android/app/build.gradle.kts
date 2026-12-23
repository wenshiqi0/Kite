import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import javax.inject.Inject
import java.util.Properties

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
}

// One set of sRGB role values for all native clients. No runtime file access.
val clientColors = groovy.json.JsonSlurper().parseText(
    providers.fileContents(rootProject.layout.projectDirectory.file("../kite.colors.json")).asText.get(),
) as Map<*, *>

val minSdkVersion = 26
val appVersion = Properties().apply {
    rootProject.file("version.properties").inputStream().use(::load)
}
val rustAbis = providers.gradleProperty("kite.rustAbis")
    .map { it.split(',').map(String::trim) }
val previewVersionSuffix = providers.gradleProperty("kite.previewVersionSuffix")
    .orElse("-preview")

android {
    namespace = "io.github.wenshiqi0.kite"
    compileSdk {
        version = release(37)
    }
    ndkVersion = "30.0.16248370"

    defaultConfig {
        applicationId = "io.github.wenshiqi0.kite"
        for ((role, color) in clientColors) {
            require(role is String && role.matches(Regex("[A-Z][A-Za-z]+")))
            require(color is String && color.matches(Regex("#[0-9a-fA-F]{6}"))) { "Invalid sRGB color for $role" }
            val key = role.replace(Regex("([a-z])([A-Z])"), "$1_$2")
            buildConfigField("int", "COLOR_${key.uppercase()}", "0xFF${color.drop(1)}")
            if (role in setOf("Background", "Surface", "Link")) {
                resValue("color", "kite_${key.lowercase()}", color)
            }
        }
        minSdk {
            version = release(minSdkVersion)
        }
        targetSdk {
            version = release(36)
        }
        versionCode = appVersion.getProperty("versionCode").toInt()
        versionName = appVersion.getProperty("versionName")
        // Firebase's Android client configuration is public. Service-account keys never enter this build.
        val firebaseConfig=providers.environmentVariable("KITE_FIREBASE_CONFIG_JSON").orNull
        if(!firebaseConfig.isNullOrBlank()) {
            val config=groovy.json.JsonSlurper().parseText(firebaseConfig) as Map<*,*>
            val project=config["project_info"] as Map<*,*>
            val client=(config["client"] as List<*>).map{it as Map<*,*>}.single {
                ((it["client_info"] as Map<*,*>)["android_client_info"] as Map<*,*>)["package_name"]=="io.github.wenshiqi0.kite"
            }
            resValue("string","google_app_id",(client["client_info"] as Map<*,*>)["mobilesdk_app_id"].toString())
            resValue("string","gcm_defaultSenderId",project["project_number"].toString())
            resValue("string","project_id",project["project_id"].toString())
            resValue("string","google_api_key",((client["api_key"] as List<*>).first() as Map<*,*>)["current_key"].toString())
        }
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        ndk {
            abiFilters += rustAbis.get()
        }
    }

    buildTypes {
        // Side-by-side installable preview app with its own package ID, launcher label, and data sandbox.
        create("preview") {
            initWith(getByName("release"))
            applicationIdSuffix = ".preview"
            versionNameSuffix = previewVersionSuffix.get()
            signingConfig = signingConfigs.getByName("debug")
            matchingFallbacks += listOf("release", "debug")
        }
    }

    buildFeatures {
        compose = true
        buildConfig = true
        resValues = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

kotlin {
    compilerOptions {
        jvmTarget = JvmTarget.JVM_17
    }
}

dependencies {
    testImplementation(libs.junit)
    androidTestImplementation(libs.junit)
    androidTestImplementation(libs.androidx.test.runner)
    implementation(libs.firebase.messaging)
    implementation(libs.play.services.base)
    implementation(libs.androidx.fragment)
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.material3)
    implementation(libs.kotlinx.coroutines.android)
    implementation(libs.markwon.core)
    implementation(libs.markwon.tables)
    implementation(libs.markwon.strikethrough)
    implementation(libs.markwon.tasklist)
    // The AAR carries JNA's native dispatch library for each Android ABI.
    implementation(libs.jna) { artifact { type = "aar" } }
}

// --- Rust core -------------------------------------------------------------
// cargo-ndk builds kite-ffi into libkite_ffi.so per ABI, then uniffi-bindgen
// reads that library and generates the Kotlin bindings.

/** Builds the Rust core with cargo-ndk. Cargo tracks its own inputs, so this always runs. */
abstract class CargoNdkBuild : DefaultTask() {
    @get:Inject abstract val execOperations: ExecOperations
    @get:Input abstract val cargo: Property<String>
    @get:Input abstract val abis: ListProperty<String>
    @get:Input abstract val platform: Property<Int>
    @get:Internal abstract val workspaceDir: DirectoryProperty
    @get:Internal abstract val ndkDir: DirectoryProperty
    @get:OutputDirectory abstract val outputDir: DirectoryProperty

    init {
        outputs.upToDateWhen { false }
    }

    @TaskAction
    fun build() {
        val args = buildList {
            add(cargo.get())
            add("ndk")
            abis.get().forEach { add("-t"); add(it) }
            addAll(listOf("--platform", platform.get().toString()))
            addAll(listOf("-o", outputDir.get().asFile.path))
            addAll(listOf("build", "--release", "-p", "kite-ffi"))
        }
        execOperations.exec {
            workingDir(workspaceDir.get().asFile)
            environment("ANDROID_NDK_HOME", ndkDir.get().asFile.path)
            commandLine(args)
        }
    }
}

/** Generates Kotlin bindings from the built library's UniFFI metadata. */
abstract class UniffiBindgen : DefaultTask() {
    @get:Inject abstract val execOperations: ExecOperations
    @get:Input abstract val cargo: Property<String>
    @get:Internal abstract val workspaceDir: DirectoryProperty
    @get:InputDirectory abstract val libraryDir: DirectoryProperty
    @get:Input abstract val abi: Property<String>
    @get:OutputDirectory abstract val outputDir: DirectoryProperty

    @TaskAction
    fun generate() {
        val library = libraryDir.file(abi.get() + "/libkite_ffi.so").get().asFile
        check(library.isFile) { "Missing Rust library for " + abi.get() }
        val out = outputDir.get().asFile
        out.deleteRecursively()
        execOperations.exec {
            workingDir(workspaceDir.get().asFile)
            commandLine(
                cargo.get(), "run", "--quiet", "-p", "uniffi-bindgen", "--",
                "generate", "--library", library.path,
                "--language", "kotlin", "--no-format", "--out-dir", out.path,
            )
        }
    }
}

val cargoPath = providers.environmentVariable("CARGO")
    .orElse(providers.systemProperty("user.home").map { "$it/.cargo/bin/cargo" })
val rustWorkspaceDir = rootProject.layout.projectDirectory.dir("..")

val cargoNdkBuild = tasks.register<CargoNdkBuild>("cargoNdkBuild") {
    cargo.set(cargoPath)
    abis.set(rustAbis)
    platform.set(minSdkVersion)
    workspaceDir.set(rustWorkspaceDir)
    ndkDir.set(androidComponents.sdkComponents.ndkDirectory)
    outputDir.set(layout.buildDirectory.dir("rust/jniLibs"))
}

val uniffiBindgen = tasks.register<UniffiBindgen>("uniffiBindgen") {
    cargo.set(cargoPath)
    workspaceDir.set(rustWorkspaceDir)
    libraryDir.set(cargoNdkBuild.flatMap { it.outputDir })
    abi.set(rustAbis.map { it.first() })
    outputDir.set(layout.buildDirectory.dir("generated/uniffi/kotlin"))
}

androidComponents {
    // AGP 9 enables host unit tests only for the tested build type by default.
    for (buildType in listOf("release", "preview")) {
        beforeVariants(selector().withBuildType(buildType)) { variant ->
            val tests = variant.hostTests.values.filter { test -> test.type == com.android.build.api.variant.HostTestBuilder.UNIT_TEST_TYPE }
            check(tests.isNotEmpty()) { "$buildType unit test builder is not registered" }
            tests.forEach { test -> test.enable = true }
        }
    }

    onVariants { variant ->
        variant.signingConfig?.apply {
            enableV1Signing.set(true)
            enableV2Signing.set(true)
            enableV3Signing.set(true)
            enableV4Signing.set(false)
        }
        variant.sources.jniLibs?.addGeneratedSourceDirectory(cargoNdkBuild, CargoNdkBuild::outputDir)
        variant.sources.kotlin?.addGeneratedSourceDirectory(uniffiBindgen, UniffiBindgen::outputDir)
    }
}
