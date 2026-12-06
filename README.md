# ASUS 控制台（v2.4 · 原生 macOS）

把原「ASUS 控制台」重写为**原生 macOS 界面**并把 **MHelper** 的全部受支持能力合并进来，成为本机控制的**唯一入口**。状态栏常驻，无 Dock 图标。

## 界面预览

**主窗口** —— 原生 macOS 设置风格，跟随系统深浅色：

![主界面](screenshots/主界面.png)

**菜单栏下拉面板** —— 点状态栏图标展开，滑条可拖动、悬停滚轮微调：

![状态栏面板](screenshots/面板.png)

**状态栏自适应图标** —— 三种性能模式各一枚独立图标，随当前模式自动切换：

![状态栏三种模式](screenshots/状态栏三种模式.png)

**切换状态浮层** —— 每次切换性能模式，屏幕正中弹出当前状态（图标 + 名称 + 说明），约 1.4 秒后自动淡出：

![模式切换 HUD](screenshots/模式HUD.png)

## 功能
- **性能 / 风扇模式**：静音 / 均衡 / 性能（WMI `sSetThermal`）。固件枚举为 **0=均衡、1=性能(Turbo)、2=静音**，App 内部按界面顺序 `静音/均衡/性能` 映射到 `2/0/1`。**每种模式在状态栏有独立图标**：三条横线＝静音 · 圆圈+圆点＝均衡 · 镂空三角＝性能（模板图标，随菜单栏明暗自动反色）。切换性能模式的快捷键**可在设置里自定义录制**（默认 `⌃⌥P` 循环切换，`⌃⌥←/→` 仍可上下切换）；**每次切换屏幕正中都会弹出当前状态浮层**，1.4 秒后自动淡出。
- **亮度 / 护眼**：全屏覆盖层软件调光（暗罩 + 暖色罩），白天 / 柔和 / 夜间三档；**主窗口与状态栏下拉面板都提供亮度滑条**，可拖动、也可悬停滚轮微调。覆盖层提升到屏幕保护器层级，可盖住菜单栏与输入法候选窗；空闲时自动隐藏系统光标。
- **音量**：系统输出音量滑条 + 静音（AppleScript，兼容本机 SimpleHDA 虚拟声卡）；滑条支持悬停滚轮。
- **键盘背光**：关 / 低 / 中 / 高（WMI `sSetKbd`）。
- **Fn Lock**：功能键锁定（WMI `sSetFnLock`）。
- **充电上限**：100% / 80% / 60%（WMI `sSetCharge`）。
- **静默开机自启**：LaunchAgent（`~/Library/LaunchAgents/com.local.asusconsole.autostart.plist`），登录后台启动、不弹窗、不占 Dock。
- **系统状态**：CPU / 内存 / 电池（2 秒刷新）。
- **剪贴板历史**（参考 [Maccy](https://github.com/p0deje/Maccy)，MIT；按原生 API 自研轻量版）：自动记录复制的文字 / 图片 / 文件，支持去重、置顶、固定、删除、搜索；密码类（concealed）内容不记录；数据存本机 `Application Support/ASUS控制台/clipboard.json`。

## 更新日志
- **v2.4（2026-12-06）**：性能切换快捷键可自定义（默认 `⌃⌥P` 循环静音→均衡→性能，可在「快捷键」区点「录制」重设）；每次切换在屏幕正中弹出当前状态浮层（图标+名称+说明，约 1.4s 自动淡出）；`⌃⌥←/→` 仍保留为上一档/下一档。
- **v2.3（2026-11-29）**：修复三档性能模式与 ASUS 固件枚举不匹配的问题。此前把界面序号直接当固件值下发，导致「静音」实际是均衡、「均衡」是性能(Turbo)、「性能」反而是静音，听感完全对调。现统一按固件枚举映射（静音→2 / 均衡→0 / 性能→1），并用 `MHelper` 状态交叉验证三档落点正确。
- v2.2：新增剪贴板历史（参考 Maccy）。

## 快捷键
- 亮度：`F4`（降）/ `F5`（增），或 `⌃⌥↑` / `⌃⌥↓`
- 性能模式：`⌃⌥P` 循环切换静音→均衡→性能（**可在设置中自定义录制**）；`⌃⌥→` / `⌃⌥←` 上一档 / 下一档
- 剪贴板快速面板：`⌃⌥V`（回车复制首项，点击任意条目复制）

## 合并 MHelper 说明（保持单控制源）
- 保留内核驱动 `org.franciumos.mhelper.driver`（提供 `AsusWMIControl`，**勿删**）。
- 停用 MHelper **GUI**：卸载并改名其 LaunchAgent 为 `org.franciumos.mhelper.app.plist.disabled`；App 运行时会自动退出 MHelper 进程。
- 高级能力（独显 Eco / 键盘 RGB / 风扇曲线）按驱动 `features` 位（本机 `0x2099`）判断：本机型驱动未开放，故界面仅显示状态，不提供无效开关。

## 构建 / 安装
```sh
cd "/Applications/软件开发/ASUS控制台-源码"
bash 构建.sh          # swiftc 编译 + 打包 /Applications/ASUS控制台.app + ad-hoc 签名
open -a "/Applications/ASUS控制台.app"
```
需 Xcode CommandLineTools（`swiftc`）。不要加 `-framework IOKit.ps`。

## 已知限制
- 风扇转速 / 温度：本机型 EC 不经 WMI 提供，无法读取。
- 「静音」档是固件的最低风扇曲线，风扇仍会以最低转速运转（并非停转）；这是 ASUS 固件行为。
- 原生 PWM 亮度：NootedGreen 下 `IODisplaySetFloatParameter` 返回不支持，仍用覆盖层调光。
- 全局快捷键用 Carbon `RegisterEventHotKey` 注册（**无需辅助功能/输入监控权限**）：`F4` 降低亮度、`F5` 增加亮度；另 `⌃⌥↑/↓` 调亮度、`⌃⌥←/→` 切性能模式。
- HID 消费者通道需「输入监控」权限（当前 `IOHIDManagerOpen` 返回 NotPermitted），不影响 `⌃⌥` 热键。
- 系统光标由 WindowServer 绘制在所有窗口之上，无法被覆盖层压暗，改为空闲 1.2s 后自动隐藏、移动即恢复。
- 剪贴板「选择后自动粘贴」需要「辅助功能」权限（用 CGEvent 模拟 ⌘V）；未授权时仅把内容复制回剪贴板，回到目标应用按 ⌘V 粘贴。

## 文件
- `main.swift` — 主逻辑（SwiftUI/AppKit）
- `ClipboardManager.swift` — 剪贴板历史（轮询捕获 + 快速面板）
- `构建.sh` — 编译打包签名
- `AppIcon.icns` / `icon.swift` — 图标
