--!strict
-- Android half of Sims: finds the SDK, Android Studio and a Java for the command-line tools, reads
-- AVDs straight from disk, drives sdkmanager / avdmanager / the emulator binary and talks to running
-- emulators through adb.
--
-- Conventions: functions that only read files are synchronous; everything that runs a process is
-- asynchronous (callback last) and never raises. Errors are short Chinese strings, with the tool's
-- own message appended when it explains more. Long operations take `types.Hooks` and return a
-- `types.Cancel`.
--
-- Facts the code relies on (checked against cmdline-tools 24.0, emulator 37.1, Studio 2026.2):
--  * Since cmdline-tools 24 `sdkmanager` is a shell wrapper around the native `android sdk` CLI: no
--    Java, no license prompt, `--list` prints whitespace columns with "/" in package paths. Older
--    tools are Java programs that print "|" tables with ";" paths and ask "Accept? (y/N)". Both
--    formats are parsed. `avdmanager` is still a Java program.
--  * Running emulators write ~/Library/Caches/TemporaryItems/avd/running/pid_<pid>.ini
--    (avd.name, port.serial = console port, grpc.port, grpc.token).

local types = require("./types")
local util = require("./util")

local M = {}

export type Running = {
	[string]: { serial: string, pid: number, console: number, grpc: { port: number, token: string? }? },
}

export type SetupRow = { id: string, label: string, ok: boolean, detail: string, action: string? }

-- ---------------------------------------------------------------- small helpers

local function is_mac(): boolean
	return tern.runtime.os == "macos"
end

-- An environment variable, nil when unset or empty.
local function getenv(name: string): string?
	local v = tern.getenv(name)
	if v == nil or v == "" then
		return nil
	end
	return v
end

local function split(s: string, sep: string): { string }
	local out: { string } = {}
	local pos = 1
	while true do
		local at = string.find(s, sep, pos, true)
		if at == nil then
			table.insert(out, string.sub(s, pos))
			return out
		end
		table.insert(out, string.sub(s, pos, at - 1))
		pos = at + #sep
	end
end

local XML_ENTITIES: { [string]: string } = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }

local function xml_unescape(s: string): string
	return (string.gsub(s, "&(%a+);", function(name: string): string
		return XML_ENTITIES[name] or ("&" .. name .. ";")
	end))
end

-- The `Pkg.Revision` of an installed SDK package folder.
local function revision_of(dir: string): string?
	local text = util.read(dir .. "/source.properties", 65536)
	if text == nil then
		return nil
	end
	local rev = util.parse_ini(text)["Pkg.Revision"]
	return if rev ~= nil and rev ~= "" then rev else nil
end

local function read_ini(path: string): { [string]: string }?
	local text = util.read(path, 1048576)
	if text == nil then
		return nil
	end
	return util.parse_ini(text)
end

local function default_root(): string
	if is_mac() then
		return util.home() .. "/Library/Android/sdk"
	end
	return util.home() .. "/Android/Sdk"
end

-- Where the SDK goes when none exists yet.
M.default_root = default_root

-- AVD names become file names: keep them boring.
local function safe_name(name: string): boolean
	return name ~= "" and name ~= "." and name ~= ".." and #name <= 100 and string.match(name, "^[%w%._%-]+$") ~= nil
end

-- ---------------------------------------------------------------- API levels and image tags

-- Marketing version per API level ("Android 15" for 35).
local ANDROID_NAMES: { [number]: string } = {
	[14] = "4.0", [15] = "4.0.3", [16] = "4.1", [17] = "4.2", [18] = "4.3", [19] = "4.4",
	[21] = "5.0", [22] = "5.1", [23] = "6.0", [24] = "7.0", [25] = "7.1", [26] = "8.0", [27] = "8.1",
	[28] = "9", [29] = "10", [30] = "11", [31] = "12", [32] = "12L", [33] = "13", [34] = "14",
	[35] = "15", [36] = "16", [37] = "17",
}

-- Minor SDK releases that have a public name.
local MINOR_NAMES: { [string]: string } = { ["36.1"] = "QPR2" }

-- Preview codenames and the API level they became (0 = not a numbered API: canary builds).
local CODENAMES: { [string]: number } = {
	tiramisu = 33, upsidedowncake = 34, vanillaicecream = 35, baklava = 36, cinnamonbun = 37, canary = 0,
}

-- "Android 15"; "36.1" → "Android 16 QPR2"; "34-ext10" → "Android 14 (ext 10)"; previews keep their
-- codename ("Android Baklava"); betas and canaries say so. `api_str` is the path spelling of the API
-- ("36.1", "Baklava") and may carry the "android-" prefix; nil uses `api` itself.
function M.version_name(api: number, api_str: string?): string
	local s: string = if api_str ~= nil and api_str ~= "" then api_str else tostring(api)
	s = (string.gsub(s, "^android%-", ""))
	local major, minor, rest = string.match(s, "^(%d+)%.?(%d*)(.*)$")
	if major == nil or minor == nil or rest == nil then
		local date = string.match(string.lower(s), "^canary%-?(%d+)$")
		if string.lower(s) == "canary" then
			return "Android Canary"
		elseif date then
			return "Android Canary " .. date
		end
		return "Android " .. s
	end
	local known = ANDROID_NAMES[tonumber(major) :: number]
	local label = if known then "Android " .. known else "Android API " .. major
	local m = tonumber(minor) or 0
	if m > 0 then
		local qpr = MINOR_NAMES[major .. "." .. minor]
		if qpr then
			label = label .. " " .. qpr
		elseif known then
			label = label .. " (API " .. major .. "." .. minor .. ")"
		else
			label = label .. "." .. minor
		end
	end
	local ext = string.match(rest, "%-ext(%d+)")
	if ext then
		label = label .. " (ext " .. ext .. ")"
	end
	local beta = string.match(rest, "%-beta(%d+)")
	if beta then
		label = label .. " beta " .. beta
	end
	local rc = string.match(rest, "%-rc(%d+)")
	if rc then
		label = label .. " RC " .. rc
	end
	return label
end

-- The integer API of a path spelling: 35 for "35", "36.1", "34-ext10"; codenames map to the API they
-- became; 0 when unknown (canary builds).
local function parse_api(api_str: string): number
	local major = string.match(api_str, "^(%d+)")
	if major then
		return tonumber(major) :: number
	end
	local code = string.match(string.lower(api_str), "^(%a+)")
	return CODENAMES[code or ""] or 0
end

-- A release people may use as is: plain API, minor release or extension level; not beta/canary/codename.
local function is_stable(api_str: string): boolean
	return string.match(api_str, "^%d+%.?%d*$") ~= nil or string.match(api_str, "^%d+%.?%d*%-ext%d+$") ~= nil
end

-- True for beta, release-candidate, canary and codename-only API levels (hide them by default).
function M.is_preview(img: types.Image): boolean
	return not is_stable(img.api_str)
end

-- Sort key of an API spelling: bigger is newer ("36.1" > "36", "37.2" > "37.2-beta3").
local function api_key(api_str: string): number
	local major, minor, rest = string.match(api_str, "^(%d+)%.?(%d*)(.*)$")
	if major == nil or minor == nil or rest == nil then
		return 0
	end
	local key = (tonumber(major) :: number) * 100000 + (tonumber(minor) or 0) * 1000
	local ext = string.match(rest, "%-ext(%d+)")
	if ext then
		key += math.min(tonumber(ext) :: number, 499)
	end
	local beta = string.match(rest, "%-beta(%d+)")
	if beta then
		key = key - 500 + math.min(tonumber(beta) :: number, 249)
	end
	local rc = string.match(rest, "%-rc(%d+)")
	if rc then
		key = key - 250 + math.min(tonumber(rc) :: number, 249)
	end
	return key
end

-- Display names of the base image tags; "_tablet" and "_ps16k" suffixes are added by tag_display.
local TAG_NAMES: { [string]: string } = {
	default = "AOSP",
	google_apis = "Google APIs",
	google_apis_playstore = "Google Play",
	aosp_atd = "AOSP ATD",
	google_atd = "Google APIs ATD",
	["android-tv"] = "Android TV",
	["google-tv"] = "Google TV",
	["android-wear"] = "Wear OS",
	["android-wear-signed"] = "Wear OS",
	["android-wear-cn"] = "Wear OS (中国版)",
	["android-automotive"] = "Automotive",
	["android-automotive-playstore"] = "Automotive Google Play",
	["android-automotive-distantdisplay"] = "Automotive Distant Display",
	["android-desktop"] = "Desktop",
	["android-xr"] = "Android XR",
	["ai-glasses"] = "AI Glasses",
}

local function tag_display(tag: string): string
	local base = tag
	local ps16k, tablet = false, false
	local peeled = string.match(base, "^(.+)[_%-]ps16k$")
	if peeled then
		base, ps16k = peeled, true
	end
	peeled = string.match(base, "^(.+)_tablet$")
	if peeled then
		base, tablet = peeled, true
	end
	local text = TAG_NAMES[base] or base
	if tablet then
		text ..= " Tablet"
	end
	if ps16k then
		text ..= " (16 KB)"
	end
	return text
end

-- phone | tv | wear | auto | desktop | xr from an image tag.
local function family_of_tag(tag: string): string
	local tokens: { [string]: boolean } = {}
	for token in string.gmatch(string.lower(tag), "[^_%-]+") do
		tokens[token] = true
	end
	if tokens.wear then
		return "wear"
	elseif tokens.tv then
		return "tv"
	elseif tokens.automotive then
		return "auto"
	elseif tokens.desktop then
		return "desktop"
	elseif tokens.xr or tokens.glasses then
		return "xr"
	end
	return "phone"
end

-- ---------------------------------------------------------------- hardware profile table

-- Built-in metadata of avdmanager's device definitions (from the SDK's devices.xml, cmdline-tools
-- 24.0): pixel size, density, diagonal in inches, Google Play support. avdmanager lists names and
-- tags only, so profiles() merges this in; it also serves as the list when avdmanager is missing.
local function P(id: string, name: string, oem: string, family: string, w: number, h: number, dpi: number, inches: number, play: boolean?): types.Profile
	return { id = id, name = name, oem = oem, family = family, screen = { w = w, h = h, dpi = dpi, inches = inches }, play = play }
end

local PROFILES: { types.Profile } = {
	P("automotive_1024p_landscape", "Automotive (1024p landscape)", "Google", "auto", 1024, 768, 160, 8.4, true),
	P("automotive_1080p_landscape", "Automotive (1080p landscape)", "Google", "auto", 1080, 600, 120, 8.4, false),
	P("automotive_1408p_landscape_with_play", "Automotive (1408p landscape) with Google Play", "Google", "auto", 1408, 792, 160, 10, true),
	P("automotive_1408p_landscape_with_google_apis", "Automotive (1408p landscape)", "Google", "auto", 1408, 792, 160, 10, false),
	P("automotive_portrait", "Automotive Portrait", "Google", "auto", 800, 1280, 120, 8.4, false),
	P("automotive_distant_display", "Automotive Distant Display", "Google", "auto", 1080, 600, 120, 8.4, false),
	P("automotive_distant_display_with_play", "Automotive Distant Display with Google Play", "Google", "auto", 1080, 600, 120, 8.4, true),
	P("automotive_ultrawide", "Automotive Ultrawide", "Google", "auto", 3904, 1320, 240, 8.4, false),
	P("automotive_large_portrait", "Automotive Large Portrait", "Google", "auto", 1280, 1606, 160, 8.4, false),
	P("desktop_small", "Small Desktop", "Google", "desktop", 1366, 768, 160, 14, nil),
	P("desktop_medium", "Medium Desktop", "Google", "desktop", 3840, 2160, 320, 15, nil),
	P("desktop_large", "Large Desktop", "Google", "desktop", 1920, 1080, 160, 17, nil),
	P("desktop_api37", "Desktop (Preview)", "Google", "desktop", 2880, 1800, 240, 17, nil),
	P("resizable", "Resizable (Experimental)", "Generic", "phone", 1080, 2400, 420, 6, nil),
	P("13.5in Freeform", "13.5\" Freeform", "Generic", "tablet", 2560, 1440, 240, 13.5, nil),
	P("7.6in Foldable", "7.6\" Fold-in with outer display", "Generic", "foldable", 1768, 2208, 420, 7.59, nil),
	P("8in Foldable", "8\" Fold-out", "Generic", "foldable", 2200, 2480, 420, 8.03, nil),
	P("6.7in Foldable", "6.7\" Horizontal Fold-in", "Generic", "foldable", 1080, 2636, 480, 6.7, nil),
	P("7.4in Rollable", "7.4\" Rollable", "Generic", "foldable", 1600, 2428, 420, 7.4, nil),
	P("small_phone", "Small Phone", "Generic", "phone", 720, 1280, 320, 4.65, true),
	P("medium_phone", "Medium Phone", "Generic", "phone", 1080, 2400, 420, 6.4, true),
	P("foldable_4_3", "Foldable (4:3 inner display)", "Generic", "foldable", 2688, 2016, 420, 7.6, true),
	P("foldable_1_1", "Foldable (1:1 inner display)", "Generic", "foldable", 2106, 2106, 390, 8, true),
	P("small_tablet", "Small Tablet", "Generic", "tablet", 1920, 1200, 320, 7, true),
	P("medium_tablet", "Medium Tablet", "Generic", "tablet", 2560, 1600, 320, 10.055, true),
	P("Nexus One", "Nexus One", "Google", "phone", 480, 800, 240, 3.7, nil),
	P("Nexus S", "Nexus S", "Google", "phone", 480, 800, 240, 4, nil),
	P("Galaxy Nexus", "Galaxy Nexus", "Google", "phone", 720, 1280, 320, 4.65, nil),
	P("Nexus 7", "Nexus 7 (2012)", "Google", "tablet", 800, 1280, 213, 7, nil),
	P("Nexus 4", "Nexus 4", "Google", "phone", 768, 1280, 320, 4.7, nil),
	P("Nexus 10", "Nexus 10", "Google", "tablet", 2560, 1600, 320, 10.055, nil),
	P("Nexus 7 2013", "Nexus 7", "Google", "tablet", 1200, 1920, 320, 7.02, nil),
	P("Nexus 5", "Nexus 5", "Google", "phone", 1080, 1920, 480, 4.95, true),
	P("Nexus 6", "Nexus 6", "Google", "phone", 1440, 2560, 560, 5.96, nil),
	P("Nexus 9", "Nexus 9", "Google", "tablet", 2048, 1536, 320, 8.86, nil),
	P("Nexus 5X", "Nexus 5X", "Google", "phone", 1080, 1920, 420, 5.2, true),
	P("Nexus 6P", "Nexus 6P", "Google", "phone", 1440, 2560, 560, 5.7, nil),
	P("pixel_c", "Pixel C", "Google", "tablet", 2560, 1800, 320, 9.94, nil),
	P("pixel", "Pixel", "Google", "phone", 1080, 1920, 420, 5, true),
	P("pixel_xl", "Pixel XL", "Google", "phone", 1440, 2560, 560, 5.5, nil),
	P("pixel_2", "Pixel 2", "Google", "phone", 1080, 1920, 420, 5, true),
	P("pixel_2_xl", "Pixel 2 XL", "Google", "phone", 1440, 2880, 560, 5.99, nil),
	P("pixel_3", "Pixel 3", "Google", "phone", 1080, 2160, 440, 5.46, true),
	P("pixel_3_xl", "Pixel 3 XL", "Google", "phone", 1440, 2960, 560, 6.3, nil),
	P("pixel_3a", "Pixel 3a", "Google", "phone", 1080, 2220, 440, 5.6, true),
	P("pixel_3a_xl", "Pixel 3a XL", "Google", "phone", 1080, 2160, 400, 6, nil),
	P("pixel_4", "Pixel 4", "Google", "phone", 1080, 2280, 440, 5.7, true),
	P("pixel_4_xl", "Pixel 4 XL", "Google", "phone", 1440, 3040, 560, 6.3, nil),
	P("pixel_4a", "Pixel 4a", "Google", "phone", 1080, 2340, 440, 5.8, false),
	P("pixel_5", "Pixel 5", "Google", "phone", 1080, 2340, 440, 6, false),
	P("pixel_6", "Pixel 6", "Google", "phone", 1080, 2400, 420, 6.4, false),
	P("pixel_6_pro", "Pixel 6 Pro", "Google", "phone", 1440, 3120, 560, 6.7, false),
	P("pixel_6a", "Pixel 6a", "Google", "phone", 1080, 2400, 420, 6.13, true),
	P("pixel_7_pro", "Pixel 7 Pro", "Google", "phone", 1440, 3120, 560, 6.71, true),
	P("pixel_7", "Pixel 7", "Google", "phone", 1080, 2400, 420, 6.31, true),
	P("pixel_fold", "Pixel Fold", "Google", "foldable", 2208, 1840, 420, 7.58, true),
	P("pixel_tablet", "Pixel Tablet", "Google", "tablet", 2560, 1600, 320, 10.95, true),
	P("pixel_7a", "Pixel 7a", "Google", "phone", 1080, 2400, 420, 6.1, true),
	P("pixel_8", "Pixel 8", "Google", "phone", 1080, 2400, 420, 6.17, true),
	P("pixel_8_pro", "Pixel 8 Pro", "Google", "phone", 1344, 2992, 480, 6.7, true),
	P("pixel_8a", "Pixel 8a", "Google", "phone", 1080, 2400, 420, 6.1, true),
	P("pixel_9", "Pixel 9", "Google", "phone", 1080, 2424, 420, 6.24, true),
	P("pixel_9a", "Pixel 9a", "Google", "phone", 1080, 2424, 420, 6.24, true),
	P("pixel_9_pro", "Pixel 9 Pro", "Google", "phone", 1280, 2856, 480, 6.3, true),
	P("pixel_9_pro_xl", "Pixel 9 Pro XL", "Google", "phone", 1344, 2992, 480, 6.8, true),
	P("pixel_9_pro_fold", "Pixel 9 Pro Fold", "Google", "foldable", 2076, 2152, 390, 8, true),
	P("pixel_10", "Pixel 10", "Google", "phone", 1080, 2424, 420, 6.3, true),
	P("pixel_10a", "Pixel 10a", "Google", "phone", 1080, 2424, 420, 6.3, true),
	P("pixel_10_pro", "Pixel 10 Pro", "Google", "phone", 1280, 2856, 480, 6.3, true),
	P("pixel_10_pro_xl", "Pixel 10 Pro XL", "Google", "phone", 1344, 2992, 480, 6.8, true),
	P("pixel_10_pro_fold", "Pixel 10 Pro Fold", "Google", "foldable", 2076, 2152, 390, 8, true),
	P("tv_4k", "Television (4K)", "Google", "tv", 3840, 2160, 640, 55, nil),
	P("tv_1080p", "Television (1080p)", "Google", "tv", 1920, 1080, 320, 55, nil),
	P("tv_720p", "Television (720p)", "Google", "tv", 1280, 720, 213, 55, nil),
	P("wearos_large_round", "Wear OS Large Round", "Google", "wear", 454, 454, 320, 1.39, nil),
	P("wearos_small_round", "Wear OS Small Round", "Google", "wear", 384, 384, 320, 1.2, nil),
	P("wearos_xl_round", "Wear OS XL Round", "Google", "wear", 480, 480, 320, 1.5, nil),
	P("wearos_rect", "Wear OS Rectangular", "Google", "wear", 402, 476, 320, 1.2, nil),
	P("wearos_square", "Wear OS Square", "Google", "wear", 360, 360, 320, 1.2, nil),
	P("xr_headset_device", "XR Headset", "Google", "xr", 2560, 2558, 320, 6, true),
	P("ai_glasses_device", "Display Glasses", "Google", "xr", 450, 450, 160, 1, nil),
	P("xr_glasses_device", "XR Glasses", "Google", "xr", 1920, 1200, 320, 6, true),
}

-- Shown first in the picker, in this order.
local FEATURED: { string } = {
	"pixel_10", "pixel_10_pro", "pixel_10_pro_xl", "pixel_10_pro_fold",
	"pixel_9", "pixel_9_pro", "pixel_9_pro_xl", "pixel_9_pro_fold",
	"pixel_8", "pixel_8_pro", "pixel_8a", "pixel_7a",
	"pixel_fold", "pixel_tablet", "medium_phone", "small_phone", "medium_tablet", "resizable",
	"wearos_large_round", "wearos_small_round", "tv_1080p", "tv_4k",
	"automotive_1024p_landscape", "automotive_1080p_landscape", "desktop_medium",
}

local PROFILE_BY_ID: { [string]: types.Profile } = {}
for _, profile in PROFILES do
	PROFILE_BY_ID[profile.id] = profile
end
local FEATURED_RANK: { [string]: number } = {}
for i, id in FEATURED do
	FEATURED_RANK[id] = i
	local profile = PROFILE_BY_ID[id]
	if profile then
		profile.featured = true
	end
end

local FAMILY_ORDER: { [string]: number } = { phone = 1, foldable = 2, tablet = 3, wear = 4, tv = 5, auto = 6, desktop = 7, xr = 8 }

-- Featured first (table order), then by family and name.
local function order_profiles(list: { types.Profile })
	util.sort_by(list, function(p: types.Profile): string
		local rank = FEATURED_RANK[p.id] or (100 + (FAMILY_ORDER[p.family] or 9))
		return string.format("%03d|%s", rank, util.natural(p.name))
	end)
end

-- ---------------------------------------------------------------- detection

-- Android Studio's SDK setting: the newest settings folder whose android.sdk.path.xml points at a folder that exists.
local function studio_sdk_path(): string?
	local home = util.home()
	local bases: { string } = if is_mac() then { home .. "/Library/Application Support/Google" } else { home .. "/.config/Google" }
	local found: { { file: string, key: string } } = {}
	for _, base in bases do
		for _, name in util.list(base) do
			if util.starts(name, "AndroidStudio") then
				local file = base .. "/" .. name .. "/options/android.sdk.path.xml"
				if util.exists(file) then
					table.insert(found, { file = file, key = util.natural(string.match(name, "(%d[%d%.]*)$") or "") })
				end
			end
		end
	end
	table.sort(found, function(a: { file: string, key: string }, b: { file: string, key: string }): boolean
		return a.key > b.key
	end)
	for _, f in found do
		local text = util.read(f.file, 65536)
		if text then
			local value = string.match(text, 'name="androidSdkAbsolutePath"[^>]-value="([^"]*)"')
				or string.match(text, 'value="([^"]*)"[^>]-name="androidSdkAbsolutePath"')
			if value and value ~= "" then
				local path = string.gsub(xml_unescape(value), "%$USER_HOME%$", function(): string
					return home
				end)
				if util.exists(path) then
					return path
				end
			end
		end
	end
	return nil
end

-- The SDK folder and where it came from; each candidate must exist.
local function find_root(override: string?): (string?, string?)
	if override ~= nil and util.trim(override) ~= "" then
		local path = util.expand(util.trim(override))
		if util.exists(path) then
			return path, "设置"
		end
	end
	for _, name in { "ANDROID_HOME", "ANDROID_SDK_ROOT" } do
		local v = getenv(name)
		if v and util.exists(util.expand(v)) then
			return util.expand(v), name
		end
	end
	local studio = studio_sdk_path()
	if studio then
		return studio, "Android Studio"
	end
	local default = default_root()
	if util.exists(default) then
		return default, "默认位置"
	end
	return nil, nil
end

-- Android Studio's app bundle, version and bundled JDK.
local function find_studio(): { app: string, version: string, jbr: string? }?
	local home = util.home()
	local apps: { string } = if is_mac()
		then { "/Applications/Android Studio.app", home .. "/Applications/Android Studio.app", "/Applications/Android Studio Preview.app" }
		else { "/opt/android-studio", "/usr/local/android-studio", home .. "/android-studio", "/snap/android-studio/current/android-studio" }
	for _, app in apps do
		if util.exists(app) then
			local version = ""
			local jbr: string? = nil
			if is_mac() then
				local plist = util.read(app .. "/Contents/Info.plist", 1048576)
				if plist then
					version = string.match(plist, "<key>CFBundleShortVersionString</key>%s*<string>([^<]*)</string>") or ""
				end
				for _, rel in { "/Contents/jbr/Contents/Home", "/Contents/jre/Contents/Home" } do
					if jbr == nil and util.exists(app .. rel .. "/bin/java") then
						jbr = app .. rel
					end
				end
			else
				local info = util.read(app .. "/product-info.json", 1048576)
				if info then
					version = string.match(info, '"version"%s*:%s*"([^"]*)"') or ""
				end
				for _, rel in { "/jbr", "/jre" } do
					if jbr == nil and util.exists(app .. rel .. "/bin/java") then
						jbr = app .. rel
					end
				end
			end
			return { app = app, version = version, jbr = jbr }
		end
	end
	return nil
end

-- JAVA_VERSION major of a JDK home (from its `release` file), nil when unknown.
local function java_major(home: string): number?
	local release = util.read(home .. "/release", 65536)
	local v = release and string.match(release, 'JAVA_VERSION="([^"]+)"')
	if v == nil then
		return nil
	end
	local first = string.match(v, "^(%d+)")
	if first == "1" then
		first = string.match(v, "^1%.(%d+)")
	end
	return tonumber(first)
end

-- `<home>/bin/java` when it exists and is Java 17+ (or its version can't be read).
local function usable_java(home: string): string?
	local bin = home .. "/bin/java"
	if not util.exists(bin) then
		return nil
	end
	local major = java_major(home)
	if major ~= nil and major < 17 then
		return nil
	end
	return bin
end

-- Homebrew's openjdk kegs, newest first (the unversioned keg is the newest).
local function homebrew_jdks(): { string }
	local out: { { home: string, v: number } } = {}
	for _, prefix in { "/opt/homebrew/opt", "/usr/local/opt" } do
		for _, name in util.list(prefix) do
			if util.starts(name, "openjdk") then
				local v = tonumber(string.match(name, "@(%d+)")) or 999
				table.insert(out, { home = prefix .. "/" .. name, v = v })
			end
		end
	end
	table.sort(out, function(a: { home: string, v: number }, b: { home: string, v: number }): boolean
		return a.v > b.v
	end)
	local homes: { string } = {}
	for _, e in out do
		table.insert(homes, e.home)
	end
	return homes
end

-- JDKs installed system-wide, newest name first.
local function system_jdks(): { string }
	local homes: { string } = {}
	if is_mac() then
		local base = "/Library/Java/JavaVirtualMachines"
		local names = util.list(base)
		table.sort(names, function(a: string, b: string): boolean
			return util.natural(a) > util.natural(b)
		end)
		for _, name in names do
			table.insert(homes, base .. "/" .. name .. "/Contents/Home")
		end
	else
		local names = util.list("/usr/lib/jvm")
		table.sort(names, function(a: string, b: string): boolean
			return util.natural(a) > util.natural(b)
		end)
		for _, name in names do
			table.insert(homes, "/usr/lib/jvm/" .. name)
		end
	end
	return homes
end

-- A Java 17+ `java` for the command-line tools: Studio's JBR, $JAVA_HOME, Homebrew, system JDKs.
local function find_java(jbr: string?): string?
	local candidates: { string } = {}
	if jbr then
		table.insert(candidates, jbr)
	end
	local java_home = getenv("JAVA_HOME")
	if java_home then
		table.insert(candidates, util.expand(java_home))
	end
	for _, home in homebrew_jdks() do
		table.insert(candidates, home)
	end
	for _, home in system_jdks() do
		table.insert(candidates, home)
	end
	for _, home in candidates do
		local java = usable_java(home)
		if java then
			return java
		end
	end
	return nil
end

-- sdkmanager, avdmanager and the package version of the command-line tools folder that has them.
-- Order: cmdline-tools/latest, newest numbered cmdline-tools/<ver>, legacy tools.
local function find_cmdline(root: string): (string?, string?, string?)
	local pkgs: { string } = {}
	local ct = root .. "/cmdline-tools"
	if util.exists(ct .. "/latest/bin") then
		table.insert(pkgs, ct .. "/latest")
	end
	local numbered: { string } = {}
	for _, name in util.list(ct) do
		if string.match(name, "^%d") then
			table.insert(numbered, name)
		end
	end
	table.sort(numbered, function(a: string, b: string): boolean
		return util.natural(a) > util.natural(b)
	end)
	for _, name in numbered do
		table.insert(pkgs, ct .. "/" .. name)
	end
	table.insert(pkgs, root .. "/tools")
	local sdkmanager: string?, avdmanager: string?, version: string? = nil, nil, nil
	for _, pkg in pkgs do
		local sm, am = pkg .. "/bin/sdkmanager", pkg .. "/bin/avdmanager"
		if sdkmanager == nil and util.exists(sm) then
			sdkmanager = sm
			version = version or revision_of(pkg)
		end
		if avdmanager == nil and util.exists(am) then
			avdmanager = am
			version = version or revision_of(pkg)
		end
	end
	return sdkmanager, avdmanager, version
end

-- The host's system-image ABI. No process may run here, so this reads what the machine leaves on
-- disk, strongest evidence first: the emulator package is built for the host (its qemu folder is
-- darwin-aarch64 / linux-x86_64 ...); /opt/homebrew exists only on Apple Silicon; Studio's
-- product-info.json names its launcher architecture; Linux distributions keep an aarch64 loader
-- folder. Otherwise x86_64.
local function host_abi(root: string?): string
	if root then
		for _, name in util.list(root .. "/emulator/qemu") do
			if string.find(name, "aarch64", 1, true) or string.find(name, "arm64", 1, true) then
				return "arm64-v8a"
			elseif string.find(name, "x86_64", 1, true) then
				return "x86_64"
			end
		end
	end
	if is_mac() then
		if util.exists("/opt/homebrew") then
			return "arm64-v8a"
		end
		local info = util.read("/Applications/Android Studio.app/Contents/Resources/product-info.json", 1048576)
		if info and string.find(info, '"arch"%s*:%s*"aarch64"') then
			return "arm64-v8a"
		end
	elseif util.exists("/lib/aarch64-linux-gnu") or util.exists("/usr/lib/aarch64-linux-gnu") or util.exists("/lib/ld-linux-aarch64.so.1") then
		return "arm64-v8a"
	end
	return "x86_64"
end

-- Folder of the AVD .ini and .avd files.
local function find_avd_home(): string
	local explicit = getenv("ANDROID_AVD_HOME")
	if explicit then
		return util.expand(explicit)
	end
	local user = getenv("ANDROID_USER_HOME")
	if user then
		return util.join(util.expand(user), "avd")
	end
	local prefs = getenv("ANDROID_PREFS_ROOT") or getenv("ANDROID_SDK_HOME")
	if prefs then
		return util.join(util.expand(prefs), ".android/avd")
	end
	return util.home() .. "/.android/avd"
end

-- Finds the Android tools. `override_root` is the SDK folder from the plugin's settings (wins over everything).
function M.detect(override_root: string?): types.Sdk
	local root, source = find_root(override_root)
	local studio = find_studio()
	local sdk: types.Sdk = {
		root = root,
		root_source = source,
		studio = studio,
		java = find_java(if studio then studio.jbr else nil),
		avd_home = find_avd_home(),
		versions = {},
		abi = host_abi(root),
	}
	if root then
		local emulator = root .. "/emulator/emulator"
		if util.exists(emulator) then
			sdk.emulator = emulator
			local v = revision_of(root .. "/emulator")
			if v then
				sdk.versions.emulator = v
			end
		end
		local adb = root .. "/platform-tools/adb"
		if util.exists(adb) then
			sdk.adb = adb
			local v = revision_of(root .. "/platform-tools")
			if v then
				sdk.versions["platform-tools"] = v
			end
		end
		local sdkmanager, avdmanager, version = find_cmdline(root)
		sdk.sdkmanager = sdkmanager
		sdk.avdmanager = avdmanager
		if version then
			sdk.versions["cmdline-tools"] = version
		end
	end
	-- An adb on PATH (Homebrew's android-platform-tools) is good enough when the SDK has none.
	if sdk.adb == nil then
		sdk.adb = util.which("adb")
	end
	return sdk
end

-- ---------------------------------------------------------------- AVDs on disk

-- Folder of AVD `name`: the .ini's path=, its path.rel=, else <avd_home>/<name>.avd.
local function avd_dir(sdk: types.Sdk, name: string): string?
	local ini = read_ini(sdk.avd_home .. "/" .. name .. ".ini")
	if ini then
		local path = ini.path
		if path and path ~= "" and util.exists(path) then
			return path
		end
		local rel = ini["path.rel"]
		if rel and rel ~= "" then
			local joined = util.join(util.dirname(sdk.avd_home), rel)
			if util.exists(joined) then
				return joined
			end
		end
	end
	local fallback = sdk.avd_home .. "/" .. name .. ".avd"
	if util.exists(fallback) then
		return fallback
	end
	return nil
end

-- The system image package id a config's image.sysdir.1 stands for.
local function image_id_of_sysdir(sysdir: string): string
	local rel = string.match(sysdir, "^system%-images/(.-)/*$")
	if rel then
		return "system-images;" .. string.gsub(rel, "/", ";")
	end
	return sysdir
end

-- Friendly model of a hw.device.name ("pixel_8" → "Pixel 8"); unknown names stay as they are.
local function model_name(hw: string?): string
	if hw == nil or hw == "" then
		return "Android 设备"
	end
	local profile = PROFILE_BY_ID[hw]
	if profile then
		return profile.name
	end
	for _, p in PROFILES do
		if p.name == hw then
			return hw
		end
	end
	return hw
end

local function avd_family(cfg: { [string]: string }, w: number?, h: number?, dpi: number?): string
	local tag = cfg["tag.id"]
	if tag and tag ~= "" then
		local f = family_of_tag(tag)
		if f ~= "phone" then
			return f
		end
	end
	local profile = PROFILE_BY_ID[cfg["hw.device.name"] or ""]
	if profile then
		return if profile.family == "foldable" then "phone" else profile.family
	end
	if w and h and dpi and dpi > 0 then
		-- Smallest width in dp ≥ 600 is the usual tablet line.
		return if math.min(w, h) * 160 / dpi >= 600 then "tablet" else "phone"
	end
	return "phone"
end

-- Every AVD in the AVD folder as an "off" device; the caller overlays what runs (see running()).
function M.avds(sdk: types.Sdk): { types.Device }
	local out: { types.Device } = {}
	for _, entry in util.list(sdk.avd_home) do
		local name = string.match(entry, "^(.+)%.ini$")
		if name then
			local ini: { [string]: string } = read_ini(sdk.avd_home .. "/" .. entry) or {}
			local dir = avd_dir(sdk, name)
			local cfg = if dir then read_ini(dir .. "/config.ini") else nil
			local c: { [string]: string } = cfg or {}

			local sysdir = c["image.sysdir.1"]
			local api_str: string? = nil
			if sysdir then
				api_str = string.match(sysdir, "android%-([^/]+)")
			end
			if api_str == nil then
				api_str = string.match(c.target or ini.target or "", "android%-(.+)$")
			end
			local api = if api_str then parse_api(api_str) else 0

			local available, err = true, nil :: string?
			if dir == nil or cfg == nil then
				available, err = false, "缺少 AVD 配置 config.ini"
			elseif sdk.root == nil then
				available, err = false, "未找到 Android SDK"
			elseif sysdir == nil or sysdir == "" then
				available, err = false, "配置里没有系统镜像信息"
			elseif not util.exists((string.gsub(if util.starts(sysdir, "/") then sysdir else sdk.root .. "/" .. sysdir, "/+$", ""))) then
				available, err = false, "缺少系统镜像 " .. image_id_of_sysdir(sysdir)
			end

			local w, h, dpi = tonumber(c["hw.lcd.width"]), tonumber(c["hw.lcd.height"]), tonumber(c["hw.lcd.density"])
			local abi: string? = c["abi.type"]
			if (abi == nil or abi == "") and sysdir then
				abi = string.match(sysdir, "([^/]+)/*$")
			end
			local tag: string? = c["tag.display"]
			if (tag == nil or tag == "") and c["tag.id"] then
				tag = tag_display(c["tag.id"])
			end
			local display = c["avd.ini.displayname"] or ini["avd.ini.displayname"]
			table.insert(out, {
				id = "android:" .. name,
				platform = "android",
				name = if display and display ~= "" then display else (string.gsub(name, "_", " ")),
				state = "off",
				os = if api_str then M.version_name(api, api_str) else "Android",
				api = if api > 0 then api else nil,
				model = model_name(c["hw.device.name"]),
				family = avd_family(c, w, h, dpi),
				abi = if abi and abi ~= "" then abi else nil,
				tag = if tag and tag ~= "" then tag else nil,
				screen = if w and h then { w = w, h = h, dpi = dpi } else nil,
				path = dir,
				available = available,
				error = err,
			})
		end
	end
	return out
end

-- The emulator's discovery folders (one file per running emulator).
local function discovery_dirs(): { string }
	if is_mac() then
		return { util.home() .. "/Library/Caches/TemporaryItems/avd/running" }
	end
	local dirs: { string } = {}
	local xdg = getenv("XDG_RUNTIME_DIR")
	if xdg then
		table.insert(dirs, xdg .. "/avd/running")
	end
	table.insert(dirs, "/tmp/android-" .. (getenv("USER") or getenv("LOGNAME") or "user") .. "/avd/running")
	return dirs
end

-- Running emulators by AVD name, from their discovery files. Files that don't parse are ignored; a
-- file a crashed emulator left behind still counts (adb tells: see boot_completed).
function M.running(_sdk: types.Sdk): Running
	local out: Running = {}
	for _, dir in discovery_dirs() do
		for _, entry in util.list(dir) do
			local pid = tonumber(string.match(entry, "^pid_(%d+)%.ini$"))
			local text = if pid then util.read(dir .. "/" .. entry, 65536) else nil
			if pid and text then
				local ini = util.parse_ini(text)
				local name = ini["avd.name"] or ini["avd.id"]
				local console = tonumber(ini["port.serial"])
				if name and name ~= "" and console then
					local old = out[name]
					if old == nil or old.pid < pid then
						local port = tonumber(ini["grpc.port"])
						local token = ini["grpc.token"]
						out[name] = {
							serial = "emulator-" .. tostring(console),
							pid = pid,
							console = console,
							grpc = if port then { port = port, token = if token and token ~= "" then token else nil } else nil,
						}
					end
				end
			end
		end
	end
	return out
end

-- ---------------------------------------------------------------- processes

-- Environment the SDK tools want: the JDK, the SDK and AVD folders.
local function tool_env(sdk: types.Sdk): { [string]: string }
	local env: { [string]: string } = { ANDROID_AVD_HOME = sdk.avd_home }
	if sdk.java then
		env.JAVA_HOME = util.dirname(util.dirname(sdk.java))
	end
	if sdk.root then
		env.ANDROID_HOME = sdk.root
	end
	return env
end

-- Whether a launcher script runs a JVM (the Java sdkmanager/avdmanager do; the native wrapper doesn't).
local function needs_java(tool: string): boolean
	local text = util.read(tool, 65536)
	return text ~= nil and string.find(text, "JAVA_HOME", 1, true) ~= nil
end

-- Why `tool` ("sdkmanager"/"avdmanager") can't run, nil when it can.
local function tool_error(sdk: types.Sdk, tool: string?, label: string): string?
	if tool == nil then
		return "未安装 " .. label .. "，请先安装命令行工具"
	end
	if sdk.java == nil and needs_java(tool) then
		return "未找到 Java 17+（" .. label .. " 需要）"
	end
	return nil
end

local VALID_SERIAL = "^[%w%.:_%-]+$"

-- Runs `adb -s serial <args>`; `cb` gets the result. A missing adb or bad serial answers 127.
local function adb(sdk: types.Sdk, serial: string, args: { string }, timeout_ms: number, cb: (r: util.Result) -> ())
	if sdk.adb == nil then
		cb({ status = 127, stdout = "", stderr = "未找到 adb，请先安装 Platform-Tools", timed_out = false })
		return
	end
	if string.match(serial, VALID_SERIAL) == nil then
		cb({ status = 127, stdout = "", stderr = "设备序列号无效", timed_out = false })
		return
	end
	local argv: { string } = { sdk.adb, "-s", serial }
	for _, a in args do
		table.insert(argv, a)
	end
	util.run(argv, { timeout_ms = timeout_ms }, cb)
end

-- Whether Android finished booting (sys.boot_completed = 1).
function M.boot_completed(sdk: types.Sdk, serial: string, cb: (booted: boolean) -> ())
	adb(sdk, serial, { "shell", "getprop", "sys.boot_completed" }, 5000, function(r)
		cb(r.status == 0 and util.trim(r.stdout) == "1")
	end)
end

-- ---------------------------------------------------------------- system images

local TAG_RANK: { [string]: number } = {
	google_apis_playstore = 1, google_apis = 2, default = 3, google_apis_playstore_tablet = 4, google_apis_tablet = 5,
	google_apis_playstore_ps16k = 6, google_apis_ps16k = 7,
}

-- An Image from a package id ("system-images;android-35;google_apis;arm64-v8a"), nil for anything else.
local function image_from_id(id: string, installed: boolean, root: string?): types.Image?
	local parts = split(id, ";")
	if #parts ~= 4 or parts[1] ~= "system-images" then
		return nil
	end
	local api_str = string.match(parts[2], "^android%-(.+)$")
	if api_str == nil then
		return nil
	end
	local tag, abi = parts[3], parts[4]
	local api = parse_api(api_str)
	return {
		id = id,
		api = api,
		api_str = api_str,
		tag = tag,
		tag_display = tag_display(tag),
		abi = abi,
		version = M.version_name(api, api_str),
		installed = installed,
		path = if installed and root then root .. "/system-images/" .. parts[2] .. "/" .. tag .. "/" .. abi else nil,
		family = family_of_tag(tag),
	}
end

-- System images on disk (system-images/<api>/<tag>/<abi>), every ABI. Folders without a package
-- description are leftovers of an interrupted download and don't count.
function M.installed_images(sdk: types.Sdk): { types.Image }
	local out: { types.Image } = {}
	if sdk.root == nil then
		return out
	end
	local base = sdk.root .. "/system-images"
	for _, api_dir in util.list(base) do
		for _, tag in util.list(base .. "/" .. api_dir) do
			for _, abi in util.list(base .. "/" .. api_dir .. "/" .. tag) do
				local dir = base .. "/" .. api_dir .. "/" .. tag .. "/" .. abi
				local props_text = util.read(dir .. "/source.properties", 65536)
				local xml = if props_text == nil then util.read(dir .. "/package.xml", 1048576) else nil
				if props_text or xml then
					local img = image_from_id("system-images;" .. api_dir .. ";" .. tag .. ";" .. abi, true, sdk.root)
					if img then
						if props_text then
							local props = util.parse_ini(props_text)
							img.revision = props["Pkg.Revision"]
							local display = props["SystemImage.TagDisplay"]
							if display and display ~= "" then
								img.tag_display = display
							end
						elseif xml then
							local display = string.match(xml, "<tag>%s*<id>[^<]*</id>%s*<display>([^<]*)</display>")
							if display and display ~= "" then
								img.tag_display = xml_unescape(display)
							end
							local major = string.match(xml, "<revision>%s*<major>(%d+)</major>")
							img.revision = major
						end
						table.insert(out, img)
					end
				end
			end
		end
	end
	return out
end

type Listed = { path: string, version: string, installed: boolean }

-- Packages of `sdkmanager --list`, both output formats:
--   native (cmdline-tools 24+):  "  system-images/android-35/google_apis/arm64-v8a   9.0.0   [-> 9.1.0]   Google APIs ..."
--   Java:                         "  system-images;android-35;google_apis;arm64-v8a | 9 | Google APIs ... | system-images/..."
-- Paths are returned with ";" separators. Only "Installed packages" and "Available packages" count.
local function parse_package_list(text: string): { Listed }
	local out: { Listed } = {}
	local section: string? = nil
	-- Progress bars end with a carriage return; "Installed packages:" can follow one on the same line.
	local normalized = string.gsub(text, "\r", "\n")
	for _, line in util.lines(normalized) do
		local head = string.lower(util.trim(line))
		if string.match(head, "^installed packages:") then
			section = "installed"
		elseif string.match(head, "^available packages:") then
			section = "available"
		elseif string.match(head, "^available updates:") then
			section = nil
		elseif section and string.match(line, "^%s+%S") then
			local path: string?, version: string? = nil, nil
			if string.find(line, "|", 1, true) then
				local cols = split(line, "|")
				path, version = util.trim(cols[1] or ""), util.trim(cols[2] or "")
			else
				path, version = string.match(line, "^%s+(%S+)%s+(%S+)")
			end
			if path and version and path ~= "Path" and not string.match(path, "^%-+$") then
				table.insert(out, { path = (string.gsub(path, "/", ";")), version = version, installed = section == "installed" })
			end
		end
	end
	return out
end

-- Keeps the host ABI, sorts newest API first (Google Play, Google APIs, AOSP within an API) and
-- marks the recommended image: the newest stable API with a Google Play image, else the newest
-- with Google APIs.
local function arrange_images(images: { types.Image }, abi: string): { types.Image }
	local out: { types.Image } = {}
	for _, img in images do
		if img.abi == abi then
			table.insert(out, img)
		end
	end
	util.sort_by(out, function(img: types.Image): string
		return string.format("%09d|%02d|%s", 999999999 - (api_key(img.api_str) + 1000), TAG_RANK[img.tag] or 50, img.id)
	end)
	for _, wanted in { "google_apis_playstore", "google_apis" } do
		for _, img in out do
			if img.tag == wanted and string.match(img.api_str, "^%d+%.?%d*$") then
				img.recommended = true
				return out
			end
		end
	end
	return out
end

-- Installed and downloadable system images for this host's ABI. `sdkmanager --list` needs the
-- network; when it can't run or fails, `images` still holds what is installed and `err` says why.
function M.available_images(sdk: types.Sdk, cb: (images: { types.Image }?, err: string?) -> ())
	local disk = M.installed_images(sdk)
	local function finish(listed: { Listed }, err: string?)
		local by_id: { [string]: types.Image } = {}
		local order: { types.Image } = {}
		for _, item in listed do
			local img = image_from_id(item.path, item.installed, sdk.root)
			if img and by_id[img.id] == nil then
				img.revision = item.version
				by_id[img.id] = img
				table.insert(order, img)
			end
		end
		for _, img in disk do
			local known = by_id[img.id]
			if known then
				known.installed = true
				known.path = img.path
				known.revision = known.revision or img.revision
				if img.tag_display ~= tag_display(img.tag) then
					known.tag_display = img.tag_display
				end
			else
				by_id[img.id] = img
				table.insert(order, img)
			end
		end
		cb(arrange_images(order, sdk.abi), err)
	end
	local problem = tool_error(sdk, sdk.sdkmanager, "sdkmanager")
	if problem or sdk.sdkmanager == nil then
		finish({}, problem)
		return
	end
	local argv = { sdk.sdkmanager, "--list" }
	if sdk.root then
		table.insert(argv, "--sdk_root=" .. sdk.root)
	end
	util.run(argv, { env = tool_env(sdk), timeout_ms = 180000 }, function(r)
		local listed = parse_package_list(r.stdout)
		if r.status ~= 0 then
			finish(listed, "获取系统镜像列表失败：" .. util.failure(r, "sdkmanager"))
		elseif #listed == 0 then
			finish(listed, "无法解析 sdkmanager 的输出")
		else
			finish(listed, nil)
		end
	end)
end

-- ---------------------------------------------------------------- hardware profiles

type Entry = { id: string, name: string?, oem: string?, tag: string? }

-- `avdmanager list device` entries: id, name, OEM and (for non-phones) tag.
local function parse_device_list(text: string): { Entry }
	local out: { Entry } = {}
	local cur: Entry? = nil
	for _, line in util.lines(text) do
		local id = string.match(line, '^id:%s*%d+%s+or%s+"(.*)"%s*$')
		if id then
			local entry: Entry = { id = id }
			cur = entry
			table.insert(out, entry)
		elseif cur then
			local name = string.match(line, "^%s+Name:%s*(.-)%s*$")
			local oem = string.match(line, "^%s+OEM%s*:%s*(.-)%s*$")
			local tag = string.match(line, "^%s+Tag%s*:%s*(.-)%s*$")
			if name then
				cur.name = name
			elseif oem then
				cur.oem = oem
			elseif tag then
				cur.tag = tag
			end
		end
	end
	return out
end

local function copy_profile(p: types.Profile): types.Profile
	return {
		id = p.id, name = p.name, oem = p.oem, family = p.family,
		screen = if p.screen then { w = p.screen.w, h = p.screen.h, dpi = p.screen.dpi, inches = p.screen.inches } else nil,
		play = p.play, featured = p.featured,
	}
end

local function builtin_profiles(): { types.Profile }
	local out: { types.Profile } = {}
	for _, p in PROFILES do
		table.insert(out, copy_profile(p))
	end
	order_profiles(out)
	return out
end

-- Hardware profiles avdmanager knows (names, makers and tags from `avdmanager list device`) with
-- screen size, density and Google Play support from the built-in table; unknown ones keep what
-- avdmanager says. Without a usable avdmanager the built-in table is the list and `err` says so.
function M.profiles(sdk: types.Sdk, cb: (profiles: { types.Profile }, err: string?) -> ())
	local problem = tool_error(sdk, sdk.avdmanager, "avdmanager")
	if problem or sdk.avdmanager == nil then
		cb(builtin_profiles(), (problem or "未安装 avdmanager") .. "，显示内置设备列表")
		return
	end
	util.run({ sdk.avdmanager, "list", "device" }, { env = tool_env(sdk), timeout_ms = 60000 }, function(r)
		local entries: { Entry } = if r.status == 0 then parse_device_list(r.stdout) else {}
		if #entries == 0 then
			local why = if r.status == 0 then "无法解析 avdmanager 的输出" else util.failure(r, "avdmanager")
			cb(builtin_profiles(), why .. "，显示内置设备列表")
			return
		end
		local out: { types.Profile } = {}
		for _, e in entries do
			local known = PROFILE_BY_ID[e.id]
			local name = e.name or (if known then known.name else e.id)
			local profile: types.Profile
			if known then
				profile = copy_profile(known)
				profile.name = name
				if e.oem and e.oem ~= "" then
					profile.oem = e.oem
				end
			else
				local family = if e.tag then family_of_tag(e.tag) else "phone"
				if family == "phone" then
					local low = string.lower(name)
					if string.find(low, "fold", 1, true) or string.find(low, "rollable", 1, true) then
						family = "foldable"
					elseif string.find(low, "tablet", 1, true) then
						family = "tablet"
					end
				end
				profile = { id = e.id, name = name, oem = e.oem or "Generic", family = family }
			end
			table.insert(out, profile)
		end
		order_profiles(out)
		cb(out, nil)
	end)
end

-- ---------------------------------------------------------------- creating, changing and deleting AVDs

local function avd_taken(sdk: types.Sdk, name: string): boolean
	local lower = string.lower(name)
	for _, entry in util.list(sdk.avd_home) do
		-- Case-insensitive: APFS and most Windows setups can't hold both "Pixel" and "pixel".
		local e = string.lower(entry)
		if e == lower .. ".ini" or e == lower .. ".avd" then
			return true
		end
	end
	return false
end

-- Why `name` can't be a new AVD's name; nil when fine.
function M.validate_name(sdk: types.Sdk, name: string): string?
	if name == "" then
		return "请输入虚拟设备名称"
	end
	if not safe_name(name) then
		return "AVD 名称只能包含字母、数字、. _ -"
	end
	if avd_taken(sdk, name) then
		return "已有同名虚拟设备"
	end
	return nil
end

-- The AVD's config.ini as key/value pairs, nil when the AVD or file is missing.
function M.config(sdk: types.Sdk, name: string): { [string]: string }?
	if not safe_name(name) then
		return nil
	end
	local dir = avd_dir(sdk, name)
	if dir == nil then
		return nil
	end
	return read_ini(dir .. "/config.ini")
end

-- Applies `changes` to config.ini in place ("" removes a key). Takes effect at the next start.
function M.update_config(sdk: types.Sdk, name: string, changes: { [string]: string }): string?
	if not safe_name(name) then
		return "AVD 名称无效"
	end
	local dir = avd_dir(sdk, name)
	if dir == nil then
		return "未找到虚拟设备 " .. name
	end
	local path = dir .. "/config.ini"
	local text = util.read(path, 1048576)
	if text == nil then
		return "无法读取 " .. util.tilde(path)
	end
	local ok, err = util.write(path, util.patch_ini(text, changes))
	if not ok then
		return "无法写入配置：" .. (err or "")
	end
	return nil
end

function M.set_display_name(sdk: types.Sdk, name: string, display: string): string?
	local text = util.trim(display)
	if text == "" then
		return "名称不能为空"
	end
	if string.find(text, "[%c]") then
		return "名称不能包含换行或控制字符"
	end
	return M.update_config(sdk, name, { ["avd.ini.displayname"] = text })
end

-- The emulator's log file for AVD `name`.
function M.log_path(name: string): string
	return tern.plugin.data .. "/logs/" .. name .. ".log"
end

-- Creates an AVD with avdmanager, then applies the plugin's defaults to its config.ini: keyboard,
-- GPU auto, no device frame, no forced cold boot, the display name, and RAM / storage when given.
function M.create(sdk: types.Sdk, spec: types.AvdSpec, cb: (err: string?) -> ())
	local bad = M.validate_name(sdk, spec.name)
	if bad then
		cb(bad)
		return
	end
	local problem = tool_error(sdk, sdk.avdmanager, "avdmanager")
	if problem or sdk.avdmanager == nil then
		cb(problem)
		return
	end
	local a, t, b = string.match(spec.image, "^system%-images;([^;]+);([^;]+);([^;]+)$")
	if a == nil or t == nil or b == nil then
		cb("系统镜像无效：" .. spec.image)
		return
	end
	if sdk.root and not util.exists(sdk.root .. "/system-images/" .. a .. "/" .. t .. "/" .. b) then
		cb("系统镜像尚未安装：" .. spec.image)
		return
	end
	if spec.device == "" or util.starts(spec.device, "-") then
		cb("硬件配置无效")
		return
	end
	local argv = { sdk.avdmanager, "create", "avd", "-n", spec.name, "-k", spec.image, "-d", spec.device }
	-- avdmanager asks whether to create a custom hardware profile; answer no.
	util.run(argv, { env = tool_env(sdk), stdin = "no\n", timeout_ms = 120000 }, function(r)
		if r.status ~= 0 then
			cb("创建失败：" .. util.failure(r, "avdmanager"))
			return
		end
		local display = if spec.display and util.trim(spec.display) ~= "" then util.trim(spec.display) else (string.gsub(spec.name, "_", " "))
		local changes: { [string]: string } = {
			["avd.ini.displayname"] = display,
			["hw.keyboard"] = "yes",
			["hw.gpu.enabled"] = "yes",
			["hw.gpu.mode"] = "auto",
			["showDeviceFrame"] = "no",
			["fastboot.forceColdBoot"] = "no",
		}
		if spec.ram_mb then
			changes["hw.ramSize"] = tostring(math.floor(spec.ram_mb))
		end
		if spec.storage_gb then
			changes["disk.dataPartition.size"] = tostring(math.floor(spec.storage_gb)) .. "G"
		end
		local err = M.update_config(sdk, spec.name, changes)
		cb(if err then "虚拟设备已创建，但写入配置失败：" .. err else nil)
	end)
end

-- Removes <name>.ini and the .avd folder without avdmanager.
local function remove_avd_files(sdk: types.Sdk, name: string): string?
	local dir = avd_dir(sdk, name)
	local ok, err = util.remove(sdk.avd_home .. "/" .. name .. ".ini")
	if not ok then
		return "无法删除 " .. name .. ".ini：" .. (err or "")
	end
	-- Only ever recursive-remove something that is plainly an AVD folder.
	if dir and util.ends(dir, ".avd") then
		local removed, rerr = util.remove(dir)
		if not removed then
			return "无法删除 AVD 文件夹：" .. (rerr or "")
		end
	end
	return nil
end

-- Deletes an AVD (stopped): avdmanager first, removing the files directly when that isn't possible.
function M.delete(sdk: types.Sdk, name: string, cb: (err: string?) -> ())
	if not safe_name(name) then
		cb("AVD 名称无效")
		return
	end
	if M.running(sdk)[name] then
		cb("虚拟设备正在运行，请先关闭")
		return
	end
	local function direct()
		cb(remove_avd_files(sdk, name))
	end
	if tool_error(sdk, sdk.avdmanager, "avdmanager") or sdk.avdmanager == nil then
		direct()
		return
	end
	util.run({ sdk.avdmanager, "delete", "avd", "-n", name }, { env = tool_env(sdk), timeout_ms = 60000 }, function(r)
		if r.status == 0 and not util.exists(sdk.avd_home .. "/" .. name .. ".ini") then
			cb(nil)
		else
			direct()
		end
	end)
end

-- Entries of an AVD folder that hold the guest's changes: user data, cache, snapshots, stale locks.
local function is_wipe_target(entry: string): boolean
	return entry == "userdata-qemu.img"
		or entry == "userdata-qemu.img.qcow2"
		or entry == "cache.img"
		or entry == "cache.img.qcow2"
		or entry == "snapshots"
		or util.ends(entry, ".lock")
end

-- Resets the AVD to factory state (stopped): deletes user data, cache, snapshots and stale locks.
-- The emulator rebuilds userdata from the system image at the next start.
function M.wipe(sdk: types.Sdk, name: string, cb: (err: string?) -> ())
	if not safe_name(name) then
		cb("AVD 名称无效")
		return
	end
	if M.running(sdk)[name] then
		cb("虚拟设备正在运行，请先关闭")
		return
	end
	local dir = avd_dir(sdk, name)
	if dir == nil then
		cb("未找到虚拟设备 " .. name)
		return
	end
	for _, entry in util.list(dir) do
		if is_wipe_target(entry) then
			local ok, err = util.remove(dir .. "/" .. entry)
			if not ok then
				cb("无法删除 " .. entry .. "：" .. (err or ""))
				return
			end
		end
	end
	cb(nil)
end

-- ---------------------------------------------------------------- starting and stopping

-- Launches the emulator fully detached (it outlives plugin reloads): nohup in a shell that exits at
-- once, output to the AVD's log. Calls back when launched; callers poll running() / boot_completed().
function M.start(sdk: types.Sdk, name: string, opts: { cold: boolean?, wipe: boolean?, window: boolean? }?, cb: (err: string?) -> ())
	local o: { cold: boolean?, wipe: boolean?, window: boolean? } = opts or {}
	if not safe_name(name) then
		cb("AVD 名称无效")
		return
	end
	if sdk.emulator == nil then
		cb("未找到 emulator，请先安装模拟器组件")
		return
	end
	if avd_dir(sdk, name) == nil then
		cb("未找到虚拟设备 " .. name)
		return
	end
	if M.running(sdk)[name] then
		cb("该虚拟设备已在运行")
		return
	end
	local log = M.log_path(name)
	util.mkdir(util.dirname(log))
	util.write(log, "")
	local argv = {
		"/bin/sh", "-c", 'nohup "$@" >>' .. util.shell_quote(log) .. " 2>&1 </dev/null &", "sh",
		sdk.emulator, "-avd", name, "-grpc-use-token",
	}
	if not o.window then
		table.insert(argv, "-qt-hide-window")
	end
	if o.cold then
		table.insert(argv, "-no-snapshot-load")
	end
	if o.wipe then
		table.insert(argv, "-wipe-data")
	end
	util.run(argv, { env = tool_env(sdk), timeout_ms = 15000 }, function(r)
		cb(if r.status == 0 then nil else "启动失败：" .. util.failure(r, "emulator"))
	end)
end

-- Shuts an emulator down: `adb emu kill`, else SIGTERM to its process.
function M.stop(sdk: types.Sdk, serial: string, pid: number?, cb: (err: string?) -> ())
	local function kill_process(why: string)
		if pid == nil or pid <= 1 then
			cb(why)
			return
		end
		util.run({ "/bin/sh", "-c", 'kill "$1"', "sh", tostring(math.floor(pid)) }, { timeout_ms = 5000 }, function(r)
			cb(if r.status == 0 then nil else "无法结束进程 " .. tostring(pid) .. "：" .. util.failure(r, "kill"))
		end)
	end
	adb(sdk, serial, { "emu", "kill" }, 10000, function(r)
		if r.status == 0 then
			cb(nil)
		else
			kill_process(util.failure(r, "adb"))
		end
	end)
end

-- ---------------------------------------------------------------- installing SDK components

-- Lines that only advertise the Android CLI behind the new sdkmanager.
local function is_noise(text: string): boolean
	return string.find(text, "Android CLI", 1, true) ~= nil
		or string.find(text, "android init", 1, true) ~= nil
		or string.find(text, "policies.google.com", 1, true) ~= nil
		or string.find(text, "developer.android.com/studio/terms", 1, true) ~= nil
		or string.find(text, "Terms of Service", 1, true) ~= nil
		or string.find(text, "Unpacking embedded installation", 1, true) ~= nil
end

-- A progress line without its [=====   ] bar.
local function strip_bar(text: string): string
	return util.trim((string.gsub(text, "%[[#=%-%s>]*%]", "")))
end

-- Wraps `hooks.done` so it runs once; returns the wrapper.
local function once(hooks: types.Hooks): (err: string?) -> ()
	local finished = false
	return function(err: string?)
		if finished then
			return
		end
		finished = true
		hooks.done(err)
	end
end

local function noop() end

-- Installs SDK packages ("emulator", "platform-tools", "system-images;android-35;google_apis;arm64-v8a")
-- with sdkmanager. Licenses are accepted: the Java sdkmanager's "(y/N)" prompts get "y". The UI
-- asks the user before calling this.
function M.install_package(sdk: types.Sdk, packages: { string }, hooks: types.Hooks): types.Cancel
	local done = once(hooks)
	if #packages == 0 then
		done("没有要安装的组件")
		return noop
	end
	for _, pkg in packages do
		if string.match(pkg, "^[%w%._;%-+]+$") == nil or util.starts(pkg, "-") then
			done("组件名无效：" .. pkg)
			return noop
		end
	end
	local problem = tool_error(sdk, sdk.sdkmanager, "sdkmanager")
	if problem or sdk.sdkmanager == nil then
		done(problem)
		return noop
	end
	local argv = { sdk.sdkmanager }
	if sdk.root then
		table.insert(argv, "--sdk_root=" .. sdk.root)
	end
	table.insert(argv, "--install")
	for _, pkg in packages do
		table.insert(argv, pkg)
	end

	local cancelled = false
	local child: Child? = nil
	local recent: { string } = {}
	local prompt_window = ""

	local function remember(text: string)
		table.insert(recent, text)
		if #recent > 3 then
			table.remove(recent, 1)
		end
	end

	local function handle(chunk: string)
		-- License questions: "Review licenses that have not been accepted (y/N)?" and "Accept? (y/N):".
		prompt_window = string.sub(prompt_window .. chunk, -200)
		if string.find(prompt_window, "%([yY]/[nN]%)") or string.find(prompt_window, "%[[yY]/[nN]%]") then
			prompt_window = ""
			if child then
				pcall(function()
					(child :: Child):write("y\n")
				end)
			end
		end
		for piece in string.gmatch(chunk, "[^\r\n]+") do
			local text = util.trim(piece)
			if text ~= "" and not is_noise(text) then
				local p = util.percent(text)
				if p ~= nil then
					if hooks.progress then
						hooks.progress(p, strip_bar(text))
					end
				else
					remember(text)
					if hooks.line then
						hooks.line(text)
					end
				end
			end
		end
	end

	if hooks.progress then
		hooks.progress(nil, "正在安装 " .. table.concat(packages, "、"))
	end
	local ok, err = pcall(function()
		child = tern.process.spawn(argv, {
			env = util.env(tool_env(sdk)),
			split = "chunks",
			stdout = function(data: string)
				handle(data)
			end,
			stderr = function(data: string)
				handle(data)
			end,
			exit = function(result: SpawnExit)
				child = nil
				if cancelled then
					done("已取消")
				elseif result.status == 0 then
					done(nil)
				else
					local detail = table.concat(recent, "\n")
					done(if detail ~= "" then "安装失败：" .. detail else "安装失败（退出码 " .. tostring(result.status) .. "）")
				end
			end,
		})
	end)
	if not ok then
		done("无法启动 sdkmanager：" .. tostring(err))
		return noop
	end
	return function()
		if cancelled then
			return
		end
		cancelled = true
		if child then
			pcall(function()
				(child :: Child):kill("terminate")
			end)
		end
	end
end

-- The archive of `cmdline-tools;latest` for this host in the SDK repository manifest.
local function pick_archive(xml: string, os_name: string, arm: boolean): { url: string, sha1: string, size: number? }?
	local start = string.find(xml, '<remotePackage path="cmdline-tools;latest"', 1, true)
	if start == nil then
		return nil
	end
	local stop = string.find(xml, "</remotePackage>", start, true) or #xml
	local block = string.sub(xml, start, stop)
	local any: { url: string, sha1: string, size: number? }? = nil
	local plain: { url: string, sha1: string, size: number? }? = nil
	for archive in string.gmatch(block, "<archive>(.-)</archive>") do
		local host = string.match(archive, "<host%-os>([^<]+)</host%-os>")
		local url = string.match(archive, "<url>([^<]+)</url>")
		local sha1 = string.match(archive, '<checksum type="sha1">(%x+)</checksum>')
		if host == os_name and url and sha1 then
			local item = { url = util.trim(url), sha1 = string.lower(sha1), size = tonumber(string.match(archive, "<size>(%d+)</size>")) }
			local arch = string.match(archive, "<host%-arch>([^<]+)</host%-arch>")
			if arch == nil then
				plain = plain or item
			elseif (arch == "aarch64") == arm then
				return item
			end
			any = any or item
		end
	end
	return plain or any
end

-- Whether the machine is ARM: asks the OS (a process), falling back to the sync guess in sdk.abi.
local function host_is_arm(sdk: types.Sdk, cb: (arm: boolean) -> ())
	local argv = if is_mac() then { "/usr/sbin/sysctl", "-n", "hw.optional.arm64" } else { "/usr/bin/uname", "-m" }
	util.run(argv, { timeout_ms = 5000 }, function(r)
		if r.status ~= 0 then
			cb(sdk.abi == "arm64-v8a")
			return
		end
		local out = util.trim(r.stdout)
		cb(if is_mac() then out == "1" else (out == "aarch64" or out == "arm64"))
	end)
end

-- Installs Google's command-line tools into <root>/cmdline-tools/latest the official way: read the
-- repository manifest, download the host's archive, verify its SHA-1, unzip, move into place. Needs
-- no Java and no sdkmanager. Creates the default SDK folder when there is none yet.
function M.install_cmdline_tools(sdk: types.Sdk, hooks: types.Hooks): types.Cancel
	local done = once(hooks)
	local cancelled = false
	local child: Child? = nil
	local root = sdk.root or default_root()
	local tmp = tern.plugin.data .. "/tmp"
	local zip = tmp .. "/cmdline-tools.zip"
	local unpacked = tmp .. "/cmdline-tools-unpacked"

	local function progress(p: number?, msg: string)
		if hooks.progress then
			hooks.progress(p, msg)
		end
	end
	local function cleanup()
		if util.exists(zip) then
			util.remove(zip)
		end
		if util.exists(unpacked) then
			util.remove(unpacked)
		end
	end
	local function fail(err: string)
		cleanup()
		done(err)
	end
	-- True (after finishing with "已取消") when the user cancelled while a step ran.
	local function stopped(): boolean
		if cancelled then
			fail("已取消")
		end
		return cancelled
	end

	local function install()
		progress(0.92, "正在安装")
		local script = 'set -e; mkdir -p "$(dirname "$2")"; if [ -e "$2" ]; then mv "$2" "$2.old"; fi; '
			.. 'if mv "$1" "$2"; then rm -rf "$2.old"; else rm -rf "$2"; if [ -e "$2.old" ]; then mv "$2.old" "$2"; fi; exit 1; fi'
		local dest = root .. "/cmdline-tools/latest"
		util.run({ "/bin/sh", "-c", script, "sh", unpacked .. "/cmdline-tools", dest }, { timeout_ms = 300000 }, function(r)
			if stopped() then
				return
			end
			if r.status ~= 0 then
				fail("安装失败：" .. util.failure(r, "移动文件"))
				return
			end
			cleanup()
			progress(1, "命令行工具已安装")
			done(nil)
		end)
	end

	local function unzip()
		progress(0.88, "正在解压")
		if util.exists(unpacked) then
			util.remove(unpacked)
		end
		util.run({ "unzip", "-q", "-o", zip, "-d", unpacked }, { timeout_ms = 300000 }, function(r)
			if stopped() then
				return
			end
			if r.status ~= 0 then
				fail("解压失败：" .. util.failure(r, "unzip"))
			elseif not util.exists(unpacked .. "/cmdline-tools/bin") then
				fail("压缩包里没有 cmdline-tools 目录")
			else
				install()
			end
		end)
	end

	local function verify(expected: string)
		progress(0.86, "正在校验")
		local function check(r: util.Result): boolean
			local actual = string.match(r.stdout, "^%s*(%x+)")
			return r.status == 0 and actual ~= nil and string.lower(actual) == expected
		end
		util.run({ "shasum", "-a", "1", zip }, { timeout_ms = 120000 }, function(r)
			if stopped() then
				return
			end
			if r.status == 127 then
				-- No shasum (some Linux images): try coreutils.
				util.run({ "sha1sum", zip }, { timeout_ms = 120000 }, function(r2)
					if stopped() then
						return
					end
					if check(r2) then
						unzip()
					else
						fail(if r2.status == 127 then "无法校验下载文件：缺少 shasum" else "下载文件校验失败，请重试")
					end
				end)
			elseif check(r) then
				unzip()
			else
				fail("下载文件校验失败，请重试")
			end
		end)
	end

	local function download(url: string, sha1: string)
		progress(0, "正在下载命令行工具")
		local last_error = ""
		local ok, err = pcall(function()
			child = tern.process.spawn({ util.which("curl") or "curl", "-fL", "--progress-bar", "-o", zip, url }, {
				env = util.env(),
				split = "chunks",
				stderr = function(data: string)
					local p = util.percent(data)
					if p ~= nil then
						progress(p * 0.85, string.format("正在下载命令行工具 %d%%", math.floor(p * 100)))
					end
					local msg = string.match(data, "curl:[^\r\n]*")
					if msg then
						last_error = msg
					end
				end,
				exit = function(result: SpawnExit)
					child = nil
					if stopped() then
						return
					end
					if result.status ~= 0 then
						fail("下载失败：" .. (if last_error ~= "" then last_error else "curl 退出码 " .. tostring(result.status)))
					else
						verify(sha1)
					end
				end,
			})
		end)
		if not ok then
			fail("无法启动 curl：" .. tostring(err))
		end
	end

	local function manifest(arm: boolean)
		tern.fetch("https://dl.google.com/android/repository/repository2-3.xml", { timeout_ms = 60000 }, function(r)
			if stopped() then
				return
			end
			if r.error then
				fail("无法获取下载清单：" .. r.error)
				return
			elseif r.status ~= 200 then
				fail("无法获取下载清单（HTTP " .. tostring(r.status) .. "）")
				return
			end
			local archive = pick_archive(r.body, if is_mac() then "macosx" else "linux", arm)
			if archive == nil then
				fail("下载清单里没有适合本机的命令行工具")
				return
			end
			local url = if util.starts(archive.url, "http") then archive.url else "https://dl.google.com/android/repository/" .. archive.url
			download(url, archive.sha1)
		end)
	end

	progress(nil, "正在获取下载清单")
	local made, merr = util.mkdir(tmp)
	if not made then
		fail("无法创建临时目录：" .. (merr or ""))
		return noop
	end
	local rooted, rerr = util.mkdir(root)
	if not rooted then
		fail("无法创建 SDK 目录 " .. util.tilde(root) .. "：" .. (rerr or ""))
		return noop
	end
	host_is_arm(sdk, function(arm)
		if not stopped() then
			manifest(arm)
		end
	end)
	return function()
		if cancelled then
			return
		end
		cancelled = true
		if child then
			pcall(function()
				(child :: Child):kill("terminate")
			end)
		end
	end
end

-- ---------------------------------------------------------------- talking to a running device

-- `adb install -r` an APK.
function M.install_apk(sdk: types.Sdk, serial: string, path: string, cb: (err: string?) -> ())
	adb(sdk, serial, { "install", "-r", path }, 300000, function(r)
		if r.status == 0 and string.find(r.stdout, "Success", 1, true) then
			cb(nil)
		else
			local detail = util.tail(r.stdout .. "\n" .. r.stderr, 3)
			cb("安装失败：" .. (if detail ~= "" then detail else util.failure(r, "adb")))
		end
	end)
end

-- Saves a PNG screenshot to `path`. The shell writes adb's raw output so binary bytes survive.
function M.screenshot(sdk: types.Sdk, serial: string, path: string, cb: (err: string?) -> ())
	if sdk.adb == nil then
		cb("未找到 adb，请先安装 Platform-Tools")
		return
	end
	if string.match(serial, VALID_SERIAL) == nil then
		cb("设备序列号无效")
		return
	end
	util.mkdir(util.dirname(path))
	local argv = { "/bin/sh", "-c", 'out=$1; shift; exec "$@" >"$out"', "sh", path, sdk.adb, "-s", serial, "exec-out", "screencap", "-p" }
	util.run(argv, { timeout_ms = 30000 }, function(r)
		if r.status ~= 0 then
			util.remove(path)
			cb("截图失败：" .. util.failure(r, "adb"))
		else
			cb(nil)
		end
	end)
end

-- Opens a URL in the device's browser (scheme-less input gets https://).
function M.open_url(sdk: types.Sdk, serial: string, url: string, cb: (err: string?) -> ())
	local target = util.trim(url)
	if target == "" then
		cb("请输入网址")
		return
	end
	if string.match(target, "^%a[%w+.%-]*:") == nil then
		target = "https://" .. target
	end
	-- adb joins its arguments and hands them to the device's shell: quote the URL for it.
	adb(sdk, serial, { "shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", util.shell_quote(target) }, 15000, function(r)
		-- `am start` exits 0 even when nothing can handle the intent.
		if r.status == 0 and not string.find(r.stdout, "Error", 1, true) then
			cb(nil)
		else
			local detail = util.tail(r.stdout .. "\n" .. r.stderr, 2)
			cb("无法打开网址：" .. (if detail ~= "" then detail else util.failure(r, "adb")))
		end
	end)
end

-- Switches the system's dark mode.
function M.set_dark(sdk: types.Sdk, serial: string, dark: boolean, cb: (err: string?) -> ())
	adb(sdk, serial, { "shell", "cmd", "uimode", "night", if dark then "yes" else "no" }, 10000, function(r)
		cb(if r.status == 0 then nil else "切换深色模式失败：" .. util.failure(r, "adb"))
	end)
end

-- ---------------------------------------------------------------- environment checklist

-- Where `java` came from, for the checklist.
local function java_source(sdk: types.Sdk, java: string): string
	local studio = sdk.studio
	if studio and studio.jbr and util.starts(java, studio.jbr .. "/") then
		return "Android Studio 内置 JBR"
	end
	local java_home = getenv("JAVA_HOME")
	if java_home and java == util.expand(java_home) .. "/bin/java" then
		return "JAVA_HOME"
	end
	if string.find(java, "/homebrew/", 1, true) or string.find(java, "/opt/openjdk", 1, true) then
		return "Homebrew"
	end
	return "系统"
end

-- Rows of the environment checklist, in order. `action` names what fixes a row: "cmdline-tools" →
-- install_cmdline_tools, "platform-tools" / "emulator" → install_package({ that }). The package
-- rows need the command-line tools first; their detail says so.
function M.setup(sdk: types.Sdk): { SetupRow }
	local rows: { SetupRow } = {}
	local root = sdk.root
	if root then
		table.insert(rows, {
			id = "sdk", label = "Android SDK", ok = true,
			detail = util.tilde(root) .. "（" .. (sdk.root_source or "") .. "）",
		})
	else
		table.insert(rows, {
			id = "sdk", label = "Android SDK", ok = false,
			detail = "未找到；安装命令行工具时会创建 " .. util.tilde(default_root()),
		})
	end

	local studio = sdk.studio
	table.insert(rows, {
		id = "studio", label = "Android Studio", ok = true,
		detail = if studio then (if studio.version ~= "" then studio.version else "已安装") else "未安装",
	})

	local java = sdk.java
	if java then
		local home = util.dirname(util.dirname(java))
		local major = util.read(home .. "/release", 65536)
		local version = major and string.match(major, 'JAVA_VERSION="([^"]+)"')
		table.insert(rows, {
			id = "java", label = "Java", ok = true,
			detail = (if version then "Java " .. version .. " · " else "") .. java_source(sdk, java) .. " · " .. util.tilde(java),
		})
	else
		table.insert(rows, {
			id = "java", label = "Java", ok = false,
			detail = "未找到 Java 17+；创建虚拟设备需要它（安装 Android Studio 即自带）",
		})
	end

	local tools_ok = sdk.sdkmanager ~= nil and sdk.avdmanager ~= nil
	local ct_version = sdk.versions["cmdline-tools"]
	table.insert(rows, {
		id = "cmdline-tools", label = "命令行工具 cmdline-tools", ok = tools_ok,
		detail = if tools_ok then (if ct_version then "版本 " .. ct_version else "已安装") else "未安装（下载系统镜像、创建虚拟设备需要）",
		action = if tools_ok then nil else "cmdline-tools",
	})

	local need_tools = if sdk.sdkmanager == nil then "；需要先安装命令行工具" else ""
	local pt_version = sdk.versions["platform-tools"]
	table.insert(rows, {
		id = "platform-tools", label = "Platform-Tools（adb）", ok = sdk.adb ~= nil,
		detail = if sdk.adb then (if pt_version then "版本 " .. pt_version else util.tilde(sdk.adb)) else "未安装" .. need_tools,
		action = if sdk.adb then nil else "platform-tools",
	})

	local em_version = sdk.versions.emulator
	table.insert(rows, {
		id = "emulator", label = "模拟器 emulator", ok = sdk.emulator ~= nil,
		detail = if sdk.emulator then (if em_version then "版本 " .. em_version else util.tilde(sdk.emulator)) else "未安装" .. need_tools,
		action = if sdk.emulator then nil else "emulator",
	})
	return rows
end

return M
