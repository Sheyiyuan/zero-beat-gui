# v0.1.3 测试版（仅 Android）

本版启用了长期固定的 Android Release 签名密钥，并包含 `v0.1.2` 的网易云 WeAPI v6 歌单修复。

## 安装与升级说明

- **本版切换为长期固定签名**：从 `v0.1.2` 或更早测试版升级前，请先执行一次 Git 同步或备份本机数据，再卸载旧版并安装本版。**从 `v0.1.3` 起，后续本机与 GitHub Actions 构建的 Release APK 将共享同一固定签名，支持直接覆盖升级不再丢数据。**
- `zero-beat-gui-0.1.3-android-arm64-release.apk`：使用固定签名，推荐日常使用。
- `zero-beat-gui-0.1.3-android-arm64-debug.apk`：调试构建包。
- 支持 `arm64-v8a`，最低 Android 7.0（API 24）。
