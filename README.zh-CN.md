# Phonto Native

[English](README.md) · **简体中文**

从本地视频中选取一段，做成 macOS 锁屏壁纸。先裁切片段、寻找循环点，再对比实际编码效果。导入后，在 **系统设置 → 壁纸 → Phonto** 中选中它，接下来由 Apple 原生航拍壁纸播放器负责播放，你可以退出 Phonto。

**[0.23.3（Build 73）](docs/CHANGELOG.md) 仅提供源码。** [构建与安装](docs/BUILDING.md) · [使用指南](docs/USAGE.md) · [工程设计](docs/ARCHITECTURE.md#engineering-highlights)

![Phonto 壁纸库中六张合成山水壁纸及各自的处理参数](docs/images/library.png)

*使用合成素材和示例数据展示实际应用界面。* [截图说明](docs/USAGE.md#about-the-screenshots)

## 制作壁纸

1. 打开 `Phonto.app` 并拖入本地视频。用 **裁切视频** 或 **精确时间** 设定选区，选择 0.25–2× 倍速。点击 **寻找循环候选**，预览首尾衔接后再决定是否采用。
2. 打开 **画质对比**，将实际编码的短片与原片或上次成片并排查看。支持的素材可选择 60、120 或 240 fps 插帧和 4K 超分辨率。HEVC 编码画质分四档，最高档仅适用于 4K 240 fps 输出。
3. 点击 **加入导入队列**。完成后，在系统设置中选择壁纸。原片始终只读，导入后即使移动原片，壁纸也能继续使用。

[自动切换](docs/USAGE.md#set-up-automatic-switching)支持浅色与深色模式切换、每日定时和太阳高度三类触发条件。每条规则对应一张已导入的壁纸。在已安装的应用中启用后，即使退出管理器，辅助程序也会继续运行。

| [视频编辑](docs/USAGE.md#import-a-video) | [画质对比](docs/USAGE.md#compare-output) | [自动切换](docs/USAGE.md#set-up-automatic-switching) |
| --- | --- | --- |
| ![剪辑与插帧设置](docs/images/editor.png) | ![分屏对比原片和编码样本](docs/images/compare.png) | ![太阳高度和定时切换规则](docs/images/switching.png) |

## 从源码构建

需要 Apple Silicon Mac、完整版 Xcode 和带 Cargo 的 Rust 工具链。按照[准备步骤](docs/BUILDING.md#before-you-start)检查环境后，在仓库根目录执行下面的命令。

```sh
./script/build_and_run.sh --release --build-only
```

这条命令仅在本机构建并验证 `dist/Phonto.app`，不会安装或启动应用。[安装](docs/BUILDING.md)时请保留同目录的 `dist/Phonto.app.manifest.json`。全新检出的源码默认使用 ad hoc 签名。仓库已包含离线构建所需的项目依赖。部分视频增强功能在使用时还需要单独获取 Apple 的模型。

部署目标为 macOS 26，尚未验证 macOS 26 和 Intel Mac 上的运行情况。系统壁纸目录格式可能随 macOS 更新而改变。若应用提示格式不兼容，请查看[兼容性与恢复说明](docs/USAGE.md#check-catalog-compatibility)。

## 与上游项目的区别

Phonto Native 由 [Frankw618](https://github.com/Frankw618) 独立维护。[原版 Phonto](docs/upstream/README.md#live-lockscreen-wallpapers-macos) 已实现 macOS 航拍壁纸目录注册、HEVC 转码和缩略图生成。

| 方面 | [museslabs/phonto 的 `18d583b` 版本](https://github.com/museslabs/phonto/tree/18d583b4d634e470f62948d156ade624ee39f743) | Phonto Native |
| --- | --- | --- |
| 产品范围 | 面向 macOS 和 Wayland 的 Rust 命令行工具，支持桌面持续播放 | 专注本地视频导入和壁纸管理的原生 macOS 应用 |
| 视频处理 | 将视频转换为锁屏壁纸格式 | 用 AVKit 编辑片段、对比编码效果、保存处理预设 |
| 壁纸管理 | 注册、命名和移除壁纸 | 管理多个版本、同步排序、撤销删除、从保护副本恢复缺失文件 |
| 壁纸选择 | 在系统设置中选择已导入的壁纸 | 保留手动选择，也可按外观、时间或天光规则自动切换 |

## 工作原理

```mermaid
flowchart TD
    A["SwiftUI 编辑器与 AVKit 预览"] -->|确认导入| B["Rust 与 VideoToolbox"]
    B --> C["校验视频和缩略图"]
    C --> D["提交文件和壁纸目录条目"]
    D --> E["系统设置中的 Phonto 分类"]
    E -->|用户选择| F["Apple 原生航拍壁纸播放器"]
    G["可选的自动切换辅助程序"] -->|Rust 选择已导入的壁纸| F
```

应用通过[带版本号的 JSON 协议](docs/PROTOCOL-AND-PERSISTENCE.md)与内嵌 Rust 后端通信。磁盘写入跟不上编码速度时，[有界队列](src/macos_live_lockscreen/writer.rs)会让编码端等待。如果导入中断，[恢复逻辑](src/macos_live_lockscreen/transaction/recovery.rs)会先检查文件和目录有无后续修改，再决定能否安全恢复。

## 测试与文档

`./script/check.sh --tests-only` 使用合成视频和隔离的壁纸目录运行源码检查。[测试范围](docs/DEVELOPMENT.md#4-test-and-acceptance-layers)包括实际挂载的 AVKit 视图和并发写入冲突。锁屏播放、解锁后的静帧、重复锁屏、睡眠唤醒和重启后的表现仍需在真机上直接观察。

[架构](docs/ARCHITECTURE.md) · [开发指南](docs/DEVELOPMENT.md) · [更新记录](docs/CHANGELOG.md) · [参与贡献](CONTRIBUTING.md) · [反馈问题](https://github.com/Frankw618/phonto-native/issues)

## 许可与致谢

项目采用 [GPL-3.0-or-later](LICENSE) 许可。[NOTICE](NOTICE) 记录原作者及后续修改，[上游资料](docs/upstream/ORIGIN.md)保留项目来源，[第三方许可](THIRD_PARTY_NOTICES.md)列出依赖项及其许可。应用内也可通过 **开源许可与致谢** 查看这些声明。独立维护不代表 Apple 或上游项目为本项目背书。
