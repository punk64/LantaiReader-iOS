# 兰台阅读 · iOS 端

iOS 原生客户端（`SwiftUI` + `UIKit` + `WKWebView`，支持 iOS 17.0 及以上，适配 iPhone 与 iPad），面向 [Lantai](https://github.com/punk64/Lantai) 自托管服务端，功能与界面对齐 [LantaiReader-hmos](https://github.com/punk64/LantaiReader-hmos) 和 [LantaiReader-Android](https://github.com/punk64/LantaiReader-Android)。

## 目录结构

```text
.
├── App/
│   ├── LantaiApp.swift          # 应用入口、会话恢复与登录流程
│   ├── Views/                   # 首页、书库、详情、合集/书单、标注、统计、服务器、存储与偏好
│   ├── Reader/                  # 文字/漫画/本机阅读器、工具栏、引导、选区菜单与朗读浮层
│   └── Resources/               # 简体中文/英文/日文本地化资源与第三方开源声明
├── Core/
│   ├── Network/                 # 会话认证、多服档案、书库接口、合集/书单与离线测试夹具协议
│   ├── Reader/                  # 章节窗口、文本/漫画排版、目录分页、引导状态机、朗读与 Web 桥接
│   ├── Local/                   # 本机书库索引、文档解析及 libarchive 流式解包封装
│   ├── Storage/                 # SQLite 持久化、进度与冲突裁决、批注、阅读时长同步与下载队列
│   └── Support/                 # 多语言文案与偏好存储辅助
├── Config/
│   └── Info.plist               # 应用配置与权限说明
├── Dependencies/
│   ├── CArchive/                # libarchive C 模块桥接定义
│   ├── prepare.sh               # 拉取并校验依赖源码、编译静态库并生成测试样本
│   ├── build.sh                 # 面向 macOS / iOS / 模拟器编译 libarchive 与 liblzma
│   ├── fixtures.py              # 压缩包回归测试样本生成脚本
│   └── SHA256SUMS               # 依赖源码校验和
├── Tests/                       # SwiftPM / XCTest 单元测试
├── UITests/                     # XCUITest 界面自动化测试
├── Lantai.xcodeproj/            # Xcode 16 工程与共享 Scheme
└── Package.swift                # LantaiCore SwiftPM 包描述
```

## 主要能力

| 模块 | 说明 |
| --- | --- |
| 登录与多服 | Cookie 会话持久化、Keychain 存储、多服务器档案管理、局域网 HTTPS 服务发现与测试连接 |
| 首页与书库 | 首页续读/待读/最近在读与添加、7 维筛选、来源/格式/排序切换、系列/网格/列表视图、书籍与系列详情、合集与书单 |
| 文字阅读 | EPUB 与 TXT 阅读（`WKWebView` + `lantai-reader://` 自定义协议）、目录搜索与跳章、排版主题、选区标注与书签 |
| 漫画与 PDF | 单页/双页/连续滚动/滑动分页、双指缩放、裁白边与校色、进度滑块与书签；支持远程页图与本机 PDF |
| 本机库与压缩包 | 文件与目录导入、EPUB/TXT/PDF/ZIP/CBZ/RAR/CBR/7Z/CB7 解析（静态链接 `libarchive` 与 `liblzma`） |
| 离线缓存与统计 | 下载队列管理、离线阅读、进度冲突保护与待同步队列、阅读时长上报与趋势统计、隐身阅读隔离 |
| 朗读与本地化 | `AVSpeechSynthesizer` 朗读控制条与设置弹窗、睡眠定时与音频会话；支持简体中文、英文、日文三语切换 |

## 环境要求

- macOS 与 Xcode 16 或更高版本（iOS 17.0+ SDK）
- `cmake`（用于构建静态依赖）
- Python 3（用于生成压缩包测试样本）

## 构建与测试

1. 准备 `libarchive` / `liblzma` 静态依赖与测试样本（产物位于 `.build/archive/`，已忽略入库）：

   ```bash
   bash Dependencies/prepare.sh
   ```

2. 运行核心单元测试（SwiftPM）：

   ```bash
   swift test --disable-automatic-resolution -j 2
   ```

3. 使用 Xcode 构建并运行模拟器应用或 UI 测试：

   打开 `Lantai.xcodeproj`，选择 `Lantai` Scheme 与目标设备或模拟器；或通过命令行执行：

   ```bash
   xcodebuild -project Lantai.xcodeproj -scheme Lantai \
     -destination "platform=iOS Simulator,name=iPhone 16" \
     -derivedDataPath .build/dd build-for-testing
   ```

   真机构建前请在 Xcode 中配置自己的 Bundle Identifier 与 Signing Team。

## 第三方开源声明

本机压缩包解析静态链接了 `libarchive` 与 `XZ Utils`（`liblzma`），完整许可与版权声明见 [App/Resources/ArchiveNotices.txt](App/Resources/ArchiveNotices.txt)。

## 相关仓库

- 服务端：[punk64/Lantai](https://github.com/punk64/Lantai)
- 鸿蒙端：[punk64/LantaiReader-hmos](https://github.com/punk64/LantaiReader-hmos)
- 安卓端：[punk64/LantaiReader-Android](https://github.com/punk64/LantaiReader-Android)
