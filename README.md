# Tab Alert Flash

Tern 窗口插件：当后台（非当前聚焦）的 AI 对话完成回复、等待审批/提问或执行失败时，让对应标签以**柔和呼吸底色 + 左侧 3px 竖条**持续闪动，多对话并行时一眼看出哪些需要介入。

## 特性

- **按状态分色**（同标签多窗格优先级：`waiting > failed > done`）：
  - **等待审批 / 提问**：橙色（`var(--warn)`，1.1s 呼吸）
  - **失败**：红色（`var(--bad)`，1.1s 呼吸）
  - **完成回复**：绿色（`var(--ok)`，1.6s 呼吸）
- **自动停闪**：切入该标签、对话重新进入 `working` 状态或关闭标签时自动停止；当前激活标签（`.on`）不闪动。
- **全面兼容**：同时支持竖排侧边栏（`nav.tn-vt button.nav-row`）和横排标签栏（`nav#tabbar button.tt`）、明暗主题与系统「减弱动态效果」（自动降级为常亮左侧色条 + 淡底色）。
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

- **Clear all flashing tabs** — 一键清除所有正在闪动的标签
- **Toggle tab alert flashing** — 临时开关闪动提示
- **Tab alert sync status** — 查看当前未读数量与同步模式（默认 `local only`）

## 卸载

```sh
tern plugin remove tab-alert-flash
```
