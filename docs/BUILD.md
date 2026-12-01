# 构建脚本（Windows）

这些 `.bat` 只是双击即用的包装，实际命令见 [README](../README.md)。它们会优先读环境变量，没设时用常见默认值；找不到工具会明确报错，不会静默失败。

| 脚本 | 作用 |
|---|---|
| `run-windows.bat` | 编译（若需要）并启动 Windows 版 |
| `build-windows.bat` | `flutter pub get` + `flutter build windows --release` |
| `build-android.bat` | `flutter pub get` + `flutter build apk --release --target-platform android-arm64` |
| `install-android.bat` | 把 arm64 APK 装到已连接的手机 |
| `pack-release.bat` | 把正式版目录打包成「归档副本」并校验（见 `tool/pack_archive.py`） |

可选环境变量：

| 变量 | 默认 | 说明 |
|---|---|---|
| `FLUTTER_HOME` | 无（Flutter 需已在 PATH） | Flutter SDK 根目录 |
| `ANDROID_HOME` | `%LOCALAPPDATA%\Android\Sdk` | Android SDK |
| `JAVA_HOME` | 自动探测 | JDK 17 |
| `GRADLE_USER_HOME` | `%USERPROFILE%\.gradle` | Gradle 缓存（可放别的盘） |
| `FLUTTER_STORAGE_BASE_URL` / `PUB_HOSTED_URL` | 官方源 | 国内可设为 `https://storage.flutter-io.cn` / `https://pub.flutter-io.cn` |

`pack_archive.py` 需要 Python 3.7+，`pack-release.bat` 会依次尝试 `py -3`、`python`。

```bat
set FLUTTER_HOME=E:\flutter
set ANDROID_HOME=E:\Android\Sdk
build-android.bat
```

## 本机专属的 Gradle 开关

`android/gradle.properties` 是提交进仓库的，所有人（包括 GitHub Actions 的 Linux
构建）共用，**不要往里写本机路径**。确实需要在某台机器上覆盖 Gradle 属性时，写到
`GRADLE_USER_HOME/gradle.properties`（默认 `%USERPROFILE%\.gradle\gradle.properties`），
那里不进 git。例如 Windows 上 aapt2 落在低完整性目录、构建报
`Custom AAPT2 location does not point to an AAPT2 executable` 时：

```properties
android.aapt2FromMavenOverride=C:/AndroidSdk/build-tools/36.0.0/aapt2.exe
```

> 1.66.0 之前这行误留在仓库里，导致 GitHub Actions 的 Linux 构建直接失败；
> 现在仓库版本只有注释，实际覆盖放本机 Gradle 家目录。

