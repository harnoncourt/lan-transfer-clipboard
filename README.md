# LAN Transfer Clipboard

LAN Transfer Clipboard 是一个面向 macOS、Windows、Android、iOS 的局域网文件与剪贴板传输应用。项目采用 Flutter 构建统一客户端，当前 MVP 使用 UDP 广播发现局域网设备，并通过本机 HTTP 服务传输剪贴板文本和文件。

## 开源状态

本项目以 MIT License 开源，欢迎 issue、讨论和 pull request。

- 许可证：[MIT](LICENSE)
- 贡献指南：[CONTRIBUTING.md](CONTRIBUTING.md)
- 行为准则：[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)
- 安全报告：[SECURITY.md](SECURITY.md)
- 最新发布：[GitHub Releases](https://github.com/harnoncourt/lan-transfer-clipboard/releases)

## 当前状态

当前仓库已经包含 Flutter 应用代码、核心传输服务和完整项目文档。开发环境状态如下：

- Flutter 3.44.1 已安装。
- Dart 3.12.1 已安装。
- Android toolchain 已配置，Android licenses 已接受。
- CocoaPods 1.16.2 已安装。
- Xcode 26.5 已安装并被系统选中。
- iOS Simulator runtime（iOS 26.5）已安装，iPhone/iPad 模拟器可用。
- iOS 平台工程已生成；真机安装需要自行配置签名，运行表现仍应在目标设备上验证。

## 已实现能力

- 启动本机局域网传输服务。
- 每 3 秒通过 UDP limited broadcast 和本机网段 directed broadcast 发送设备心跳（iOS 上仅使用网段 directed broadcast）。
- 自动发现同一局域网内其他在线设备。
- 向选中设备发送剪贴板文本。
- 选择本地文件并发送给选中设备。
- 文件和剪贴板均需接收方逐次确认，60 秒不操作即拒绝。协议 v2 要求双方升级，不回退到旧版直传。
- 单文件上限 2 GiB、剪贴板 JSON 上限 1 MiB；接收文件预留 512 MiB 可用空间，Android 额外考虑临时副本。
- 接收和打开常见可执行文件时提示风险。
- 将收到的文件保存到平台接收目录；Android 保存到系统下载目录 `Download/LAN Transfer`。
- 接收同名文件时不会覆盖旧文件，会自动追加 `(1)`、`(2)` 后缀。
- 在界面中展示在线设备、发送状态和接收记录。
- 接收记录会持久化保存，应用重新打开后收件箱仍显示历史内容。
- 收件箱默认显示最近 20 条，历史较多时可以通过“显示更多”继续展开。
- macOS 收件箱支持 Finder 显示文件；Windows 收件箱支持资源管理器显示文件。
- Android 收件箱支持直接打开收到的文件，桌面专用的文件夹/定位动作会自动隐藏。
- 顶部在线数直接监听发现服务，和设备清单使用同一份在线设备数据。

## 技术栈

- Flutter：跨平台 UI 和应用壳。
- Dart `dart:io`：UDP、HTTP server、HTTP client、文件读写。
- `file_selector`：跨平台选择文件。
- `path_provider`：获取平台应用目录。
- `crypto`：生成稳定设备标识。
- HTTP 发送使用连接超时和请求级超时，避免远端无响应时长期挂起。

## 快速开始

```bash
cd /Users/huangxin/ai/codex/lan-transfer-clipboard
flutter pub get
flutter test
```

Windows 包可以通过 GitHub Actions 云端打包，不需要本地 Windows。见 [Windows 开发与打包](docs/windows.md)。

Windows 云端打包 workflow 已验证通过，产物可在 GitHub Actions 的 `Build Windows` run 中下载：

[Build Windows](https://github.com/harnoncourt/lan-transfer-clipboard/actions/workflows/build-windows.yml)

已发布版本可从 GitHub Releases 下载：

[LAN Transfer releases](https://github.com/harnoncourt/lan-transfer-clipboard/releases)

本地构建产物默认放在：

```text
dist/
```

如果需要生成完整平台目录：

```bash
flutter create --platforms=macos,windows,android,ios .
flutter pub get
```

运行桌面端：

```bash
flutter run -d macos
```

当前机器已经安装完整 Xcode。若需要 iOS 模拟器，请在 Xcode 的 Platforms/Components 设置中下载 iOS Simulator runtime，或稍后重试 `xcodebuild -downloadPlatform iOS`。

## 文档索引

- [项目概览](docs/project-overview.md)
- [快速开始](docs/getting-started.md)
- [架构设计](docs/architecture.md)
- [协议规范](docs/protocol.md)
- [平台配置](docs/platform-setup.md)
- [Windows 开发与打包](docs/windows.md)
- [开发指南](docs/development.md)
- [测试指南](docs/testing.md)
- [安全模型](docs/security.md)
- [发布清单](docs/release-checklist.md)
- [路线图](docs/roadmap.md)
- [故障排查](docs/troubleshooting.md)

## 重要限制

当前版本是 MVP，不应直接作为生产级工具使用。主要限制包括：

- 传输内容尚未加密。
- 尚未实现设备配对和信任管理。
- 接收提示中的设备名未经验证；请与发送方核对，只在可信局域网使用。
- 移动端后台传输能力尚未实现。
- UDP 广播在部分网络、iOS 环境或隔离 Wi-Fi 下可能不可用；Windows 还需要允许专用网络防火墙访问。

生产化前请优先完成 [安全模型](docs/security.md) 中的 P0/P1 项。

## 参与贡献

欢迎提交 bug report、feature request 和 pull request。提交 PR 前请至少运行：

```bash
flutter analyze
flutter test
```

如果变更影响协议、平台行为、安全模型或发布流程，请同步更新 `docs/` 中的对应文档。

安全问题请不要直接公开提交 issue，请参考 [SECURITY.md](SECURITY.md) 私下报告。

## License

MIT License. See [LICENSE](LICENSE).
