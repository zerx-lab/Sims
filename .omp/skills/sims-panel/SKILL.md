---
name: sims-panel
description: 在当前 Tern 窗口启动虚拟机并打开可触控的独立设备画面，控制 Sims 面板位置和调试设备。也可按需打开设备管理台。
---

## 默认打开设备画面

用户说「打开 Sims」「打开模拟器面板」时，直接在 OMP 窗格执行 `tern focus "$TERN_PANE"`，再运行 `tern ctl plugins run plugin.sims.screen`。读取 `tern ctl state` 的 `picker`，在选择器中点选目标设备，已选中目标时用 `tern ctl key Enter`。本用户默认设备为 `fd api26`，明确指定其他设备时以指定名称为准。关闭的设备在选中后启动，运行中的设备直接连接。

等待 `tern browser '{"op":"blocks"}'` 返回目标设备的独立浏览器块（地址路径包含 `/screen/`，没有 `?embed=1`）。取得具体块 ID 后，用 `tern move ID right-of "$TERN_PANE"` 放到当前对话右侧，执行 `tern focus ID`，检查块的 `shown`。用户指定其他方向时使用对应位置。只有设备画面可见后才报告成功。

## 显式打开管理台

从 Sims 项目根目录运行 `python3 scripts/sims-panel.py`。已有管理台会获得焦点。需要固定位置时传 `left`、`right`、`up` 或 `down`，例如 `python3 scripts/sims-panel.py right`。位置相对于运行 OMP 的窗格。成功时输出管理台 `pane`、调用方 `anchor` 和请求的 `side`。报插件错误时用 `tern plugin list --json` 查看 `sims` 的加载状态。

## 从 Tern 外部调试

若 OMP 没有 Tern 窗格路由且用户要求打开面板，用 `mktemp -d` 创建私有目录，取其中一个新路径作为 Unix socket。用 `tern --control "$ep"` 启动桌面窗口，保留该进程及端点。等端点就绪后执行：

```sh
tern ctl --control "$ep" plugins run plugin.sims.screen
tern ctl --control "$ep" state
```

后续每条 `ctl` 都带同一个 `--control "$ep"`。从 Tern 窗格内操作则始终使用该窗格的 `tern ctl` 路由。路由断开时报告失败。不要回退到默认 socket、`tern serve` 或离屏 `tern shot`。用户指定了已有窗口时，不用新窗口替代它。

## 调试当前管理台

- `tern ctl tree ".sf-main[data-surface='plugin.sims.console']"` 读取可见控件。`tern ctl dump` 读取几何位置。确认管理台有匹配元素，再报告面板可见。
- 移动前用 `tern ctl state` 核对 `focused.id`。在独立桌面窗口可用 `tern ctl move-pane left`（也支持 `right`、`up`、`down`、`new-tab`）。移动后检查 `dump` 的边界；方向命令在没有相邻窗格时可能没有效果。
- 交互调试使用 `tern ctl click X Y`、`tern ctl key Escape`、`tern ctl devtools open`。从当次 `dump` 取坐标。操作后重新读取目标的 `tree` 或 `state`。需要截图时用同一窗口的 `tern ctl shot NAME`。
- 用户要看设备画面时，运行 `tern ctl plugins run plugin.sims.screen`，在当前窗口选择指定设备。用 `tern browser --help` 查询浏览器块的检查接口。管理台、设备浏览器块与独立模拟器窗口各有自己的焦点。
