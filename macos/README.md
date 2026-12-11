# Codex Quota for macOS

macOS 菜单栏版读取本机 Codex 日志，显示今日和本月的输入、输出 token，以及最近记录的 Codex 额度。菜单支持手动刷新、打开 GitHub 版本页和退出。

安装 Xcode 命令行工具后，在仓库根目录运行 `bash macos/build.sh`。脚本为 Apple Silicon（arm64）和 Intel（x86_64）分别编译，将两种架构合并到同一个应用里，并生成 `dist/macos/Codex-Quota-macOS-universal.zip`。构建目标为 macOS 11 及以上。

在构建用的 Mac 上可以直接用 `open "dist/macos/Codex Quota.app"` 启动。菜单栏版使用临时签名，公开分发前仍需准备 Developer ID 签名和公证。这个版本通过菜单打开 GitHub 版本页查看更新。
