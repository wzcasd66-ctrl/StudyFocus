# StudyFocus

Windows 11 轻量学习专注抽查器（PowerShell 7 + 原生 WPF + ActivityWatch 联动 + Stretchly 自动协同），零第三方依赖、零杀软误报、100% 本地隐私运行。

专为**已用 Stretchly 管休息**、且日常容易陷入 **AI Vibe-Coding / 终端 CLI / 工具链折腾** 的学习场景设计：平时隐身在右下角系统托盘，每约 10 分钟（默认 `8–12 分钟` 微随机）在右下角弹出不抢焦点的圆角卡片，把注意力温和且精准地拉回学习目标。

---

## 核心理念与功能

1. **思维探针 + 微随机间隔（Thought Probes & Variable-Interval Probing）**
   - 借鉴认知心理学思维探针与 **TagTime** 思路，默认 `8–12 分钟` 微随机抽查（也可切换固定间隔），避免大脑习惯固定时间点。
   - 1 秒诚实自查（`专注学习中` / `走神了，拉回` / `推迟 5 分钟`），降低自责感、把无意识走神拦截在几分钟内。
2. **念头停机坪（Zeigarnik 效应 + 注意力残留，Sophie Leroy / Masicampo & Baumeister）**
   - 点击「走神了 / 掉进 AI 坑」后，原卡片内联提供 1 行**念头停机坪**输入框（兼容中文输入法回车，输入期间自动暂停收起倒计时）：3 秒把冒出来的 AI 折腾点子安全存进本地 `parking-lot.jsonl`，让大脑获得认知闭合，安心切回学习；学完后在复盘窗口统一回看并标记已处理。
   - 托盘右键也可随时点击「快速停放念头」。
3. **冲动冲浪 8 秒冷却 + 2 分钟微启动（Urge Surfing & Micro-Start，借鉴 Rize）**
   - **仅在 AI Vibe 琥珀警示 / 深夜守卫卡片触发**（普通学习卡片完全不加阻力）：「正经用 AI 学正事」与「推迟」按钮先冷却 `8 秒`（可自定义 `0–15s`），而「掉进 AI 坑，切回学习」立刻可点，打破条件反射式秒关。
   - **2 分钟微启动**：连续推迟 ≥ 2 次时提供无需冷却的「🚀 先只学 2 分钟」按钮，点击后立刻拉回学习窗并在 2 分钟后温和回访，用极低启动门槛打破拖延循环。
   - **一键拉回学习窗**：在拉回卡片点「停放并学习」或「回到学习」时，自动把后台运行的学习软件（默认 `Anki, Obsidian, wps, Acrobat, Zettlr`，可在设置自定义）拉到前台。
   - **托盘三色零打断预警**：平时为**紫色**，连专注 ≥ 3 次或心流中变为**翡翠绿**，AI/分心接近警戒阈值时提前变为**琥珀黄**。
4. **自我调节学习 + 主动回忆微检（Zimmerman SRL + Active Recall / 费曼法）**
   - 借鉴 **Focus Bear** 降低启动阻力，将目标栏明确为 1 行具体的「下一步最小动作」。
   - 普通学习抽查中穿插 3 秒主动回忆 / 费曼 1 句微检提示（可在设置中开关）。
5. **ActivityWatch 实时联动 + 注意力碎片化监测（借鉴 Rize / Centered）**
   - 可选联动本机 `http://127.0.0.1:5600` ActivityWatch（未安装或未启动时自动静默降级为实时前台窗口识别）：
     - **学习白名单最高优先级**：命中 `Anki / 毕业设计 / 控制基础 / 概率论 / MATLAB / SOLIDWORKS / 论文 / 习题 / 复习` 等词绝不误判。
     - **网页 AI Chat 归类为学习**：浏览器中的 `Google AI Studio / ChatGPT / DeepSeek / Gemini / Claude / 豆包 / Kimi` 自动计入学习时长。
     - **AI Vibe / 终端 CLI / Agent 警示**：连续停留在 `Antigravity / WorkBuddy / WindowsTerminal / pwsh / OpenCode / 豆包工作 / linux.do` 等窗口且近 30 分钟累计 ≥ 15 分钟时，自动切为琥珀警示卡片。
     - **深夜防熬夜折腾 AI 守卫（23:00–02:00）**：深夜非 AI 窗口完全静默，仅当深夜泡在 AI 折腾窗口 ≥ 10 分钟时弹出玫红收手提醒。
     - **切窗碎片化监测**：过滤 `<2s` Alt-Tab 闪烁且锁屏断序，近 30 分钟跨应用切窗达到阈值（默认 35 次）时提醒回归单任务。
6. **Stretchly 自动协同（只读零入侵）**
   - 通过 `EnumWindows` 精准感知本机 Stretchly 休息窗：休息窗弹出时若 StudyFocus 卡片开着会自动静默让位（不计“未作答”）；休息结束自动重排 StudyFocus 计时周期，避免刚休息完坐下就撞车。
   - 自动避让全屏应用（视频/PPT/游戏）与离开电脑（默认 5 分钟空闲，填 `0` 可关闭以适应看纸质书）。

---

## 环境要求

- Windows 10 / Windows 11
- [PowerShell 7](https://github.com/PowerShell/PowerShell)（`pwsh.exe`）
- 可选：[ActivityWatch](https://activitywatch.net/)（本地运行于 `127.0.0.1:5600`）、[Stretchly](https://hovancik.net/stretchly/)

## 快速使用

1. 下载或克隆本仓库到本地任意目录：
   ```powershell
   git clone https://github.com/wzcasd66-ctrl/StudyFocus.git
   ```
2. **后台静默启动（无黑窗）**：双击 `启动专注提醒.vbs`（右下角出现紫色圆环托盘图标；再次双击会直接打开「今日专注复盘 & 念头停机坪」）。
3. **立即预览弹窗效果**：双击 `测试立即弹窗.cmd`。
4. **开机自启**：右键托盘紫色图标 → `设置...` → 勾选「开机自动静默启动」（仅写当前用户 `HKCU`，无需管理员权限）。

## 自动化自检

```powershell
pwsh -NoProfile -STA -File .\StudyFocus.ps1 -SelfTest
```
返回 `SELFTEST_OK` 且退出码为 `0` 即通过（覆盖 XAML 解析与 `FindName` 校验、配置校验与原子读写、三层 AI/学习分类、切窗闪烁与锁屏断序、念头停机坪、Stretchly 配置解析及 JSONL 统计聚合）。

## 隐私与本地数据

所有配置、日志与念头停机坪数据全部保存在本机，不上传任何云端服务：
- 配置：`%LOCALAPPDATA%\StudyFocus\config.json`
- 可选自定义提示语库：`%LOCALAPPDATA%\StudyFocus\prompts.json`（支持 `prompts`、`recallPrompts`、`aiWarningPrompts`、`snoozePrompts`、`lateNightPrompts`、`subHints` 数组，自动与内置 102 条洗牌语库合并）
- 念头停机坪：`%LOCALAPPDATA%\StudyFocus\parking-lot.jsonl`
- 每日抽查日志：`%LOCALAPPDATA%\StudyFocus\logs\YYYY-MM-DD.jsonl`

## License

[MIT](LICENSE)
