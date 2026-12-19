# Quota

Windows 透明桌面用量小组件。按前台软件自动识别显示：切到 Codex 显示 Codex 页（今日、本月输入和输出 token 与剩余额度），切到 Muse 显示 Muse 页（本周剩余额度、重置倒计时和额外 token 余额）；切到其他软件保持上次显示。

## 下载与安装

在 [Releases](https://github.com/Zzzzzzzzomom/gpt-quota/releases/latest) 下载 `GPT-quota-Setup.exe`，双击安装。安装到当前用户的 `%LOCALAPPDATA%\GPT quota`，无需管理员权限，可从开始菜单启动，在 Windows「已安装的应用」中卸载。也提供便携 ZIP，解压后运行 `GPT quota.exe`。

支持 Windows 10/11（.NET Framework 4.8 系统自带）。1.2.0 起为编译软件版，单个 exe 运行，不再依赖 PowerShell，安装目录里没有脚本文件；设置、用量缓存和 Muse 同步文件与旧版兼容，覆盖升级自动清理旧版遗留脚本。安装包尚未代码签名，Windows 可能显示发布者未知。

## 使用

首次打开会弹出使用说明窗口，关闭后不再弹出，托盘菜单「使用说明」可随时重新打开。拖动顶部标题移动小窗。右键系统托盘图标可以显示或隐藏小窗、切换识别方式（自动识别软件 / 手动显示 Codex / 手动显示 Muse，手动选定后锁定不再自动切换）、复制 Muse 同步指令、勾选「置顶显示」（始终在最前，选择会保存；置顶时小窗常显浅灰色背景、文字变深色，避免与下方窗口文字重叠看不清；取消置顶恢复透明）、检查更新或退出。双击托盘图标切换小窗显示。托盘图标也可能出现在任务栏的「隐藏的图标」菜单中。窗口背景透明、无边框、无任务栏按钮，其他软件可以覆盖它。启动时只打开小窗，不会自动打开 ChatGPT/Codex 应用。

启动时自动检查 GitHub 最新正式 Release，发现新版本后询问是否下载安装；确认后弹出进度窗口，分阶段显示下载百分比与大小、校验、安装和重启，失败会显示原因。便携版更新会转为当前用户安装版。通过右键菜单可手动检查更新。

统计读取 `%USERPROFILE%\.codex\sessions`，设置 `CODEX_HOME` 时使用其 `sessions` 子目录。日期以电脑本地时间为准，每分钟刷新。本月指自然月，输入包含日志提供的缓存输入。删除日志、更换电脑和云端任务会影响覆盖范围。ChatGPT 订阅额度通过底部官方页面入口查看。额度优先通过本机已登录的 Codex 账号实时刷新，失败时回退到日志中的最近快照，并附有记录时间。额度窗口按实际时长显示（如「5 小时额度」「7 天额度」），重置行带倒计时，剩余不超过 20% 时进度条变橙、不超过 10% 时变红。

为避免每分钟全量重扫日志，解析结果缓存在 `%LOCALAPPDATA%\GPT quota\usage-cache.json`（便携版也使用同一位置）：未变化的日志文件直接用缓存，被追加的文件只解析新增部分。缓存只保存时间戳、token 数和额度数字，不保存对话内容；删除该文件只会触发一次全量重扫，不影响统计结果。可用环境变量 `GPT_QUOTA_SESSION_ROOT`、`GPT_QUOTA_CACHE_PATH` 覆盖日志目录和缓存路径（主要用于测试）。

Muse 额度在服务器端、本机没有可读的日志或接口，由 Muse 侧定时把额度同步成 `%LOCALAPPDATA%\GPT quota\muse-quota.json`，小窗只读该文件显示，并标注同步时间；文件缺失或损坏时显示「暂无 Muse 额度数据，等待同步」，数据较旧时也会标注。可用环境变量 `GPT_QUOTA_MUSE_PATH` 覆盖同步文件路径（主要用于测试）。浏览器里打开的 Muse 网页不会触发识别，只认 Muse 应用本身。

本机用量和对话不会上传。更新检查会连接 GitHub。软件与 OpenAI、Meta 无隶属关系。

## 让你的 Muse 同步额度（Muse 页）

Codex 页开箱即用；Muse 页需要你自己的 Muse 把额度同步到本机文件，小窗只负责读取显示。同步由你的 Muse 完成，别人（包括本软件作者）的 Muse 看不到你的额度，也不会把任何人的额度同步给你。

前提：电脑已安装 Quota 和 Muse Windows 应用，并用你的账号登录 Muse（配对上这台电脑）。最简方式：在小窗 Muse 页点底部「点此复制同步指令，粘贴给你的 Muse」（或托盘菜单「复制 Muse 同步指令」），指令会自动复制到剪贴板，再粘贴给你的 Muse 并允许写入即可。

把下面这段话原样发给你的 Muse，它会帮你配好定时同步：

```text
请帮我把我的 Muse 额度定时同步到这台 Windows 电脑，供 Quota 小窗显示：
每 30 分钟读取一次我的 Muse 用量（本周额度已用百分比、重置时间、额外 token 已用百分比与剩余量），
写入文件 %LOCALAPPDATA%\GPT quota\muse-quota.json（单行 JSON，覆盖写入）：
{"provider":"Muse","updated_at":<当前Unix秒>,"weekly_used_percent":<0-100数字>,"weekly_resets_at":<重置时间Unix秒>,"additional_tokens_remaining":<整数或null>,"additional_used_percent":<0-100数字或null>}
电脑离线时跳过、不要打扰我；只写这一个文件，不读不改我电脑上其他文件。先立即同步一次让我确认小窗能显示。
```

字段说明：`weekly_used_percent` 为本周额度已用百分比（小窗显示剩余 = 100 − 已用）；`weekly_resets_at` 为重置时刻的 Unix 秒；`additional_tokens_remaining` 为额外 token 余额整数（没有则填 `null`）；`additional_used_percent` 为额外 token 已用百分比（没有则填 `null`）；`updated_at` 为本次同步时刻的 Unix 秒，小窗据此标注同步时间和数据新旧。文件缺失、损坏或字段不合法时小窗显示「暂无 Muse 额度数据，等待同步」，不会报错。换电脑时在新电脑装好 Quota 和 Muse 应用，再让你的 Muse 把新电脑加进同步名单即可；多台电脑可同时同步。

## 测试

核心逻辑在 `src/QuotaCore.cs`（不依赖 WinForms），`src/Widget.cs` 只负责界面，`src/Setup.cs` 是安装器。测试在 `tests/QuotaTests.cs`（无框架依赖），Windows 上运行：

```powershell
powershell -ExecutionPolicy Bypass -File build.ps1 -Test
```

## 构建与发布

在 Windows PowerShell 中执行 `powershell -ExecutionPolicy Bypass -File build.ps1`，用系统自带的 .NET Framework csc.exe 编译（源码保持 C# 5 兼容，无需安装 SDK），输出到 `dist`。后续版本请同步修改 `src/version.txt` 与源码中的版本号，重新构建，并把安装包、便携包和校验文件上传到相应版本的 GitHub Release。脚本版（1.1.6 及以前）源码保存在 `legacy/`，仅作历史参考，不再发布。

MIT License。
