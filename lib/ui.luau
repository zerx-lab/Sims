--!strict
-- The console block: one page managing both platforms' virtual devices.
--
--   head row   模拟器  2 台运行中                      [环境待完善] [↻ r] [新建设备 n]
--   tabs       设备 12 · 系统镜像 · 环境
--   view       设备: toolbar (description, 全部 | Android | iOS) + device table, the selected
--              device's card beside it, or under it when narrow (facts, actions, the live screen)
--              系统镜像: Android system images (download/delete) and iOS runtimes
--              环境: what each platform needs, with fix buttons, and the plugin's settings
--   dock       confirm strip (delete/wipe), job progress, key legend
--   layer      sheets: new Android device, new iOS simulator, one-line prompts
--
-- Everything shown comes from `store`; this module keeps only per-block view state (tab,
-- filter, selection, open sheet) and turns keys and events into store actions.

local types = require("./types")
local util = require("./util")
local field = require("./field")
local store = require("./store")
local bridge = require("./bridge")
local android = require("./android")
local ios = require("./ios")

local ui = tern.ui
local N = ui.node

local M = {}

type SetupRow = { id: string, label: string, ok: boolean, detail: string, action: string? }
type Field = field.Field

type View = "devices" | "images" | "setup"
type Filter = "all" | "android" | "ios"

type AndroidSheet = {
	kind: "android",
	profile: string?,
	image: string?,
	ram: string,
	storage: string,
	name: Field,
	-- The user typed a name: stop deriving it from the profile and image.
	touched: boolean,
	error: string?,
}

type IosSheet = {
	kind: "ios",
	dtype: string?,
	runtime: string?,
	name: Field,
	touched: boolean,
	error: string?,
}

type Sheet = AndroidSheet | IosSheet

-- A one-line question: rename, install an app, open a link, choose a folder.
type Prompt = {
	what: "rename" | "install" | "url" | "sdk" | "shots",
	target: string?,
	input: Field,
	error: string?,
}

type Confirm = {
	what: "delete" | "wipe" | "delete_image",
	target: string,
	name: string,
}

export type State = {
	cx: BlockCx,
	view: View,
	filter: Filter,
	selected: string?,
	image_sel: string?,
	image_filter: string,
	sheet: Sheet?,
	prompt: Prompt?,
	confirm: Confirm?,
}

local VIEWS: { View } = { "devices", "images", "setup" }
local FILTERS: { Filter } = { "all", "android", "ios" }

local SHEET_NAME_ID = "layer.sheet.name.input"
local PROMPT_ID = "layer.prompt.value.input"

-- ---------------------------------------------------------------- small helpers

local function span(t: string, s: string?): Span
	return ui.span(t, s)
end

local function text(spans: Spans, key: string?): Node
	local n = ui.text(spans)
	if key then
		n.p = n.p or {}
		;(n.p :: any).key = key
	end
	return n
end

local function muted(t: string, key: string?): Node
	return text({ span(t, "muted") }, key)
end

local function btn(label: string, act: string, props: { [string]: any }?): Node
	local p: { [string]: any } = props or {}
	p.actions = { click = act }
	return ui.button(label, p :: any)
end

local function new_field(s: string): Field
	return { text = s, cursor = utf8.len(s) or #s }
end

local function frame_focus(cx: BlockCx, id: string?)
	pcall(function()
		cx:frame({ { "focus", if id then id else tern.json.null } :: { any } })
	end)
end

local function is_macos(): boolean
	return ios.supported()
end

-- "2048" (MB) / "2G" / "2048M" → bytes; `unit` is the multiplier of a bare number.
local function parse_size(v: string?, unit: number): number?
	if v == nil then
		return nil
	end
	local num, suffix = string.match(util.trim(v), "^([%d%.]+)%s*([KkMmGgTt]?)[Bb]?$")
	local n = if num then tonumber(num) else nil
	if n == nil then
		return nil
	end
	local mult = ({ k = 1024, m = 1024 ^ 2, g = 1024 ^ 3, t = 1024 ^ 4 })[string.lower(suffix or "")]
	return n * (mult or unit)
end

local function avd_name(d: types.Device): string
	return string.sub(d.id, #"android:" + 1)
end

-- ---------------------------------------------------------------- device words

local function state_tone(d: types.Device): string
	if not d.available then
		return "error"
	elseif d.state == "on" then
		return "success"
	elseif d.state == "booting" or d.state == "stopping" then
		return "pending"
	end
	return "neutral"
end

local function state_word(d: types.Device): Span
	if not d.available then
		return span("不可用", "error")
	elseif d.state == "on" then
		return span("运行中", "success")
	elseif d.state == "booting" then
		return span("启动中…", "pending")
	elseif d.state == "stopping" then
		return span("关闭中…", "pending")
	end
	return span("已关闭", "muted")
end

local function os_spans(d: types.Device): { Span }
	if d.platform == "android" and d.api then
		return { span(d.os), span("  API " .. tostring(d.api), "muted") }
	end
	return { span(d.os) }
end

local function platform_icon(d: types.Device): string
	return if d.platform == "android" then "mi-android" else "vibrate"
end

local function screen_text(sc: { w: number, h: number, dpi: number? }?): string?
	if sc == nil then
		return nil
	end
	local s = tostring(sc.w) .. " × " .. tostring(sc.h)
	if sc.dpi then
		s ..= " · " .. tostring(sc.dpi) .. " dpi"
	end
	return s
end

-- ---------------------------------------------------------------- state

local function visible(state: State): { types.Device }
	if state.filter == "android" then
		return store.devices("android")
	elseif state.filter == "ios" then
		return store.devices("ios")
	end
	return store.devices(nil)
end

local function selected(state: State): types.Device?
	local d = store.device(state.selected)
	if d then
		return d
	end
	local list = visible(state)
	if #list > 0 then
		state.selected = list[1].id
		return list[1]
	end
	return nil
end

local function move_selection(state: State, step: number)
	local list = visible(state)
	if #list == 0 then
		return
	end
	local at = 0
	for i, d in list do
		if d.id == state.selected then
			at = i
			break
		end
	end
	local next_i = math.clamp(if at == 0 then 1 else at + step, 1, #list)
	state.selected = list[next_i].id
end

-- The catalogs as loaded so far (empty until the first load).
local function all_images(): { types.Image }
	local list = store.images()
	return list or {}
end

local function all_profiles(): { types.Profile }
	local list = store.profiles()
	return list or {}
end

-- Android images of the image view, filtered.
local function shown_images(state: State): { types.Image }
	local list = all_images()
	local out: { types.Image } = {}
	for _, img in list do
		local keep = true
		if state.image_filter == "common" then
			-- Installed ones, and stable phone images with Google services from Android 11 on.
			keep = img.installed
				or img.recommended == true
				or (
					img.family == "phone"
					and img.api >= 30
					and (img.tag == "google_apis_playstore" or img.tag == "google_apis")
					and not android.is_preview(img)
				)
		elseif state.image_filter == "installed" then
			keep = img.installed
		end
		if keep then
			table.insert(out, img)
		end
	end
	return out
end

-- Environment problems worth a badge in the head row.
local function setup_problems(): number
	local n = 0
	for _, row in android.setup(store.sdk()) do
		if not row.ok then
			n += 1
		end
	end
	local x = store.xcode()
	if is_macos() and x then
		if not x.simctl then
			n += 1
		end
		if x.axe == nil then
			n += 1
		end
	end
	return n
end

-- ---------------------------------------------------------------- head and tabs

local function head(state: State): Node
	local running = 0
	for _, d in store.devices(nil) do
		if d.state == "on" then
			running += 1
		end
	end
	local title: { Span } = { span("模拟器", "title") }
	if running > 0 then
		table.insert(title, span("   " .. tostring(running) .. " 台运行中", "success"))
	end
	local ends: { Node } = {}
	local problems = setup_problems()
	if problems > 0 and state.view ~= "setup" then
		table.insert(ends, btn("环境待完善 " .. tostring(problems), "goto_setup", {
			key = "problems",
			icon = "warn",
			tone = "warning",
			variant = "quiet",
			title = "查看缺少的工具",
		}))
	end
	local ios_busy = store.ios_state().loading
	table.insert(ends, btn("", "refresh", { key = "refresh", icon = "repeat", keys = { "r" }, busy = ios_busy, variant = "quiet", title = "刷新" }))
	table.insert(ends, btn("新建设备", "new", { key = "new", icon = "plus", keys = { "n" } }))
	return N("row", { key = "head", justify = "between", align = "center" }, {
		text(title, "title"),
		N("row", { key = "end", gap = "sm", align = "center" }, ends),
	})
end

local function nav(state: State): Node
	local count = #store.devices(nil)
	local installed = 0
	if store.images() == nil then
		installed = #android.installed_images(store.sdk())
	else
		for _, img in all_images() do
			if img.installed then
				installed += 1
			end
		end
	end
	return N("tabs", {
		key = "nav",
		active = state.view,
		items = {
			{ id = "devices", label = { span("设备 "), span(tostring(count), "muted") } },
			{ id = "images", label = { span("系统镜像 "), span(tostring(installed), "muted") } },
			{ id = "setup", label = { span("环境") } },
		} :: { any },
	})
end

-- ---------------------------------------------------------------- devices view

local function device_rows(state: State): { any }
	local rows: { any } = {}
	for _, d in visible(state) do
		local menu: { string }
		if not d.available then
			menu = { "删除" }
		elseif d.state == "off" then
			menu = if d.platform == "android"
				then { "启动", "冷启动", "重命名", "清除数据", "删除" }
				else { "启动", "重命名", "复制", "抹掉内容", "删除" }
		elseif d.state == "on" then
			menu = { "在旁边打开", "截图", "关闭" }
		else
			menu = {}
		end
		table.insert(rows, {
			id = d.id,
			menu = menu,
			title = d.error,
			cells = {
				name = { text = d.name, dot = state_tone(d) },
				os = os_spans(d),
				model = { span(d.model, "muted") },
				state = { state_word(d) },
				size = if d.size then util.size(d.size) else { span("—", "muted") },
			},
		})
	end
	return rows
end

local function device_table(state: State): Node
	local empty = "没有虚拟设备"
	if state.filter == "android" then
		empty = if store.sdk().root then "还没有 Android 虚拟设备，按 n 新建" else "未找到 Android SDK，去「环境」安装"
	elseif state.filter == "ios" then
		empty = if is_macos() then "还没有 iOS 模拟器，按 n 新建" else "iOS 模拟器只能在 macOS 上运行"
	end
	return N("table", {
		key = "table",
		selectable = true,
		selected = state.selected,
		empty = empty,
		cols = {
			{ id = "name", head = "设备", grow = 1, priority = 9 },
			{ id = "os", head = "系统", priority = 7 },
			{ id = "model", head = "机型", priority = 3 },
			{ id = "state", head = "状态", priority = 8 },
			{ id = "size", head = "占用", align = "end", mono = true, priority = 2 },
		} :: { any },
		rows = device_rows(state),
	})
end

local function filter_bar(state: State): Node
	local na, ni = #store.devices("android"), #store.devices("ios")
	local about = "运行中的设备排在最前 · 双击启动或打开画面"
	if state.filter == "android" then
		about = "Android Studio 的虚拟设备（AVD） · " .. util.tilde(store.sdk().avd_home)
	elseif state.filter == "ios" then
		about = "Xcode 的 iPhone 与 iPad 模拟器"
	end
	local items: { any } = {
		{ id = "all", label = { span("全部 "), span(tostring(na + ni), "muted") } },
		{ id = "android", label = { span("Android "), span(tostring(na), "muted") } },
	}
	if is_macos() then
		table.insert(items, { id = "ios", label = { span("iOS "), span(tostring(ni), "muted") } })
	end
	return N("row", { key = "bar", justify = "between", align = "center" }, {
		muted(about, "about"),
		N("tabs", { key = "filter", variant = "segmented", active = state.filter, items = items }),
	})
end

-- The live screen inside the card, or what stands in for it.
local function screen_part(d: types.Device): Node?
	if d.state ~= "on" or not store.settings().inline then
		return nil
	end
	local status = bridge.status()
	if status == "building" then
		return N("spinner", { key = "screen", style = "dots", label = "首次使用：正在构建画面组件（约 1–3 分钟）…" })
	elseif status == "error" then
		return ui.card("画面组件不可用", {
			btn("重试", "bridge_retry", { key = "end", size = "sm", icon = "repeat" }),
			ui.code(bridge.error() or "未知错误"),
		}, { key = "screen", tone = "error", icon = "warn", ["end"] = "main.devices.detail.screen.end" })
	end
	local url = bridge.url(d.id, true)
	if url == nil then
		return N("shimmer", { key = "screen", text = "正在连接 " .. d.name .. " 的画面…" })
	end
	return N("web", { key = "screen", url = url, title = d.name, h = "62vh" })
end

local function facts(d: types.Device): Node
	local items: { { Spans } } = {}
	local function add(label: string, value: Spans)
		table.insert(items, { label :: Spans, value })
	end
	local st: { Span } = { state_word(d) }
	if d.serial then
		table.insert(st, span("  " .. d.serial, "muted mono"))
	end
	add("状态", st)
	local sys: { Span } = os_spans(d)
	if d.tag then
		table.insert(sys, span(" · " .. d.tag, "muted"))
	end
	if d.abi then
		table.insert(sys, span(" · " .. d.abi, "muted mono"))
	end
	add("系统", sys)
	local model: { Span } = { span(d.model) }
	local sc = screen_text(d.screen)
	if sc then
		table.insert(model, span(" · " .. sc, "muted"))
	end
	add("机型", model)
	if d.platform == "android" then
		local cfg = android.config(store.sdk(), avd_name(d))
		if cfg then
			local ram = parse_size(cfg["hw.ramSize"], 1024 ^ 2)
			local disk = parse_size(cfg["disk.dataPartition.size"], 1)
			local parts: { string } = {}
			if ram then
				table.insert(parts, "内存 " .. util.size(ram))
			end
			if disk then
				table.insert(parts, "存储 " .. util.size(disk))
			end
			if #parts > 0 then
				add("配置", table.concat(parts, " · "))
			end
		end
	end
	if d.size then
		add("占用", { span(util.size(d.size), "mono") })
	end
	if d.udid then
		add("UDID", { span(d.udid, "mono") })
	end
	if d.last_used then
		add("上次使用", util.ago(tern.now(), d.last_used * 1000))
	end
	if d.path then
		add("位置", { ui.path(d.path) })
	end
	if d.error then
		add("问题", { span(d.error, "error") })
	end
	local n = ui.kv(items)
	;(n.p :: any).key = "facts"
	return n
end

local function more_menu(d: types.Device): Node
	local items: { any } = {}
	if d.state == "on" then
		table.insert(items, { id = "url", label = "打开链接…", icon = "link", keys = { "u" } })
		table.insert(items, { id = "dark", label = "深色模式", icon = "moon" })
		table.insert(items, { id = "light", label = "浅色模式", icon = "sun" })
		if d.platform == "ios" then
			table.insert(items, "-")
			table.insert(items, { id = "statusbar_clean", label = "整洁状态栏（9:41）", icon = "sparkle" })
			table.insert(items, { id = "statusbar_reset", label = "恢复状态栏", icon = "undo" })
		end
		table.insert(items, "-")
		table.insert(items, {
			id = "toggle_inline",
			label = "在卡片中显示画面",
			checked = store.settings().inline,
		})
	elseif d.state == "off" then
		table.insert(items, { id = "rename", label = "重命名…", icon = "pen", keys = { "e" } })
		if d.platform == "android" then
			table.insert(items, { id = "start_window", label = "带独立窗口启动", icon = "monitor" })
			table.insert(items, { id = "start_wipe", label = "恢复出厂并启动", icon = "revert" })
		else
			table.insert(items, { id = "duplicate", label = "复制", icon = "copy" })
		end
	end
	if d.platform == "ios" then
		table.insert(items, { id = "viewer", label = "在 Xcode 模拟器窗口中打开", icon = "open" })
	end
	if d.path then
		table.insert(items, { id = "copy_path", label = "复制路径", icon = "clipboard" })
	end
	return N("menu", { key = "more", icon = "more", size = "sm", title = "更多操作", align = "end", items = items })
end

local function actions_row(d: types.Device): Node
	local row: { Node } = {}
	if d.state == "on" then
		table.insert(row, btn("关闭", "stop", { key = "stop", size = "sm", icon = "power", keys = { "s" } }))
		table.insert(row, btn("截图", "shot", { key = "shot", size = "sm", icon = "image", keys = { "p" } }))
		table.insert(row, btn(if d.platform == "android" then "安装 APK…" else "安装 App…", "install", {
			key = "install",
			size = "sm",
			icon = "download",
			keys = { "i" },
		}))
	elseif d.state == "off" then
		if d.platform == "android" and d.available then
			table.insert(row, btn("冷启动", "cold", { key = "cold", size = "sm", icon = "repeat", keys = { "c" } }))
		end
		if d.available then
			table.insert(row, btn(if d.platform == "android" then "清除数据" else "抹掉内容", "wipe", {
				key = "wipe",
				size = "sm",
				icon = "eraser",
				keys = { "w" },
			}))
		end
		table.insert(row, btn("删除", "delete", { key = "delete", size = "sm", icon = "trash", variant = "danger", keys = { "d" } }))
	end
	table.insert(row, more_menu(d))
	return N("row", { key = "actions", gap = "sm", wrap = true }, row)
end

local function primary(d: types.Device): Node?
	if not d.available then
		if d.platform == "android" then
			return btn("下载所需镜像", "fix_image", { key = "end", size = "sm", variant = "primary", icon = "download" })
		end
		return nil
	elseif d.state == "off" then
		return btn("启动", "start", { key = "end", size = "sm", variant = "primary", icon = "play", keys = { "enter" } })
	elseif d.state == "booting" then
		return btn("启动中", "noop", { key = "end", size = "sm", variant = "primary", busy = true })
	elseif d.state == "stopping" then
		return btn("关闭中", "noop", { key = "end", size = "sm", busy = true })
	end
	return btn("在旁边打开", "beside", {
		key = "end",
		size = "sm",
		variant = "primary",
		icon = "dock-right",
		keys = { "enter" },
		disabled = if bridge.base() == nil then "画面组件还没就绪" else false,
	})
end

local function detail(state: State, d: types.Device?, wide: boolean): Node
	-- Beside the list the card keeps a readable width; under it, it takes the whole row.
	local bounds = if wide then { min = { w = "44ch" }, max = { w = "60ch" } } else { min = nil, max = nil }
	if d == nil then
		return ui.card("没有选中设备", { muted("在列表中选择一台设备", "hint") }, {
			key = "detail",
			min = bounds.min,
			max = bounds.max,
		} :: any)
	end
	local children: { Node } = {}
	local props: { [string]: any } = {
		key = "detail",
		icon = platform_icon(d),
		meta = d.os,
		min = bounds.min,
		max = bounds.max,
	}
	local p = primary(d)
	if p then
		table.insert(children, p)
		props["end"] = "main.devices.detail.end"
	end
	local screen = screen_part(d)
	if screen then
		table.insert(children, screen)
	end
	local pend = store.pending(d.id)
	if d.state == "booting" then
		local since = if pend then pend.since else nil
		local label: { Span } = { span("正在启动 " .. d.name .. "…", "muted") }
		if since then
			table.insert(label, span("  " .. util.duration(tern.now() - since), "muted mono"))
		end
		local bar = ui.progress(nil, label)
		;(bar.p :: any).key = "boot"
		table.insert(children, bar)
	end
	table.insert(children, facts(d))
	table.insert(children, actions_row(d))
	return ui.card(d.name, children, props :: any)
end

local function devices_view(state: State): Node
	local d = selected(state)
	local list: { Node } = { filter_bar(state) }
	local ios_state = store.ios_state()
	if state.filter == "ios" and ios_state.error then
		table.insert(list, ui.card("读取 iOS 模拟器失败", {
			btn("重试", "refresh", { key = "end", size = "sm", icon = "repeat", keys = { "r" } }),
			ui.code(ios_state.error or ""),
		}, { key = "ioserr", tone = "error", icon = "warn", ["end"] = "main.devices.list.ioserr.end" }))
	end
	if #store.devices(nil) == 0 and (ios_state.loaded or not is_macos()) then
		table.insert(list, N("empty", {
			key = "table",
			icon = "vibrate",
			title = "还没有虚拟设备",
			text = "新建一台 Android 虚拟设备或 iOS 模拟器，就能在这里启动并直接操作它",
		}, {
			btn("新建设备", "new", { key = "new", variant = "primary", icon = "plus", keys = { "n" } }),
		}))
	elseif not ios_state.loaded and is_macos() and #store.devices(nil) == 0 then
		table.insert(list, N("skeleton", { key = "table", shape = "rows", rows = 5 }))
	else
		table.insert(list, device_table(state))
	end
	local wide = state.cx.cols >= 110
	return N(if wide then "row" else "col", { key = "devices", gap = "lg", align = "stretch" }, {
		N("col", { key = "list", grow = 1, basis = 0, gap = "sm" }, list),
		detail(state, d, wide),
	})
end

-- ---------------------------------------------------------------- images view

local function image_rows(state: State): { any }
	local rows: { any } = {}
	for _, img in shown_images(state) do
		local job = store.job_for(img.id)
		local act: any
		if job then
			act = { meter = { value = job.progress or 0, tone = "accent", title = job.sub or "下载中" } }
		elseif img.installed then
			act = { badge = { text = "已下载", tone = "success" } }
		else
			act = { button = { text = "下载", act = "download", icon = "download" } }
		end
		local label: { Span } = { span(img.version), span("  " .. img.tag_display, "muted") }
		if img.recommended then
			table.insert(label, span("  推荐", "accent"))
		end
		table.insert(rows, {
			id = img.id,
			menu = if img.installed then { "删除镜像" } else { "下载" },
			title = img.id,
			cells = {
				name = label,
				api = img.api_str,
				abi = { span(img.abi, "muted") },
				size = if img.size then util.size(img.size) else { span("—", "muted") },
				act = act,
			},
		})
	end
	return rows
end

local function android_images(state: State): { Node }
	local sdk = store.sdk()
	local list, err, loading = store.images()
	local out: { Node } = {}
	local about = "sdkmanager 管理的系统镜像 · " .. (if sdk.root then util.tilde(sdk.root) else "未找到 SDK")
	table.insert(out, N("row", { key = "abar", justify = "between", align = "center" }, {
		text({ span("Android 系统镜像", "strong"), span("   " .. about, "muted") }, "about"),
		N("row", { key = "end", gap = "sm", align = "center" }, {
			N("tabs", {
				key = "afilter",
				variant = "segmented",
				active = state.image_filter,
				items = {
					{ id = "common", label = "常用" },
					{ id = "all", label = "全部" },
					{ id = "installed", label = "已下载" },
				},
			}),
			btn("刷新列表", "reload_images", { key = "reload", icon = "repeat", size = "sm", busy = loading }),
		}),
	}))
	if sdk.root == nil then
		table.insert(out, N("empty", {
			key = "atable",
			icon = "mi-android",
			title = "未找到 Android SDK",
			text = "安装 Android Studio，或在「环境」里一键安装官方命令行工具",
		}, { btn("前往环境", "goto_setup", { key = "go", variant = "primary" }) }))
		return out
	end
	if err and sdk.sdkmanager == nil then
		table.insert(out, N("empty", {
			key = "anotice",
			variant = "inline",
			icon = "wrench",
			title = "需要 Android 命令行工具",
			text = "列出和下载系统镜像要用官方的 sdkmanager；下面只列出已下载的镜像",
		}, { btn("安装命令行工具", "setup:cmdline-tools", { key = "fix", variant = "primary", icon = "download" }) }))
	elseif err then
		table.insert(out, ui.card("获取可下载的镜像失败", {
			btn("重试", "reload_images", { key = "end", size = "sm", icon = "repeat" }),
			ui.code(err),
		}, { key = "aerr", tone = "error", icon = "warn", ["end"] = "main.images.aerr.end" }))
	end
	if loading and (list == nil or #list == 0) then
		table.insert(out, N("shimmer", { key = "atable", text = "正在通过 sdkmanager 获取可下载的镜像…" }))
		return out
	end
	table.insert(out, N("table", {
		key = "atable",
		selectable = true,
		selected = state.image_sel,
		empty = if state.image_filter == "installed" then "还没有下载任何系统镜像" else "没有可用的系统镜像",
		cols = {
			{ id = "name", head = "镜像", grow = 1, priority = 9 },
			{ id = "api", head = "API", align = "end", mono = true, priority = 8 },
			{ id = "abi", head = "ABI", priority = 2 },
			{ id = "size", head = "大小", align = "end", mono = true, priority = 5 },
			{ id = "act", head = "", align = "end", priority = 7 },
		} :: { any },
		rows = image_rows(state),
	}))
	if list and #list > 0 and loading then
		table.insert(out, muted("正在刷新列表…", "aloading"))
	end
	return out
end

local function ios_runtimes(): { Node }
	local out: { Node } = {}
	local x = store.xcode()
	local runtimes = store.runtimes()
	local job = store.job_for("setup:runtime-ios")
	table.insert(out, N("row", { key = "ibar", justify = "between", align = "center" }, {
		text({ span("iOS 运行时", "strong"), span("   由 Xcode 管理", "muted") }, "about"),
		btn("下载最新 iOS", "setup:runtime-ios", {
			key = "dl",
			icon = "download",
			size = "sm",
			busy = job ~= nil,
			disabled = if x and x.developer then false else "需要 Xcode",
		}),
	}))
	local rows: { any } = {}
	for _, r in runtimes do
		table.insert(rows, {
			id = r.id,
			title = r.error or r.id,
			cells = {
				name = { text = r.name, dot = if r.available then "success" else "error" },
				build = { span(r.build or "", "muted") },
				types = { span(tostring(#r.types) .. " 种设备", "muted") },
				state = if r.available then { span("可用", "muted") } else { span(r.error or "不可用", "error") },
			},
		})
	end
	table.insert(out, N("table", {
		key = "itable",
		empty = "没有安装 iOS 运行时",
		cols = {
			{ id = "name", head = "运行时", grow = 1, priority = 9 },
			{ id = "build", head = "版本号", mono = true, priority = 4 },
			{ id = "types", head = "支持", align = "end", priority = 3 },
			{ id = "state", head = "状态", priority = 6 },
		} :: { any },
		rows = rows,
	}))
	return out
end

local function images_view(state: State): Node
	store.load_images(false)
	local children = android_images(state)
	if is_macos() then
		table.insert(children, N("spacer", { key = "gap" }))
		for _, n in ios_runtimes() do
			table.insert(children, n)
		end
	end
	return N("col", { key = "images", gap = "sm" }, children)
end

-- ---------------------------------------------------------------- setup view

local ACTION_LABEL: { [string]: string } = {
	["cmdline-tools"] = "安装",
	["platform-tools"] = "安装",
	emulator = "安装",
	axe = "安装",
	["runtime-ios"] = "下载",
	bridge = "重试",
	sdk = "更改…",
}

local function setup_rows(rows: { SetupRow }): { any }
	local out: { any } = {}
	for _, r in rows do
		local job = if r.action then store.job_for("setup:" .. r.action) else nil
		local act: any = ""
		if job then
			act = { meter = { value = job.progress or 0, title = job.sub or job.title } }
		elseif r.action and (not r.ok or r.action == "sdk") then
			act = {
				button = {
					text = ACTION_LABEL[r.action] or "修复",
					act = "setup:" .. r.action,
					variant = if r.ok then "default" else "primary",
				},
			}
		end
		table.insert(out, {
			id = r.id,
			cells = {
				item = { text = r.label, dot = if r.ok then "success" else "warning" },
				detail = { span(r.detail, if r.ok then "muted" else "warning") },
				act = act,
			},
		})
	end
	return out
end

local function setup_table(key: string, rows: { any }): Node
	return N("table", {
		key = key,
		cols = {
			{ id = "item", head = "项目", priority = 9 },
			{ id = "detail", head = "详情", grow = 1, truncate = "middle", priority = 7 },
			{ id = "act", head = "", align = "end", priority = 8 },
		} :: { any },
		rows = rows,
	})
end

local function ios_setup(): { SetupRow }
	local x = store.xcode()
	if x == nil then
		return { { id = "xcode", label = "Xcode", ok = false, detail = "正在检测…", action = nil } }
	end
	local n_runtime = 0
	for _, r in store.runtimes() do
		if r.available and r.platform == "iOS" then
			n_runtime += 1
		end
	end
	local rows: { SetupRow } = {
		{
			id = "xcode",
			label = "Xcode",
			ok = x.developer ~= nil,
			detail = if x.developer
				then (x.version or "Xcode") .. (if x.build then " (" .. x.build .. ")" else "") .. " · " .. util.tilde(x.developer)
				else "未安装：从 App Store 安装 Xcode",
			action = nil,
		},
		{
			id = "simctl",
			label = "模拟器服务 simctl",
			ok = x.simctl,
			detail = if x.simctl then "可用" else "xcrun simctl 不可用：打开一次 Xcode 完成组件安装",
			action = nil,
		},
		{
			id = "runtime",
			label = "iOS 运行时",
			ok = n_runtime > 0,
			detail = if n_runtime > 0 then tostring(n_runtime) .. " 个可用" else "没有可用的 iOS 运行时",
			action = if n_runtime > 0 then nil else "runtime-ios",
		},
		{
			id = "axe",
			label = "AXe（实时画面与触控）",
			ok = x.axe ~= nil,
			detail = if x.axe
				then "v" .. (x.axe_version or "?") .. " · " .. util.tilde(x.axe)
				elseif x.brew then "未安装：用 Homebrew 安装 cameroncooke/axe/axe"
				else "未安装：需要先安装 Homebrew（brew.sh）",
			action = if x.axe == nil and x.brew then "axe" else nil,
		},
		{
			id = "viewer",
			label = "模拟器窗口",
			ok = true,
			detail = if x.viewer then util.tilde(x.viewer) else "未找到（不影响在 Tern 里显示画面）",
			action = nil,
		},
	}
	return rows
end

local function bridge_row(): SetupRow
	local status = bridge.status()
	local detail: string
	if status == "ready" then
		detail = "运行中 · " .. (bridge.base() or "")
	elseif status == "building" then
		detail = "正在构建（首次约 1–3 分钟）…"
	elseif status == "starting" then
		detail = "正在启动…"
	elseif status == "error" then
		detail = bridge.error() or "出错了"
	else
		detail = if bridge.binary() then "已就绪，有设备运行时自动启动" else "首次显示画面时自动构建（需要 Rust 工具链）"
	end
	return {
		id = "bridge",
		label = "画面组件 sims-bridge",
		ok = status ~= "error",
		detail = detail,
		action = if status == "error" or (status == "off" and bridge.binary() == nil) then "bridge" else nil,
	}
end

local function prefs(): Node
	local s = store.settings()
	return N("col", { key = "prefs", gap = "sm" }, {
		N("switch", {
			key = "inline",
			label = "在设备卡片里显示画面",
			hint = "运行中的设备直接在控制台里显示并可触控；关掉后只在旁边的浏览器面板里显示",
			on = s.inline,
		}),
		N("switch", {
			key = "window",
			label = "Android 模拟器同时打开独立窗口",
			hint = "默认隐藏模拟器自己的窗口，只在 Tern 里显示画面",
			on = s.window,
		}),
		N("field", { key = "shots", label = "截图保存到", variant = "row" }, {
			N("row", { key = "ctl", gap = "sm", align = "center" }, {
				text({ ui.path(s.shot_dir) }, "path"),
				btn("更改…", "prompt:shots", { key = "change", size = "sm" }),
			}),
		}),
	})
end

local function setup_view(_state: State): Node
	local sdk = store.sdk()
	local rows = android.setup(sdk)
	local children: { Node } = {
		text({ span("Android", "strong"), span("   SDK、命令行工具与模拟器", "muted") }, "ahead"),
		setup_table("atable", setup_rows(rows)),
	}
	if is_macos() then
		table.insert(children, text({ span("iOS", "strong"), span("   Xcode 模拟器", "muted") }, "ihead"))
		table.insert(children, setup_table("itable", setup_rows(ios_setup())))
	end
	table.insert(children, text({ span("画面", "strong"), span("   把设备画面实时投到 Tern 里", "muted") }, "bhead"))
	table.insert(children, setup_table("btable", setup_rows({ bridge_row() })))
	table.insert(children, text({ span("偏好设置", "strong") }, "phead"))
	table.insert(children, prefs())
	return N("col", { key = "setup", gap = "sm" }, children)
end

-- ---------------------------------------------------------------- dock

local function confirm_strip(c: Confirm): Node
	local head_text: string
	local sentence: string
	local action: string
	if c.what == "delete" then
		head_text = "删除 " .. c.name .. "？"
		sentence = "设备和它的全部数据、快照都会被删除，无法恢复。"
		action = "删除"
	elseif c.what == "wipe" then
		head_text = "把 " .. c.name .. " 恢复出厂状态？"
		sentence = "设备里安装的应用、数据和设置都会被清除。"
		action = "清除"
	else
		head_text = "删除系统镜像 " .. c.name .. "？"
		sentence = "使用它的设备将无法启动，需要时可以重新下载。"
		action = "删除"
	end
	return ui.card(head_text, {
		N("row", { key = "end", gap = "sm" }, {
			btn("取消", "confirm_cancel", { key = "cancel", variant = "quiet", keys = { "esc" } }),
			btn(action, "confirm_go", { key = "go", variant = "danger", keys = { "enter" } }),
		}),
		muted(sentence, "what"),
	}, { key = "confirm", tone = "error", icon = "trash", ["end"] = "dock.confirm.end" })
end

local function job_row(j: store.Job): Node
	local label: { Span } = { span(j.title) }
	if j.status == "failed" then
		label = { span(j.title, "error"), span("  " .. (j.error or "失败"), "muted") }
	elseif j.status == "done" then
		label = { span(j.title), span("  完成", "success") }
	elseif j.status == "cancelled" then
		label = { span(j.title), span("  已取消", "muted") }
	elseif j.sub then
		table.insert(label, span("  " .. j.sub, "muted"))
	end
	local parts: { Node } = {}
	if j.status == "running" then
		local bar = ui.progress(j.progress, label)
		;(bar.p :: any).key = "bar"
		;(bar.p :: any).grow = 1
		table.insert(parts, bar)
		if j.cancel then
			table.insert(parts, btn("取消", "job_cancel=" .. tostring(j.id), { key = "x", size = "sm", variant = "quiet" }))
		end
	else
		local t = text(label, "label")
		;(t.p :: any).grow = 1
		table.insert(parts, N("icon", {
			key = "ic",
			name = if j.status == "failed" then "x-circle" elseif j.status == "done" then "check" else "slash",
			tone = if j.status == "failed" then "error" elseif j.status == "done" then "success" else "muted",
		}))
		table.insert(parts, t)
		table.insert(parts, btn("", "job_dismiss=" .. tostring(j.id), { key = "x", size = "sm", variant = "quiet", icon = "x", title = "关闭" }))
	end
	return N("row", { key = "job" .. tostring(j.id), gap = "sm", align = "center" }, parts)
end

local LEGEND: { [string]: { { any } } } = {
	-- r and n show on the head's buttons.
	devices = {
		{ { "enter" }, "启动 / 打开画面" },
		{ { "s" }, "关闭" },
		{ { "1", "2", "3" }, "筛选" },
		{ { "tab" }, "切换视图" },
	},
	images = {
		{ { "up", "down" }, "选择" },
		{ { "enter" }, "下载" },
		{ { "r" }, "刷新列表" },
		{ { "tab" }, "切换视图" },
	},
	setup = {
		{ { "r" }, "重新检测" },
		{ { "tab" }, "切换视图" },
	},
}

local function legend(state: State): Node
	local spans: { Span } = {}
	for _, entry in LEGEND[state.view] do
		for _, k in entry[1] do
			table.insert(spans, span(k, "key"))
		end
		table.insert(spans, span(" " .. entry[2] .. "   ", "muted"))
	end
	return text(spans, "legend")
end

local function dock(state: State): Node
	local children: { Node } = {}
	if state.confirm then
		table.insert(children, confirm_strip(state.confirm))
	end
	local jobs: { Node } = {}
	for _, j in store.jobs() do
		table.insert(jobs, job_row(j))
	end
	if #jobs > 0 then
		table.insert(children, N("col", { key = "jobs", gap = "xs" }, jobs))
	end
	table.insert(children, legend(state))
	return N("col", { gap = "sm" }, children)
end

-- ---------------------------------------------------------------- sheets

local FAMILY_LABEL: { [string]: string } = {
	phone = "手机",
	tablet = "平板",
	foldable = "折叠屏",
	wear = "穿戴设备",
	tv = "电视",
	auto = "汽车",
	desktop = "桌面",
}

local RAM_OPTIONS = {
	{ value = "0", label = "默认" },
	{ value = "2048", label = "2 GB" },
	{ value = "3072", label = "3 GB" },
	{ value = "4096", label = "4 GB" },
	{ value = "6144", label = "6 GB" },
	{ value = "8192", label = "8 GB" },
}

local STORAGE_OPTIONS = {
	{ value = "0", label = "默认" },
	{ value = "8", label = "8 GB" },
	{ value = "16", label = "16 GB" },
	{ value = "32", label = "32 GB" },
	{ value = "64", label = "64 GB" },
}

local function find_profile(id: string?): types.Profile?
	for _, p in all_profiles() do
		if p.id == id then
			return p
		end
	end
	return nil
end

local function find_image(id: string?): types.Image?
	for _, img in all_images() do
		if img.id == id then
			return img
		end
	end
	return nil
end

-- Images that suit a profile: the same family (phones, tablets and foldables share phone images).
local function images_for(profile: types.Profile?): { types.Image }
	local fam = if profile then profile.family else "phone"
	if fam == "tablet" or fam == "foldable" then
		fam = "phone"
	end
	local out: { types.Image } = {}
	for _, img in all_images() do
		if img.family == fam then
			table.insert(out, img)
		end
	end
	return out
end

local function pick_image(profile: types.Profile?, current: string?): string?
	local list = images_for(profile)
	for _, img in list do
		if img.id == current then
			return current
		end
	end
	for _, img in list do
		if img.recommended then
			return img.id
		end
	end
	for _, img in list do
		if img.installed then
			return img.id
		end
	end
	return if #list > 0 then list[1].id else nil
end

local function pick_profile(current: string?): string?
	local list = all_profiles()
	for _, p in list do
		if p.id == current then
			return current
		end
	end
	for _, p in list do
		if p.featured and p.family == "phone" then
			return p.id
		end
	end
	return if #list > 0 then list[1].id else nil
end

-- "Pixel 8 API 35" → "Pixel_8_API_35".
local function avd_id(display: string): string
	local s = string.gsub(util.trim(display), "[^%w%._%-]+", "_")
	s = string.gsub(s, "_+", "_")
	s = string.gsub(s, "^_+", "")
	s = string.gsub(s, "_+$", "")
	return if s == "" then "Device" else s
end

-- Keeps an untouched name in step with the chosen profile and image.
local function derive_android_name(sh: AndroidSheet)
	if sh.touched then
		return
	end
	local p = find_profile(sh.profile)
	local img = find_image(sh.image)
	local base = if p then p.name else "Android"
	if img then
		base ..= " API " .. img.api_str
	end
	-- Unique among existing AVD names.
	local taken: { [string]: boolean } = {}
	for _, d in store.devices("android") do
		taken[avd_name(d)] = true
	end
	local name = base
	local n = 2
	while taken[avd_id(name)] do
		name = base .. " (" .. tostring(n) .. ")"
		n += 1
	end
	sh.name = new_field(name)
end

local function sync_android_sheet(sh: AndroidSheet)
	sh.profile = pick_profile(sh.profile)
	sh.image = pick_image(find_profile(sh.profile), sh.image)
	derive_android_name(sh)
end

local function ios_types_for(runtime_id: string?): { types.DeviceType }
	local supported: { [string]: boolean }? = nil
	for _, r in store.runtimes() do
		if r.id == runtime_id then
			supported = {}
			for _, t in r.types do
				(supported :: { [string]: boolean })[t] = true
			end
		end
	end
	local out: { types.DeviceType } = {}
	for _, t in store.dtypes() do
		if (t.family == "iphone" or t.family == "ipad") and (supported == nil or supported[t.id]) then
			table.insert(out, t)
		end
	end
	return out
end

local function ios_runtime_list(): { types.Runtime }
	local out: { types.Runtime } = {}
	for _, r in store.runtimes() do
		if r.platform == "iOS" and r.available then
			table.insert(out, r)
		end
	end
	return out
end

local function sync_ios_sheet(sh: IosSheet)
	local runtimes = ios_runtime_list()
	local ok_rt = false
	for _, r in runtimes do
		if r.id == sh.runtime then
			ok_rt = true
		end
	end
	if not ok_rt then
		-- Newest first: prefer the runtime supporting the most device types (the general one).
		local best: types.Runtime? = nil
		for _, r in runtimes do
			if best == nil or util.natural(r.version) > util.natural(best.version)
				or (r.version == best.version and #r.types > #best.types) then
				best = r
			end
		end
		sh.runtime = if best then best.id else nil
	end
	local list = ios_types_for(sh.runtime)
	local ok_t = false
	for _, t in list do
		if t.id == sh.dtype then
			ok_t = true
		end
	end
	if not ok_t then
		local pick: types.DeviceType? = nil
		for _, t in list do
			if t.family == "iphone" then
				pick = t
			end
		end
		sh.dtype = if pick then pick.id elseif #list > 0 then list[1].id else nil
	end
	if not sh.touched then
		local tname = "iPhone"
		for _, t in list do
			if t.id == sh.dtype then
				tname = t.name
			end
		end
		local names: { string } = {}
		for _, d in store.devices("ios") do
			table.insert(names, d.name)
		end
		sh.name = new_field(ios.default_name(tname, names))
	end
end

local function open_sheet(state: State, kind: "android" | "ios")
	state.prompt = nil
	state.confirm = nil
	if kind == "android" then
		store.load_profiles()
		store.load_images(false)
		local sh: AndroidSheet = {
			kind = "android",
			profile = nil,
			image = nil,
			ram = "0",
			storage = "0",
			name = new_field(""),
			touched = false,
			error = nil,
		}
		sync_android_sheet(sh)
		state.sheet = sh
	else
		local sh: IosSheet = { kind = "ios", dtype = nil, runtime = nil, name = new_field(""), touched = false, error = nil }
		sync_ios_sheet(sh)
		state.sheet = sh
	end
	frame_focus(state.cx, SHEET_NAME_ID)
end

local function close_sheet(state: State)
	state.sheet = nil
	frame_focus(state.cx, nil)
end

local function platform_switch(kind: string): Node
	local items: { any } = { { id = "android", label = "Android" } }
	if is_macos() then
		table.insert(items, { id = "ios", label = "iPhone / iPad" })
	end
	return N("tabs", { key = "end", variant = "segmented", active = kind, items = items })
end

local function sheet_foot(label: string, disabled: (string | boolean)?, icon: string?): Node
	return N("row", { key = "foot", justify = "end", gap = "sm" }, {
		btn("取消", "sheet_cancel", { key = "cancel", variant = "quiet", keys = { "esc" } }),
		btn(label, "sheet_submit", {
			key = "submit",
			variant = "primary",
			keys = { "enter" },
			icon = icon or "plus",
			disabled = disabled or false,
		}),
	})
end

local function android_sheet_check(sh: AndroidSheet): string?
	local sdk = store.sdk()
	if sdk.root == nil then
		return "未找到 Android SDK"
	elseif sdk.avdmanager == nil then
		return "需要先安装 Android 命令行工具"
	elseif sh.profile == nil then
		return "选择设备型号"
	elseif sh.image == nil then
		return "选择系统镜像"
	end
	return android.validate_name(sdk, avd_id(sh.name.text))
end

local function android_sheet(sh: AndroidSheet): Node
	local sdk = store.sdk()
	local children: { Node } = { platform_switch("android") }
	local _, perr, ploading = store.profiles()
	local _, ierr, iloading = store.images()
	if sdk.root == nil then
		table.insert(children, N("empty", {
			key = "nosdk",
			icon = "mi-android",
			title = "未找到 Android SDK",
			text = "安装 Android Studio，或在「环境」里一键安装官方命令行工具后再新建设备",
		}, { btn("前往环境", "goto_setup", { key = "go", variant = "primary" }) }))
		table.insert(children, sheet_foot("创建", "未找到 Android SDK"))
		return N("overlay", {
			key = "sheet",
			icon = "mi-android",
			head = "新建 Android 虚拟设备",
			modal = true,
			size = "lg",
			["end"] = "layer.sheet.end",
			foot = "layer.sheet.foot",
		}, children)
	end
	if sdk.avdmanager == nil then
		table.insert(children, N("empty", {
			key = "notools",
			variant = "inline",
			icon = "wrench",
			title = "需要 Android 命令行工具",
			text = "创建设备和下载镜像使用官方的 avdmanager 与 sdkmanager",
		}, {
			btn("安装命令行工具", "setup:cmdline-tools", {
				key = "fix",
				icon = "download",
				busy = store.job_for("setup:cmdline-tools") ~= nil,
			}),
		}))
	end
	-- Device profile.
	local popts: { any } = {}
	local featured: { any } = {}
	for _, p in all_profiles() do
		local detail: string? = nil
		if p.screen then
			detail = (if p.screen.inches then string.format("%.1f″ · ", p.screen.inches) else "")
				.. tostring(p.screen.w)
				.. "×"
				.. tostring(p.screen.h)
		end
		local opt = { value = p.id, label = p.name, detail = detail, group = FAMILY_LABEL[p.family] or p.family }
		if p.featured then
			table.insert(featured, { value = p.id, label = p.name, detail = detail, group = "常用" })
		else
			table.insert(popts, opt)
		end
	end
	for i = #featured, 1, -1 do
		table.insert(popts, 1, featured[i])
	end
	local prof = find_profile(sh.profile)
	local phint: string? = perr
	if prof and prof.screen then
		phint = (prof.oem ~= "" and prof.oem .. " · " or "") .. (screen_text({ w = prof.screen.w, h = prof.screen.h, dpi = prof.screen.dpi }) or "")
	end
	table.insert(children, N("field", { key = "profile", label = "设备型号", hint = phint }, {
		N("select", {
			key = "select",
			value = sh.profile,
			options = popts,
			placeholder = if ploading then "正在读取设备型号…" else "选择设备型号",
			disabled = if ploading and #popts == 0 then "正在读取" else false,
		}),
	}))
	-- System image.
	local iopts: { any } = {}
	local avail: { any } = {}
	for _, img in images_for(prof) do
		local label = img.version .. " · " .. img.tag_display
		if img.installed then
			table.insert(iopts, {
				value = img.id,
				label = label,
				detail = "API " .. img.api_str .. (if img.recommended then " · 推荐" else ""),
				group = "已下载",
			})
		else
			table.insert(avail, {
				value = img.id,
				label = label,
				detail = (if img.recommended then "推荐 · " else "") .. (if img.size then util.size(img.size) else "API " .. img.api_str),
				group = "可下载",
			})
		end
	end
	for _, o in avail do
		table.insert(iopts, o)
	end
	local img = find_image(sh.image)
	local ihint: string? = nil
	if img then
		ihint = if img.installed then "已下载 · " .. img.abi else "需要下载" .. (if img.size then " " .. util.size(img.size) else "") .. " · " .. img.abi
	elseif ierr then
		ihint = ierr
	end
	table.insert(children, N("field", { key = "image", label = "系统镜像", hint = ihint }, {
		N("select", {
			key = "select",
			value = sh.image,
			options = iopts,
			placeholder = if iloading then "正在获取镜像列表…" else "选择系统镜像",
			empty = if iloading then "正在获取镜像列表…" else "没有适合这个型号的镜像",
		}),
	}))
	-- Name.
	local id = avd_id(sh.name.text)
	local err = sh.error or android.validate_name(sdk, id)
	table.insert(children, N("field", {
		key = "name",
		label = "名称",
		hint = "AVD 名称：" .. id,
		error = if sh.name.text ~= "" then err else nil,
	}, {
		N("input", { key = "input", text = sh.name.text, cursor = field.utf16_cursor(sh.name), placeholder = "设备名称", variant = "field" }),
	}))
	-- Hardware.
	table.insert(children, N("row", { key = "hw", gap = "md" }, {
		N("field", { key = "ram", label = "内存", grow = 1, basis = 0 }, {
			N("select", { key = "select", value = sh.ram, options = RAM_OPTIONS }),
		}),
		N("field", { key = "storage", label = "内部存储", grow = 1, basis = 0 }, {
			N("select", { key = "select", value = sh.storage, options = STORAGE_OPTIONS }),
		}),
	}))
	local needs_download = img ~= nil and not img.installed
	if needs_download then
		table.insert(children, text({
			span("下载系统镜像即表示接受 ", "muted"),
			ui.link("Android SDK 许可协议", "https://developer.android.com/studio/terms"),
			span("。下载在后台进行，完成后自动创建设备。", "muted"),
		}, "license"))
	end
	local check = android_sheet_check(sh)
	table.insert(children, sheet_foot(if needs_download then "下载并创建" else "创建", check or false, if needs_download then "download" else "plus"))
	return N("overlay", {
		key = "sheet",
		icon = "mi-android",
		head = "新建 Android 虚拟设备",
		meta = "与 Android Studio 共用",
		modal = true,
		size = "lg",
		["end"] = "layer.sheet.end",
		foot = "layer.sheet.foot",
	}, children)
end

local function ios_sheet_check(sh: IosSheet): string?
	if sh.runtime == nil then
		return "没有可用的 iOS 运行时"
	elseif sh.dtype == nil then
		return "选择设备类型"
	elseif util.trim(sh.name.text) == "" then
		return "填写名称"
	end
	return nil
end

local function ios_sheet(sh: IosSheet): Node
	local children: { Node } = { platform_switch("ios") }
	local runtimes = ios_runtime_list()
	if #runtimes == 0 then
		table.insert(children, N("empty", {
			key = "nort",
			icon = "download",
			title = "没有可用的 iOS 运行时",
			text = "先下载一个 iOS 运行时（由 Xcode 提供，约 8 GB）",
		}, {
			btn("下载最新 iOS", "setup:runtime-ios", {
				key = "dl",
				variant = "primary",
				icon = "download",
				busy = store.job_for("setup:runtime-ios") ~= nil,
			}),
		}))
	end
	local topts: { any } = {}
	for _, t in ios_types_for(sh.runtime) do
		table.insert(topts, { value = t.id, label = t.name, group = if t.family == "ipad" then "iPad" else "iPhone" })
	end
	-- iPhones first, newest (last listed by simctl) first within each group.
	local ordered: { any } = {}
	for _, group in { "iPhone", "iPad" } do
		for i = #topts, 1, -1 do
			if topts[i].group == group then
				table.insert(ordered, topts[i])
			end
		end
	end
	table.insert(children, N("field", { key = "dtype", label = "设备类型" }, {
		N("select", { key = "select", value = sh.dtype, options = ordered, placeholder = "选择设备类型" }),
	}))
	local ropts: { any } = {}
	for _, r in runtimes do
		table.insert(ropts, { value = r.id, label = r.name, detail = r.build })
	end
	table.insert(children, N("field", { key = "runtime", label = "系统版本" }, {
		N("select", { key = "select", value = sh.runtime, options = ropts, placeholder = "选择系统版本" }),
	}))
	table.insert(children, N("field", { key = "name", label = "名称", error = sh.error }, {
		N("input", { key = "input", text = sh.name.text, cursor = field.utf16_cursor(sh.name), placeholder = "模拟器名称", variant = "field" }),
	}))
	table.insert(children, sheet_foot("创建", ios_sheet_check(sh) or false))
	return N("overlay", {
		key = "sheet",
		icon = "vibrate",
		head = "新建 iOS 模拟器",
		meta = "Xcode",
		modal = true,
		size = "lg",
		["end"] = "layer.sheet.end",
		foot = "layer.sheet.foot",
	}, children)
end

local PROMPTS: { [string]: { head: string, label: string, hint: string, placeholder: string, submit: string, icon: string } } = {
	rename = { head = "重命名", label = "新名称", hint = "只改显示名称", placeholder = "名称", submit = "重命名", icon = "pen" },
	install = {
		head = "安装应用",
		label = "文件路径",
		hint = "Android：.apk 文件；iOS：模拟器版本的 .app（支持 ~ 和相对当前目录的路径）",
		placeholder = "~/project/app/build/outputs/apk/debug/app-debug.apk",
		submit = "安装",
		icon = "download",
	},
	url = { head = "在设备上打开链接", label = "链接", hint = "网页地址或应用的 Deep Link", placeholder = "https://example.com", submit = "打开", icon = "link" },
	sdk = {
		head = "Android SDK 位置",
		label = "文件夹",
		hint = "留空则自动检测（ANDROID_HOME、Android Studio 设置、默认位置）",
		placeholder = "~/Library/Android/sdk",
		submit = "保存",
		icon = "folder",
	},
	shots = { head = "截图保存位置", label = "文件夹", hint = "设备截图以 PNG 保存到这里", placeholder = "~/Desktop", submit = "保存", icon = "folder" },
}

local function open_prompt(state: State, what: "rename" | "install" | "url" | "sdk" | "shots", target: string?, initial: string)
	state.sheet = nil
	state.confirm = nil
	state.prompt = { what = what, target = target, input = new_field(initial), error = nil }
	frame_focus(state.cx, PROMPT_ID)
end

local function close_prompt(state: State)
	state.prompt = nil
	frame_focus(state.cx, nil)
end

local function prompt_view(p: Prompt): Node
	local spec = PROMPTS[p.what]
	local d = store.device(p.target)
	return N("overlay", {
		key = "prompt",
		icon = spec.icon,
		head = spec.head,
		meta = if d then d.name else nil,
		modal = true,
		size = "md",
		foot = "layer.prompt.foot",
		actions = { outside = "prompt_cancel" },
	}, {
		N("field", { key = "value", label = spec.label, hint = spec.hint, error = p.error }, {
			N("input", {
				key = "input",
				text = p.input.text,
				cursor = field.utf16_cursor(p.input),
				placeholder = spec.placeholder,
				variant = "field",
			}),
		}),
		N("row", { key = "foot", justify = "end", gap = "sm" }, {
			btn("取消", "prompt_cancel", { key = "cancel", variant = "quiet", keys = { "esc" } }),
			btn(spec.submit, "prompt_submit", { key = "submit", variant = "primary", keys = { "enter" } }),
		}),
	})
end

local function layer(state: State): Node?
	local sh = state.sheet
	if sh then
		if sh.kind == "android" then
			sync_android_sheet(sh :: AndroidSheet)
			return N("col", {}, { android_sheet(sh :: AndroidSheet) })
		end
		sync_ios_sheet(sh :: IosSheet)
		return N("col", {}, { ios_sheet(sh :: IosSheet) })
	end
	if state.prompt then
		return N("col", {}, { prompt_view(state.prompt) })
	end
	return nil
end

-- ---------------------------------------------------------------- actions

local function submit_sheet(state: State)
	local sh = state.sheet
	if sh == nil then
		return
	end
	local cx = state.cx
	if sh.kind == "android" then
		local a = sh :: AndroidSheet
		local check = android_sheet_check(a)
		if check then
			a.error = check
			return
		end
		local img = find_image(a.image)
		if img == nil then
			return
		end
		local spec: types.AvdSpec = {
			name = avd_id(a.name.text),
			display = util.trim(a.name.text),
			image = img.id,
			device = a.profile or "",
			ram_mb = if a.ram ~= "0" then tonumber(a.ram) else nil,
			storage_gb = if a.storage ~= "0" then tonumber(a.storage) else nil,
		}
		close_sheet(state)
		state.filter = if state.filter == "ios" then "all" else state.filter
		store.create_android(cx, spec, img, function(id)
			if id then
				state.selected = id
				state.view = "devices"
				cx:render()
			end
		end)
	else
		local i = sh :: IosSheet
		local check = ios_sheet_check(i)
		if check then
			i.error = check
			return
		end
		local name = util.trim(i.name.text)
		close_sheet(state)
		state.filter = if state.filter == "android" then "all" else state.filter
		store.create_ios(cx, name, i.dtype or "", i.runtime or "", function(id)
			if id then
				state.selected = id
				state.view = "devices"
				cx:render()
			end
		end)
	end
end

local function submit_prompt(state: State)
	local p = state.prompt
	if p == nil then
		return
	end
	local value = util.trim(p.input.text)
	local cx = state.cx
	if p.what == "rename" then
		if value == "" then
			p.error = "名称不能为空"
			return
		end
		store.rename(cx, p.target or "", value)
	elseif p.what == "install" then
		if value == "" then
			p.error = "填写文件路径"
			return
		end
		local path = util.expand(value)
		if not string.match(path, "^/") and cx.cwd then
			path = util.join(cx.cwd, path)
		end
		if not util.exists(path) then
			p.error = "找不到 " .. util.tilde(path)
			return
		end
		store.install(cx, p.target or "", path)
	elseif p.what == "url" then
		if value == "" then
			p.error = "填写链接"
			return
		end
		store.open_url(cx, p.target or "", value)
	elseif p.what == "sdk" then
		if value ~= "" and not util.exists(util.expand(value)) then
			p.error = "文件夹不存在"
			return
		end
		store.set_setting("sdk_root", if value == "" then nil else util.expand(value))
	elseif p.what == "shots" then
		if value == "" then
			p.error = "填写文件夹"
			return
		end
		store.set_setting("shot_dir", util.expand(value))
	end
	close_prompt(state)
end

local function ask_confirm(state: State, what: "delete" | "wipe" | "delete_image", target: string, name: string)
	state.confirm = { what = what, target = target, name = name }
end

local function run_confirm(state: State)
	local c = state.confirm
	if c == nil then
		return
	end
	state.confirm = nil
	if c.what == "delete" then
		store.delete(state.cx, c.target)
	elseif c.what == "wipe" then
		store.wipe(state.cx, c.target)
	else
		local img = find_image(c.target)
		if img then
			store.delete_image(state.cx, img)
		end
	end
end

local function open_beside(state: State, d: types.Device)
	local url = bridge.url(d.id, false)
	if url == nil then
		state.cx:toast("info", "画面还没就绪", if bridge.status() == "building" then "正在构建画面组件" else "稍等片刻再试")
		return
	end
	state.cx:open(url)
end

-- The selected device's main action: start it, or show its screen.
local function primary_action(state: State)
	local d = selected(state)
	if d == nil then
		return
	end
	if d.state == "off" and d.available then
		store.start(state.cx, d.id, nil)
	elseif d.state == "on" then
		open_beside(state, d)
	end
end

local function fix_image(state: State, d: types.Device)
	local cfg = android.config(store.sdk(), avd_name(d))
	local sysdir = if cfg then cfg["image.sysdir.1"] else nil
	if sysdir == nil then
		state.cx:toast("error", "读不到这台设备使用的系统镜像")
		return
	end
	local pkg = string.gsub(string.gsub(sysdir, "/+$", ""), "/", ";")
	local api_str = string.match(pkg, "android%-([^;]+)") or "?"
	local img: types.Image = {
		id = pkg,
		api = tonumber(string.match(api_str, "^%d+") or "") or 0,
		api_str = api_str,
		tag = string.match(pkg, "^[^;]+;[^;]+;([^;]+)") or "",
		tag_display = d.tag or "",
		abi = d.abi or "",
		version = d.os,
		installed = false,
		family = d.family,
	}
	store.download_image(state.cx, img, function(ok)
		if ok then
			store.refresh()
		end
	end)
end

-- One device action by name (buttons, row menus, the more menu and keys share these).
local function device_action(state: State, act: string, id: string?)
	local d = if id then store.device(id) else selected(state)
	if d == nil then
		return
	end
	local cx = state.cx
	if act == "start" or act == "启动" then
		store.start(cx, d.id, nil)
	elseif act == "cold" or act == "冷启动" then
		store.start(cx, d.id, { cold = true })
	elseif act == "start_window" then
		store.start(cx, d.id, { window = true })
	elseif act == "start_wipe" then
		store.start(cx, d.id, { wipe = true, cold = true })
	elseif act == "stop" or act == "关闭" then
		store.stop(cx, d.id)
	elseif act == "beside" or act == "在旁边打开" then
		open_beside(state, d)
	elseif act == "shot" or act == "截图" then
		store.screenshot(cx, d.id)
	elseif act == "install" then
		if d.state == "on" then
			open_prompt(state, "install", d.id, "")
		end
	elseif act == "url" then
		if d.state == "on" then
			open_prompt(state, "url", d.id, "")
		end
	elseif act == "rename" or act == "重命名" then
		if d.state == "off" or d.platform == "android" then
			open_prompt(state, "rename", d.id, d.name)
		end
	elseif act == "wipe" or act == "清除数据" or act == "抹掉内容" then
		if d.state == "off" then
			ask_confirm(state, "wipe", d.id, d.name)
		end
	elseif act == "delete" or act == "删除" then
		if d.state == "off" then
			ask_confirm(state, "delete", d.id, d.name)
		else
			cx:toast("info", "先关闭 " .. d.name .. " 再删除")
		end
	elseif act == "duplicate" or act == "复制" then
		store.duplicate(cx, d.id)
	elseif act == "dark" then
		store.set_dark(cx, d.id, true)
	elseif act == "light" then
		store.set_dark(cx, d.id, false)
	elseif act == "statusbar_clean" then
		store.status_bar(cx, d.id, true)
	elseif act == "statusbar_reset" then
		store.status_bar(cx, d.id, false)
	elseif act == "viewer" then
		store.open_viewer(cx, d.id)
	elseif act == "copy_path" then
		if d.path then
			cx:copy(d.path)
			cx:toast("success", "已复制路径", util.tilde(d.path))
		end
	elseif act == "toggle_inline" then
		store.set_setting("inline", not store.settings().inline)
	elseif act == "fix_image" then
		fix_image(state, d)
	end
end

local function new_device(state: State)
	local kind: "android" | "ios" = "android"
	if state.filter == "ios" or (state.filter == "all" and store.sdk().root == nil and is_macos()) then
		kind = "ios"
	end
	open_sheet(state, kind)
end

local function setup_action(state: State, action: string)
	if action == "sdk" then
		open_prompt(state, "sdk", nil, store.settings().sdk_root or "")
	elseif action == "shots" then
		open_prompt(state, "shots", nil, util.tilde(store.settings().shot_dir))
	else
		store.setup_action(state.cx, action)
	end
end

-- ---------------------------------------------------------------- events

local function ends(id: string?, suffix: string): boolean
	return id ~= nil and util.ends(id, suffix)
end

local function on_event(state: State, ev: UiEvent)
	local cx = state.cx
	local act = ev.act
	-- Sheets first: their selects and inputs.
	local sh = state.sheet
	if sh and ev.id and util.starts(ev.id, "layer.sheet") then
		if ev.ev == "select" and ev.id == "layer.sheet.end" then
			if ev.item ~= sh.kind and (ev.item == "android" or ev.item == "ios") then
				open_sheet(state, if ev.item == "ios" then "ios" else "android")
			end
			return
		end
		if ev.ev == "change" and type(ev.value) == "string" then
			if sh.kind == "android" then
				local a = sh :: AndroidSheet
				if ends(ev.id, ".profile.select") then
					a.profile = ev.value
				elseif ends(ev.id, ".image.select") then
					a.image = ev.value
				elseif ends(ev.id, ".ram.select") then
					a.ram = ev.value
				elseif ends(ev.id, ".storage.select") then
					a.storage = ev.value
				end
				a.error = nil
				sync_android_sheet(a)
			else
				local i = sh :: IosSheet
				if ends(ev.id, ".dtype.select") then
					i.dtype = ev.value
				elseif ends(ev.id, ".runtime.select") then
					i.runtime = ev.value
				end
				i.error = nil
				sync_ios_sheet(i)
			end
			return
		end
		if ev.ev == "edit" and ev.id == SHEET_NAME_ID then
			if field.edit(sh.name, ev) then
				local s: any = sh
				s.touched = true
				s.error = nil
			end
			return
		end
		if ev.ev == "focus" then
			frame_focus(cx, SHEET_NAME_ID)
			return
		end
	end
	if state.prompt and ev.ev == "edit" and ev.id == PROMPT_ID then
		if field.edit(state.prompt.input, ev) then
			state.prompt.error = nil
		end
		return
	end
	if state.prompt and ev.ev == "focus" then
		frame_focus(cx, PROMPT_ID)
		return
	end
	if ev.ev == "select" then
		if ev.id == "main.nav" and (ev.item == "devices" or ev.item == "images" or ev.item == "setup") then
			state.view = ev.item
		elseif ends(ev.id, ".filter") and (ev.item == "all" or ev.item == "android" or ev.item == "ios") then
			state.filter = ev.item
			state.selected = nil
		elseif ends(ev.id, ".afilter") and type(ev.item) == "string" then
			state.image_filter = ev.item
		elseif ev.id == "main.devices.list.table" and type(ev.item) == "string" then
			state.selected = ev.item
		elseif ev.id == "main.images.atable" and type(ev.item) == "string" then
			state.image_sel = ev.item
		end
		return
	end
	if ev.ev == "activate" then
		if ev.id == "main.devices.list.table" and type(ev.item) == "string" then
			state.selected = ev.item
			primary_action(state)
		elseif ev.id == "main.images.atable" and type(ev.item) == "string" then
			local img = find_image(ev.item)
			if img and not img.installed then
				store.download_image(cx, img, nil)
			end
		end
		return
	end
	if ev.ev == "change" then
		local on = if type(ev.checked) == "boolean" then ev.checked elseif type(ev.value) == "boolean" then ev.value else nil
		if on ~= nil and ends(ev.id, ".prefs.inline") then
			store.set_setting("inline", on)
		elseif on ~= nil and ends(ev.id, ".prefs.window") then
			store.set_setting("window", on)
		end
		return
	end
	if ev.ev ~= "action" or act == nil then
		return
	end
	-- Table row menus and button cells carry the row as `item`.
	if ev.id == "main.devices.list.table" and type(ev.item) == "string" then
		state.selected = ev.item
		device_action(state, act, ev.item)
		return
	end
	if ev.id == "main.images.atable" and type(ev.item) == "string" then
		local img = find_image(ev.item)
		if img then
			if act == "download" or act == "下载" then
				store.download_image(cx, img, nil)
			elseif act == "删除镜像" then
				ask_confirm(state, "delete_image", img.id, img.version .. " · " .. img.tag_display)
			end
		end
		return
	end
	if ends(ev.id, ".more") then
		device_action(state, act, nil)
		return
	end
	if util.starts(act, "setup:") then
		setup_action(state, string.sub(act, #"setup:" + 1))
		return
	end
	if util.starts(act, "prompt:") then
		setup_action(state, string.sub(act, #"prompt:" + 1))
		return
	end
	if act == "job_cancel" and ev.value then
		store.cancel_job(tonumber(ev.value) or -1)
	elseif act == "job_dismiss" and ev.value then
		store.dismiss(tonumber(ev.value) or -1)
	elseif act == "refresh" then
		store.detect()
		store.refresh()
	elseif act == "new" then
		new_device(state)
	elseif act == "goto_setup" then
		close_sheet(state)
		state.view = "setup"
	elseif act == "reload_images" then
		store.load_images(true)
	elseif act == "bridge_retry" then
		store.setup_action(cx, "bridge")
	elseif act == "sheet_cancel" then
		close_sheet(state)
	elseif act == "sheet_submit" then
		submit_sheet(state)
	elseif act == "prompt_cancel" then
		close_prompt(state)
	elseif act == "prompt_submit" then
		submit_prompt(state)
	elseif act == "confirm_cancel" then
		state.confirm = nil
	elseif act == "confirm_go" then
		run_confirm(state)
	elseif act == "noop" then
		return
	else
		device_action(state, act, nil)
	end
end

-- ---------------------------------------------------------------- keys

local function move_image(state: State, step: number)
	local list = shown_images(state)
	if #list == 0 then
		return
	end
	local at = 0
	for i, img in list do
		if img.id == state.image_sel then
			at = i
		end
	end
	state.image_sel = list[math.clamp(if at == 0 then 1 else at + step, 1, #list)].id
end

local function on_key(state: State, key: Key): boolean
	local cx = state.cx
	-- Open sheet: typing edits the name; Enter submits; Escape closes.
	local sh = state.sheet
	if sh then
		if key.name == "escape" then
			close_sheet(state)
		elseif key.name == "enter" then
			submit_sheet(state)
		elseif field.key(sh.name, key) then
			local s: any = sh
			s.touched = true
			s.error = nil
		else
			return false
		end
		return true
	end
	local p = state.prompt
	if p then
		if key.name == "escape" then
			close_prompt(state)
		elseif key.name == "enter" then
			submit_prompt(state)
		elseif field.key(p.input, key) then
			p.error = nil
		else
			return false
		end
		return true
	end
	if state.confirm then
		if key.name == "escape" then
			state.confirm = nil
		elseif key.name == "enter" then
			run_confirm(state)
		else
			return false
		end
		return true
	end
	if key.ctrl or key.meta or key.alt then
		return false
	end
	local name = key.name
	if name == "tab" or name == "[" or name == "]" then
		local step = if key.shift or name == "[" then -1 else 1
		local at = table.find(VIEWS, state.view) or 1
		state.view = VIEWS[(at - 1 + step) % #VIEWS + 1]
		return true
	end
	if name == "r" then
		if state.view == "images" then
			store.load_images(true)
		else
			store.detect()
			store.refresh()
		end
		return true
	end
	if name == "n" then
		new_device(state)
		return true
	end
	if state.view == "images" then
		if name == "up" or name == "k" then
			move_image(state, -1)
		elseif name == "down" or name == "j" then
			move_image(state, 1)
		elseif name == "enter" then
			local img = find_image(state.image_sel)
			if img and not img.installed then
				store.download_image(cx, img, nil)
			end
		else
			return false
		end
		return true
	end
	if state.view ~= "devices" then
		return false
	end
	if name == "up" or name == "k" then
		move_selection(state, -1)
	elseif name == "down" or name == "j" then
		move_selection(state, 1)
	elseif name == "1" or name == "2" or name == "3" then
		local f: Filter = FILTERS[tonumber(name) or 1]
		if f == "ios" and not is_macos() then
			return false
		end
		state.filter = f
		state.selected = nil
	elseif name == "enter" then
		primary_action(state)
	elseif name == "s" then
		device_action(state, "stop", nil)
	elseif name == "c" then
		device_action(state, "cold", nil)
	elseif name == "p" then
		device_action(state, "shot", nil)
	elseif name == "i" then
		device_action(state, "install", nil)
	elseif name == "u" then
		device_action(state, "url", nil)
	elseif name == "e" then
		device_action(state, "rename", nil)
	elseif name == "w" then
		device_action(state, "wipe", nil)
	elseif name == "d" or name == "delete" or name == "backspace" then
		device_action(state, "delete", nil)
	elseif name == "o" then
		device_action(state, "beside", nil)
	else
		return false
	end
	return true
end

-- ---------------------------------------------------------------- block

local function main_view(state: State): Node
	local view: Node
	if state.view == "images" then
		view = images_view(state)
	elseif state.view == "setup" then
		view = setup_view(state)
	else
		view = devices_view(state)
	end
	return N("col", { gap = "lg" }, { head(state), nav(state), view })
end

local def: BlockDef<State> = {
	font = "sans",
	features = { "edit" :: "edit" },
	init = function(cx: BlockCx, _args: { string }, saved: any): State
		local s: State = {
			cx = cx,
			view = "devices",
			filter = "all",
			selected = nil,
			image_sel = nil,
			image_filter = "common",
			sheet = nil,
			prompt = nil,
			confirm = nil,
		}
		if type(saved) == "table" then
			if saved.view == "devices" or saved.view == "images" or saved.view == "setup" then
				s.view = saved.view
			end
			if saved.filter == "all" or saved.filter == "android" or saved.filter == "ios" then
				s.filter = saved.filter
			end
			if type(saved.selected) == "string" then
				s.selected = saved.selected
			end
			if type(saved.image_filter) == "string" then
				s.image_filter = saved.image_filter
			end
		end
		store.subscribe(cx)
		return s
	end,
	view = function(state: State, cx: BlockCx): BlockView
		state.cx = cx
		return { main = main_view(state), dock = dock(state), layer = layer(state) }
	end,
	title = function(_state: State): string?
		local running = 0
		for _, d in store.devices(nil) do
			if d.state == "on" then
				running += 1
			end
		end
		return if running > 0 then "模拟器 · " .. tostring(running) .. " 台运行中" else "模拟器"
	end,
	key = function(state: State, key: Key, cx: BlockCx): boolean?
		state.cx = cx
		return on_key(state, key)
	end,
	event = function(state: State, ev: UiEvent, cx: BlockCx)
		state.cx = cx
		on_event(state, ev)
	end,
	save = function(state: State): any
		return {
			view = state.view,
			filter = state.filter,
			selected = state.selected or tern.json.null,
			image_filter = state.image_filter,
		}
	end,
}
M.def = def

return M
