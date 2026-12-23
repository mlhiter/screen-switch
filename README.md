<p align="center">
  <img src="logo/app-icon.svg" alt="ScreenSwitch Logo" width="112" />
</p>

<h1 align="center">ScreenSwitch</h1>

<p align="center">
  轻量级原生 macOS 菜单栏工具（Swift / AppKit / CoreGraphics，<strong>零第三方依赖</strong>），专为双屏 Mac 使用 ToDesk 远程办公设计：远程连接时一键或自动将双屏镜像合并为逻辑单屏，断开后自动恢复原来的扩展双屏布局与旋转角度。
</p>

## 核心特性

1. **纯官方公开 CoreGraphics API（方案 A：镜像合并，零私有 API）**
   - **切单屏（远程模式）**：调用 `CGConfigureDisplayMirrorOfDisplay` 将副屏镜像到主屏，系统逻辑上变为单块横屏主桌面，所有窗口汇聚到主屏，ToDesk 仅看到一块清晰主屏。
   - **主屏分辨率保护**：切单屏前快照主屏 `CGDisplayMode`，镜像事务中显式锁定主屏原有分辨率与 HiDPI 缩放，并在切后做一次保护性校验，避免被竖屏副屏拖偏比例或清晰度。
   - **切双屏（办公模式）**：调用 `CGConfigureDisplayMirrorOfDisplay(..., kCGNullDirectDisplay)` 解除镜像，配合 `.forSession` 会话级配置与两阶段布局补偿，保留系统记录的副屏旋转角度（如 90° 竖屏）并精准恢复原有副屏排列坐标与分辨率。
   - **单显示器优雅降级**：若当前仅检测到 1 块在线显示器，自动跳过切换并在菜单中友好提示，不报错不崩溃。

2. **手动快捷切换 + ToDesk 受控端自动检测**
   - **菜单栏状态图标**：原生模板图标自动适配深浅色模式，一眼区分「扩展双屏」「镜像单屏」「单显示器」。
   - **一键操作**：点击菜单栏图标查看所有显示器拓扑、旋转角度、ToDesk 状态并切换模式；**按住 `⌥ Option` 点击菜单栏图标**可直接一键切换单屏/双屏。
   - **精准识别 ToDesk 被远程控制（不误伤主控他人）**：
     - 通过纯 Darwin 原生 API（`proc_listallpids` + `proc_pidpath` + `sysctl(KERN_PROCARGS2)`，零子进程开销）监测当前用户的 `ToDesk_Session` 辅助进程。
     - 仅当检测到由 `ToDesk_Session_Proxy` 拉起且带有 `--isVideoSession=true`（同时排除 `--isCameraSession=true`、`--isScreenWallSession=true`、`--isSharedWindowMode=true`、`--isGameCenterSession=true`）的受控端视频桌面会话时，判定为「正在被远程控制」。
     - 常驻进程 `ToDesk` / `ToDesk_Service` / `ToDesk_Session_Proxy`（空闲待机、文件传输或**本机主控其他电脑**）不会误触发切单屏。
   - **防抖与手动覆盖防打架**：
     - 进入防抖（1.5 秒）+ 断开防抖（默认 4 秒，可在菜单中调整为 2/4/8/12 秒），网络闪断重连不闪屏。
     - 仅当本次单屏是由自动检测触发时，远程结束后才会自动恢复双屏；如果用户在远程前已手动切单屏，或远程期间手动切回双屏，自动逻辑会自动让权，本轮会话不再与用户操作打架。

3. **实用与可靠性细节**
   - **开机自启**：优先使用 macOS 13+ 原生 `SMAppService.mainApp`，若本地签名受限则自动回退到 `~/Library/LaunchAgents/com.mlhiter.ScreenSwitch.plist`。
   - **动态拓扑同步**：监听 `CGDisplayRegisterReconfigurationCallback`、`NSApplication.didChangeScreenParametersNotification` 和 `NSWorkspace.didWakeNotification`，显示器拔插、休眠唤醒后自动刷新状态。
   - **安全保障**：所有显示配置均使用 `.forSession`，不篡改系统永久显示偏好；重启或注销必定自动回到系统原扩展配置。

## 下载安装

推荐直接从 [GitHub Releases](https://github.com/mlhiter/screen-switch/releases) 下载最新预编译通用版本（支持 Apple Silicon 与 Intel Mac）：

1. 下载 `ScreenSwitch-v1.0.0-macos-universal.zip` 并解压。
2. 将 `ScreenSwitch.app` 拖入 `/Applications` 目录。
3. 首次启动由于应用采用本地 ad-hoc 签名（未经过 Apple 公证），可在 Finder 中右键点击应用选择「打开」，或执行：
   ```bash
   xattr -dr com.apple.quarantine /Applications/ScreenSwitch.app
   ```

## 从源码构建与安装

环境要求：macOS 13.0+，已安装 Xcode Command Line Tools（`swift`、`iconutil`、`codesign`）。

```bash
# 1. 仅编译打包到 ./dist/ScreenSwitch.app
./scripts/build-app.sh

# 2. 编译打包并一键安装到 /Applications/ScreenSwitch.app
./scripts/build-app.sh --install

# 3. 编译、安装并立即启动
./scripts/build-app.sh --install --open

# 如需生成 Apple Silicon + Intel 通用二进制：
./scripts/build-app.sh --universal --install
```

## 只读诊断模式（安全排查，不修改屏幕）

可在终端直接运行二进制的 `--diagnose` 参数，只读查看本机显示器拓扑、分辨率、旋转角度与 ToDesk 进程判定结果：

```bash
./dist/ScreenSwitch.app/Contents/MacOS/ScreenSwitch --diagnose
```

## 运行单元测试

```bash
swift test
```

## 项目结构

```text
.
├── LICENSE
├── Package.swift
├── logo/                                     # 应用图标与菜单栏图标 SVG/PNG 资源
├── Sources/
│   ├── ScreenSwitchCore/
│   │   ├── DisplayModels.swift               # 显示器指纹、模式/布局快照与持久化存储
│   │   ├── CoreGraphicsDisplayBackend.swift  # 公开 CoreGraphics API 镜像切换与布局恢复
│   │   ├── ToDeskMonitor.swift               # Darwin 原生进程探测与受控端会话分类器
│   │   ├── SwitchCoordinator.swift           # 状态机（防抖、手动覆盖、边界处理）
│   │   └── LoginItemManager.swift            # SMAppService + LaunchAgent 开机自启
│   └── ScreenSwitchApp/
│       ├── main.swift                        # 菜单栏 App 入口、单实例保护与 --diagnose
│       ├── StatusBarIcon.swift               # 原生矢量菜单栏模板图标
│       └── StatusMenuController.swift        # 菜单栏交互、状态展示与日志诊断
├── Tests/
│   └── ScreenSwitchCoreTests/
│       ├── ToDeskClassifierTests.swift
│       ├── SwitchCoordinatorTests.swift
│       └── DisplaySnapshotStoreTests.swift
└── scripts/
    ├── build-app.sh                          # 一键编译、打包 .app、签名与安装脚本
    └── generate-icon.swift                   # 原生生成 AppIcon.icns 图标
```

## License

本项目基于 [MIT License](LICENSE) 开源。
