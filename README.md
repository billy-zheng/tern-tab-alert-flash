# Tab Alert Flash

Tern 窗口插件：基于 Tern 原生 Liquid Glass 材质与渐变光效，在多对话并行时区分后台（非当前聚焦）AI 标签的运行与结束状态，一眼看出哪些正在运行、哪些需要介入。

## 特性

- **运行中呼吸灯 + 结束后按结果常亮**（同标签多窗格优先级：`waiting > working > failed > done`）：
  - **运行中（`working`）**：冰青 → 琉璃蓝液态玻璃呼吸灯（`2.2s` 柔和呼吸）
  - **需要介入选择 / 审批（`waiting`）**：琥珀黄固定常亮（`var(--warn)`，同步匹配原生 `[data-st="waiting"]`）
  - **报错 / 失败（`failed`）**：绯红固定常亮（`var(--bad)`）
  - **正常跑完（`done`）**：青翠绿固定常亮（`var(--ok)`）
- **Liquid Glass 质感**：使用 Tern 内置 `backdrop-filter: glass(...)` 边缘折射，叠加镜面高光、定向渐变色带、左缘微光晕与圆角悬浮渐变光条，支持悬停提亮与平滑状态过渡。
- **自动清除**：切入该标签、对话重新进入运行或关闭标签时自动清除；当前激活标签（`.on`）保持 Tern 原生选中样式。
- **全面兼容**：同时支持竖排侧边栏（`nav.tn-vt button.nav-row`）和横排标签栏（`nav#tabbar button.tt`）、明暗主题与系统「减弱动态效果」（运行态自动降级为柔和常亮蓝玻璃）。
- **本机与远端主机通用**：支持本机及 Tern 远端主机标签（自动将 Lua `< 2^53` 打包远端 `pane` ID 精确还原为 64 位 DOM `data-pane`）。
- **默认纯离线**：未读状态持久化在本地 `tern.kv`，未配置可选 `sync.json` 时**不发起任何网络请求**。

## 安装

无需额外权限审批，安装后立即热加载（无需重启 Tern）：

```sh
tern plugin install github.com/billy-zheng/tern-tab-alert-flash
```

后续更新：

```sh
tern plugin install github.com/billy-zheng/tern-tab-alert-flash --force
```

确认已就绪：

```sh
tern plugin list
```

## 命令面板命令

- **Clear all tab alerts** — 一键清除所有标签状态提示
- **Toggle tab alert highlights** — 临时开关标签高亮与呼吸灯
- **Tab alert sync status** — 查看当前未读数量与同步模式（默认 `local only`）

## 卸载

```sh
tern plugin remove tab-alert-flash
```
