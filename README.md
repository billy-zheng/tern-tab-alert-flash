# Tab Alert Flash

A [Tern](https://tern.sh) window plugin that highlights unfocused tabs with a soft breathing background and a `3px` left accent bar when a background AI agent finishes, waits for input, or fails — so you can spot which parallel conversations need attention at a glance.

## Features

- **State-colored breathing alerts** (priority on multi-pane tabs: `waiting > failed > done`):
  - **Waiting for input / approval**: amber (`var(--warn)`, `1.1s` pulse)
  - **Failed**: red (`var(--bad)`, `1.1s` pulse)
  - **Finished**: green (`var(--ok)`, `1.6s` pulse)
- **Automatic clear**: stops flashing when you focus the tab, when the agent starts `working` again, or when the pane/tab closes. The active (`.on`) tab never flashes.
- **Layout & theme friendly**: works on both vertical sidebars (`nav.tn-vt button.nav-row`) and horizontal tab bars (`nav#tabbar button.tt`), adapts to light/dark themes, and falls back to a static indicator under `prefers-reduced-motion: reduce`.
- **Local & remote panes**: supports both local panes and remote Tern hosts (decodes Lua `< 2^53` packed remote pane IDs back to 64-bit DOM `data-pane` IDs).
- **Offline by default**: persists unread state locally in `tern.kv` and makes **zero network requests** unless an optional `sync.json` is configured in `plugin-data/tab-alert-flash/`.

## Install

Requires Tern with plugin support (`schema = 1`, no extra capabilities or approvals needed):

```sh
tern plugin install github.com/billy-zheng/tern-tab-alert-flash
```

To update to the latest version later:

```sh
tern plugin install github.com/billy-zheng/tern-tab-alert-flash --force
```

Verify it loaded cleanly:

```sh
tern plugin list
```

## Command Palette Actions

- **Clear all flashing tabs** — dismiss all active tab highlights
- **Toggle tab alert flashing** — temporarily pause/resume flashing
- **Tab alert sync status** — show current unread count and mode (`local only` by default)

## Uninstall

```sh
tern plugin remove tab-alert-flash
```
