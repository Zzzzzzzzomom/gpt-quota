# Changelog

## 1.1.4

- 提速：会话日志解析改为落盘增量缓存（`%LOCALAPPDATA%\GPT quota\usage-cache.json`）。未变化文件不重读，追加文件只解析新增字节，截断或替换后整文件重解析，缓存损坏自动重建；缓存只存时间戳、token 数和额度数字，不存对话内容。
- 修显示：额度窗口按实际时长显示（周额度显示「7 天额度」而不是「168 小时额度」），两个额度行按窗口时长排序；重置行增加倒计时；剩余百分比取整（不足 1% 显示「<1%」）；剩余不超过 25% 进度条变橙、不超过 10% 变红。
- 启动时只打开小窗，不再自动打开 ChatGPT/Codex 应用。
- 多 AI 软件识别：按前台软件自动切换显示，切到 Codex 显示 Codex 页（今日/本月 token + 额度），切到 Muse 显示 Muse 页（本周剩余额度大数字 + 重置倒计时 + 额外 token 余额），切到其他软件保持上次显示；托盘菜单可手动锁定 Codex/Muse 或恢复自动识别。Muse 额度由 Muse 侧同步到 `%LOCALAPPDATA%\GPT quota\muse-quota.json` 后由小窗只读显示并标注同步时间，文件缺失/损坏时显示等待同步。
- 软件图标换新（蓝白 Q 形机器人加柱状图）。
- 软件改名为 Quota：窗口标题、托盘、菜单、安装/卸载弹窗、开始菜单快捷方式（Quota.lnk，自动清理旧 Codex Quota.lnk / GPT quota.lnk）和卸载列表名称同步更新；exe 文件名、安装目录、注册表键和 Release 附件名保留不变，覆盖升级与自动更新不受影响。
- 核心逻辑抽到 `src/QuotaCore.ps1`（无 WinForms 依赖），新增 `tests/Run-Tests.ps1` 纯 PowerShell 测试；账号额度查询的客户端版本改为读取 `src/version.txt`，不再写死。

## 1.1.3

- 额度改为优先通过本机已登录的 Codex 账号实时刷新，失败时回退日志快照。
