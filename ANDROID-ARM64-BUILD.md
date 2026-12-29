# Baka Emby 0.1.5 · Android ARM64

包名 `ani.baka.emby`，versionName `0.1.5`，versionCode `6`。上游 AniBaka 5.3.0 基线和 GPL-3.0 许可证沿用原版。旧发行版 0.1.4 的打包说明记录了独立对齐和外部签名，源码不含私钥或本地配置。

## 原签名要求

只在保有 0.1.4 原签名密钥的受控本机发布。使用原密钥恢复不入库的 `android/key.properties`，属性为 `storeFile`、`storePassword`、`keyAlias`、`keyPassword`。路径相对于 `android/app` 或使用绝对路径。不要上传密钥、密码或该配置。缺少原签名时停止发布。Release 已移除 debug 回退。Gradle 的配置检查只能判断配置及文件是否存在，覆盖兼容性需再比对新旧签名证书。

## 固定构建环境

- Flutter 3.44.9，Dart 3.12.2，JDK 21，Gradle 8.14，Android Gradle Plugin 8.11.1，Kotlin 2.2.20。
- Android SDK 34–36，Build Tools 34.0.0 及 AGP 要求的 35 或更高版本，NDK 28.2.13676358，CMake 和 Ninja。项目 compileSdk 和 targetSdk 均为 36。
- `media_kit 1.2.6`，`media_kit_video 2.0.1` 使用 Git 固定修订 `598eb20bfd9efcd81aaa307ba96ef880361040aa`。Android 仍使用 `android/media_kit_libs_android_video/build.gradle` 中启用哈希检查的 [libmpv v1.1.11-vidzer.1](https://github.com/vidzer-app/libmpv-android-video-build)。

先在项目根目录执行 `flutter pub get --enforce-lockfile` 及 [针对性测试](SUBTITLE-SYNC-SMOKE.md)。本地的 `android/local.properties` 应包含正确的 sdk.dir、flutter.sdk、flutter.buildMode=release、flutter.versionName=0.1.5 和 flutter.versionCode=6。

## 单次构建与验包

原压缩包未包含 gradlew 和 wrapper JAR。以下沿用原项目 Gradle 初始化脚本，使用安装好的 Gradle 8.14。在原签名可用、测试通过后，从项目根目录执行一次。

```sh
(cd android && gradle --no-daemon --max-workers=1 \
  -Pkotlin.compiler.execution.strategy=in-process \
  -I ../tools/android-arm64-release.init.gradle :app:assembleRelease \
  -Psplit-per-abi=true -Pforce-version-code-ignoring-abi=true \
  -Ptarget-platform=android-arm64 -Ptarget=lib/main.dart)
```

将 Android Build Tools 加入 PATH。使用已发布的原版和生成的 ARM64 包进行只读检查。该脚本比较证书 SHA-256、包名、版本和原生库 ABI。

```sh
bash tools/verify_baka_upgrade.sh "$OLD_APK" "$NEW_APK"
```

通过后在测试机保留旧包数据执行 `adb install -r "$NEW_APK"`，检查已保存的登录、片库及播放。证书不符或无法验证时停止，保留原安装和数据。签名、编译、安装和真机播放需要分别记录。
