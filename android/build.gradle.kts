allprojects {
    repositories {
        // 同 settings.gradle.kts：默认官方仓库，local.properties 里写
        // pnote.maven.mirror=aliyun 才启用国内镜像（CI 上不要开）。
        val mirror =
            run {
                val properties = java.util.Properties()
                val f = rootProject.file("local.properties")
                if (f.exists()) f.inputStream().use { properties.load(it) }
                properties.getProperty("pnote.maven.mirror") ?: System.getenv("PNOTE_MAVEN_MIRROR")
            }
        if (mirror == "aliyun") {
            maven { url = uri("https://maven.aliyun.com/repository/google") }
            maven { url = uri("https://maven.aliyun.com/repository/public") }
        }
        google()
        mavenCentral()
    }
}

// 1.64：appflowy_editor 带进来的一些 Android 插件（keyboard_height_plugin 等）
// 仍把 compileSdk 写死在 31/34，而项目其他依赖要求 36，Gradle 会在
// checkReleaseAarMetadata 阶段直接失败。这里在库模块应用 Android 插件时，
// 用反射把 compileSdk 统一抬到 36（只影响构建参数，不改插件源码）。
subprojects {
    plugins.withId("com.android.library") {
        afterEvaluate {
            val ext = extensions.findByName("android") ?: return@afterEvaluate
            val candidates = listOf("setCompileSdk", "setCompileSdkVersion", "compileSdkVersion")
            val intTypes = listOf(Int::class.javaPrimitiveType, Integer::class.java)
            for (name in candidates) {
                for (t in intTypes) {
                    val m = ext.javaClass.methods.firstOrNull {
                        it.name == name && it.parameterTypes.size == 1 && it.parameterTypes[0] == t
                    }
                    if (m != null) {
                        runCatching { m.invoke(ext, 36) }
                        return@afterEvaluate
                    }
                }
            }
        }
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

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
