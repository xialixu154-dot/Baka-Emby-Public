# ANVIL 离线导出（实验功能）

在 Baka Emby 0.2.0+12 的 research/anvil-offline 上开发。默认构建隐藏入口。实验构建通过 `--dart-define=BAKA_ANVIL=true` 开启。签名、包名和发布流程沿用原工程。真机状态见 [测量记录](results.md)。

## 数据如何流动

1. 沿用完整性校验和本机 HLS 整理。试验路径接受 1920×1080、无 B 帧的 H.264、BT.709 限幅逐行 SDR、方形像素、无旋转和起点偏移，支持原有 23.976、24、29.97、30 fps CFR。解码时再次检查每帧时间戳。已移除十秒和 300 帧上限。
2. 后台线程中的独立 FFmpeg 解码器提取运动矢量。CPU 展开、降采样，Vulkan 做中值滤波、高斯平滑、双向变形和 YUV 合成。默认不需要 QAIRT。具备匹配模型和运行库时可在变形和合成之间执行 HTP 残差推理。每对原帧计算一张中间帧，不补造末帧。N 帧输入产生 2N−1 帧，视频轨按固定帧率计算会比输入短一个输出帧。原有封装时长校验容差为 60 ms。
3. 单生产者和单消费者通过三个 I420 槽位传输数据。每槽 3,110,400 字节，固定分配 9,331,200 字节。消费者回调返回前生产者不能覆盖该槽位。队满阻塞，编码异常或取消时唤醒并回收线程。这个数字只表示帧队列，解码器、Vulkan 工作区、MediaCodec 和可选 HTP 有各自的开销。
4. Android 消费线程通过 JNI 直接缓冲区和 MediaCodec 可写 Image 按平面行距、像素间距复制，支持平面及半平面布局。按目标帧率的有理数生成微秒 PTS，限制硬件 AVC 编码器，不接受软件编码器冒充。禁止 B 帧，核对输出 PTS、帧数和 EOS。单独的 MediaMuxer 写压缩视频 MP4。FFmpegKit 按源轨道顺序复制压缩视频、原音轨、字幕和附件，保留章节及元数据，封装为 MKV。清理临时 MP4 后执行成品核验，最后调用原 publish48。
5. 不将未压缩视频写入文件。临时空间仍随压缩视频大小增长。封装时 MP4 和 MKV 短暂共存，MediaStore 发布时临时 MKV 和目标副本短暂共存。空间预检依据目标码率、时长和源文件大小估算。未包含另行整理 HLS 所需的空间。设备或片源不支持、GPU 或编码出错、成品核验未通过时，从原片重跑原快速 CPU 运动补偿。取消不重试。只发布核验通过的一份成品。

## 芯片、模型和授权

| Android SOC_MODEL | 可选 HTP 构建 | 无匹配上下文 |
| --- | --- | --- |
| SM8650（8 Gen 3） | 75，读取 anvil/v75 | Vulkan |
| SM8750（8 Elite） | 79，读取 anvil/v79 | Vulkan |
| 其他或未知 | 不加载 HTP | Vulkan，不支持则回退 CPU |

- [上游滤镜](https://github.com/NihilDigit/mpv-android-anvil/tree/1efc82739f6f7034cd63e7ee8b3ec5431df27467) 和 Vulkan 着色器按 MIT 发布。prepare.py 从固定 Git 对象读取滤镜和 SPIR-V 头并检查源文件哈希。原 V75 上下文 SHA-256 为 `86b6557a03ca751b3a21176d2905dee24c1bcbd8b3d052c6f984608ce08ea491`，V79 构建拒绝该文件。
- [作者模型卡和权重](https://huggingface.co/NihilDigit/anvil/tree/fa97e30f6aabe897bd4f6f82d971ad607f5d61fa) 标注 MIT，含 ANVIL-S 和 ANVIL-M 的 ONNX。实际验证 ANVIL-S 文件 `onnx/D_unet_v3bs_nomv_1080p.onnx`，SHA-256 为 `65e871aed25b331e3a3747cf9019942121a94af71997476f5804a24b768cd0d8`。仅检验过浮点图。没有把它当作 HTP context 使用。
- [ExecuTorch 芯片表](https://github.com/pytorch/executorch/blob/main/backends/qualcomm/serialization/qc_schema.py) 列出 SM8750 对应 SoC ID 69、V79。转换脚本参考[作者的 QAIRT 流程](https://github.com/NihilDigit/anvil/blob/f701fd9b01b9fbb20822637b5d82cac626079e5f/scripts/bench_htp_latency.py)，保留 [MIT 声明](LICENSE-ANVIL)。编译脚本仅纳入指定架构的 Stub、Skel 和上下文。运行时选择匹配的 QNN API provider，检查单图、单输入输出、NHWC 1080×1920、6/3 通道、无符号 8 位定点及量化参数。缺少资源或初始化失败时记录日志并走 Vulkan。运行中 graphExecute 失败会终止该次试验，防止部分帧偷偷切换算法。
- 参考模型的 MIT 标注不能替代 Qualcomm 对 SDK、Stub、Skel 的授权。未核实其再分发许可，未提交权重、SDK、运行库或转换产物。分发前还须核对原 V75 上下文的使用范围以及 FFmpeg 静态链接和应用许可要求。

## 复现主机验证

在工程根目录执行。系统需安装 Flutter、Python 3、C 编译器、FFmpeg 7.1.5 开发库、Vulkan 开发库、ICD 和 pkg-config。ANVIL_SRC 是包含上述固定提交的 mpv-android-anvil 本地仓库绝对路径。

```sh
flutter pub get --enforce-lockfile
flutter test --no-pub test/services/{anvil,anvil_flow,frame_export}_test.dart
tools/anvil/host.sh 10 120
```

host.sh 先做队列压力测试。主机将相同队列的帧通过管道交给 libx264，逐帧比较中间帧与两个邻帧，复用 Dart 封装参数，解码成品检查全部 PTS 和音频采样，核对音频与字幕包哈希。主机独立 JNI 测试使用 `tools/anvil/jni_smoke.sh`，需要 kotlinc、Java、JNI_HEADERS 和 KOTLIN_STDLIB，验证真实回调桥、平面拷贝、取消与异常。测试中的 JVM 消费者不调用 Android MediaCodec。

## ARM64 构建和真机检查

设置 ANDROID_NDK_HOME 为 NDK 28.2.13676358，FFMPEG_SRC 为干净的 FFmpeg n7.1.5 源码目录，BAKA_ANVIL_DIR 为仓库外尚不存在的绝对路径。ANVIL_SRC 同上。默认 `BAKA_HTP=none tools/anvil/build-arm64.sh` 不需要 QAIRT。保留 BAKA_ANVIL_DIR 环境变量，按项目原签名流程构建 ARM64 并开启上述 Dart 开关。普通构建取消该目录变量。

可选 HTP 需要合法取得的 QAIRT 2.42.0.251225。仅在原 V75 二进制使用许可允许时选择 BAKA_HTP=75。V79 需先准备校准清单，每行一个由实际内容预对齐产生的六通道 NCHW float32 样本路径，勿用随机测试数据代替。下面的转换命令尚未在 SDK 环境验证。

```sh
python3 tools/anvil/verify_model.py "$ONNX"
python3 tools/anvil/convert_v79.py "$ONNX" "$CALIBRATION_LIST" "$ANVIL_V79_DIR"
BAKA_HTP=79 tools/anvil/build-arm64.sh
```

verify_model.py 需要 onnx、onnxruntime 和 numpy。转换和构建均需导出 QAIRT_SDK_ROOT，V79 构建还需导出 ANVIL_V79_DIR。转换后核查张量布局、校准质量、目标架构和实际运行结果，不能仅凭生成文件判定成功。

连接目标设备，执行 `tools/anvil/device.sh`，从导出前开始记录温度和热状态。电池温度不能替代芯片温度。核对 BakaAnvil 的 backend、codec、frames、queuePeak、maxPtsErrorUs、htpUs、thermalStart/End 和 FrameExport 的压缩文件大小、封装与发布日志。只有 backend 为 Vulkan+HTP、htpUs 大于零、没有 CPU 重试且最终成品通过核验时才记录为 NPU 路径通过。

## Android GPU-only试验构建

Baka Emby 0.2.1+13（release/android-anvil-13）不打包含 QNN 的运行库或 DSP 模型。仅 Android 12+ ARM64 真正物理 GPU 及硬件 AVC 编码，默认仍用原快速 CPU。新增逐秒显示已提交编码帧数估算进度；不合规片源或失败回退 CPU。源代码与构建流程在 https://github.com/xialixu154-dot/Baka-Emby/tree/release/android-anvil-13 ，应用 GNU GPL v3；上游依赖和许可见本说明及 assets/anvil。
