pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        // 默认走官方仓库（GitHub Actions 上必须这样，阿里云镜像对境外/CI 会 502）。
        // 国内网络慢的时候，在 local.properties 里加 pnote.maven.mirror=aliyun，
        // 就会把阿里云镜像放到最前面；没有这一行就完全不加镜像。
        val mirror =
            run {
                val properties = java.util.Properties()
                val f = file("local.properties")
                if (f.exists()) f.inputStream().use { properties.load(it) }
                properties.getProperty("pnote.maven.mirror") ?: System.getenv("PNOTE_MAVEN_MIRROR")
            }
        if (mirror == "aliyun") {
            maven { url = uri("https://maven.aliyun.com/repository/google") }
            maven { url = uri("https://maven.aliyun.com/repository/public") }
            maven { url = uri("https://maven.aliyun.com/repository/gradle-plugin") }
        }
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "9.3.1" apply false
    id("org.jetbrains.kotlin.android") version "2.4.20" apply false
}

include(":app")
