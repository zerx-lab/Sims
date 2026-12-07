--!strict
-- Small shared helpers: strings, ini/properties files, paths, guarded fs access, processes with
-- a login-like PATH, and human formatting. No state; safe to require from both halves.

local M = {}

function M.trim(s: string): string
	return (string.match(s, "^%s*(.-)%s*$")) or s
end

function M.starts(s: string, prefix: string): boolean
	return string.sub(s, 1, #prefix) == prefix
end

function M.ends(s: string, suffix: string): boolean
	return suffix == "" or string.sub(s, -#suffix) == suffix
end

-- Lines of `text` without their terminators; a trailing newline adds no empty line.
function M.lines(text: string): { string }
	local out = {}
	for line in string.gmatch(text, "([^\n]*)\n?") do
		table.insert(out, (string.gsub(line, "\r$", "")))
	end
	if #out > 0 and out[#out] == "" then
		table.remove(out)
	end
	return out
end

-- `key = value` / `key=value` pairs (ini, Java .properties, AVD config.ini); `#`/`;` comments
-- and `[sections]` are skipped, keys and values trimmed. Later keys win.
function M.parse_ini(text: string): { [string]: string }
	local out: { [string]: string } = {}
	for _, line in M.lines(text) do
		local l = M.trim(line)
		if l ~= "" and not string.match(l, "^[#;!]") and not string.match(l, "^%[.*%]$") then
			local k, v = string.match(l, "^([^=]-)%s*=%s*(.*)$")
			if k and v then
				out[M.trim(k)] = M.trim(v)
			end
		end
	end
	return out
end

-- Rewrites `text` (an ini file) with `changes` applied in place: changed keys keep their line,
-- new keys are appended, keys mapped to "" are removed. Line endings become "\n".
function M.patch_ini(text: string, changes: { [string]: string }): string
	local seen: { [string]: boolean } = {}
	local out: { string } = {}
	for _, line in M.lines(text) do
		local k = string.match(line, "^%s*([^#;=][^=]-)%s*=")
		local key = if k then M.trim(k) else nil
		if key and changes[key] ~= nil then
			seen[key] = true
			if changes[key] ~= "" then
				table.insert(out, key .. "=" .. changes[key])
			end
		else
			table.insert(out, line)
		end
	end
	local keys: { string } = {}
	for k, v in changes do
		if not seen[k] and v ~= "" then
			table.insert(keys, k)
		end
	end
	table.sort(keys)
	for _, k in keys do
		table.insert(out, k .. "=" .. changes[k])
	end
	return table.concat(out, "\n") .. "\n"
end

-- ---------------------------------------------------------------- paths

function M.home(): string
	return tern.getenv("HOME") or "/"
end

-- `~` and `~/x` expanded against $HOME; other paths unchanged.
function M.expand(path: string): string
	if path == "~" then
		return M.home()
	elseif M.starts(path, "~/") then
		return M.home() .. string.sub(path, 2)
	end
	return path
end

-- `path` with $HOME shown as `~`, for display.
function M.tilde(path: string): string
	local home = M.home()
	if home ~= "/" and M.starts(path, home .. "/") then
		return "~" .. string.sub(path, #home + 1)
	elseif path == home then
		return "~"
	end
	return path
end

function M.join(a: string, b: string): string
	if b == "" then
		return a
	elseif M.starts(b, "/") then
		return b
	elseif M.ends(a, "/") then
		return a .. b
	end
	return a .. "/" .. b
end

function M.basename(path: string): string
	local p = string.gsub(path, "/+$", "")
	return string.match(p, "([^/]+)$") or p
end

function M.dirname(path: string): string
	local p = string.gsub(path, "/+$", "")
	local d = string.match(p, "^(.*)/[^/]*$")
	if d == nil then
		return "."
	end
	return if d == "" then "/" else d
end

-- ---------------------------------------------------------------- guarded fs

function M.exists(path: string): boolean
	local ok, yes = pcall(tern.fs.exists, path)
	return ok and yes == true
end

-- The file's text, or nil when it can't be read. `max` caps the bytes read (use it for anything
-- that might not be a regular file).
function M.read(path: string, max: number?): string?
	local ok, text = pcall(tern.fs.read, path, max)
	if ok and type(text) == "string" then
		return text
	end
	return nil
end

function M.write(path: string, text: string): (boolean, string?)
	local ok, err = pcall(function(): any
		tern.fs.write(path, text)
		return nil
	end)
	if ok then
		return true, nil
	end
	return false, tostring(err)
end

-- Directory entries (sorted), or {} when it can't be listed.
function M.list(path: string): { string }
	local ok, names = pcall(tern.fs.list, path)
	if ok and type(names) == "table" then
		return names
	end
	return {}
end

function M.mkdir(path: string): (boolean, string?)
	local ok, err = pcall(function(): any
		tern.fs.mkdir(path)
		return nil
	end)
	if ok then
		return true, nil
	end
	return false, tostring(err)
end

function M.remove(path: string): (boolean, string?)
	local ok, err = pcall(function(): any
		tern.fs.remove(path)
		return nil
	end)
	if ok then
		return true, nil
	end
	return false, tostring(err)
end

function M.json_decode(text: string): any
	local ok, v = pcall(tern.json.decode, text)
	return if ok then v else nil
end

-- ---------------------------------------------------------------- processes

-- Directories a login shell on macOS/Linux usually has but Tern's daemon may lack.
M.EXTRA_PATH = { "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin" }

-- $PATH with the usual tool directories (Homebrew, ~/.cargo/bin) appended once each.
function M.path_env(): string
	local parts: { string } = {}
	local seen: { [string]: boolean } = {}
	local function add(dir: string)
		if dir ~= "" and not seen[dir] then
			seen[dir] = true
			table.insert(parts, dir)
		end
	end
	for dir in string.gmatch(tern.getenv("PATH") or "", "[^:]+") do
		add(dir)
	end
	for _, dir in M.EXTRA_PATH do
		add(dir)
	end
	add(M.home() .. "/.cargo/bin")
	return table.concat(parts, ":")
end

-- Environment for child processes: the augmented PATH plus `extra`.
function M.env(extra: { [string]: string }?): { [string]: string }
	local e: { [string]: string } = { PATH = M.path_env() }
	if extra then
		for k, v in extra do
			e[k] = v
		end
	end
	return e
end

-- The first executable named `name` on the augmented PATH (or among `dirs` first).
function M.which(name: string, dirs: { string }?): string?
	if dirs then
		for _, d in dirs do
			local p = M.join(d, name)
			if M.exists(p) then
				return p
			end
		end
	end
	for dir in string.gmatch(M.path_env(), "[^:]+") do
		local p = M.join(dir, name)
		if M.exists(p) then
			return p
		end
	end
	return nil
end

export type Result = { status: number, stdout: string, stderr: string, timed_out: boolean }

-- tern.process.run that never raises: a program that can't start reports status 127 with the
-- error as stderr. `opts.env` is merged over `M.env()`; `timeout_ms` defaults to 60 s.
function M.run(argv: { string }, opts: { cwd: string?, env: { [string]: string }?, stdin: string?, timeout_ms: number? }?, cb: (r: Result) -> ())
	local o = opts or ({} :: { cwd: string?, env: { [string]: string }?, stdin: string?, timeout_ms: number? })
	local full: ProcessOptions = {
		cwd = o.cwd,
		env = M.env(o.env),
		stdin = o.stdin,
		timeout_ms = o.timeout_ms or 60000,
	}
	local ok, err = pcall(function(): any
		tern.process.run(argv, full, function(r: ProcessResult)
			cb({ status = r.status, stdout = r.stdout, stderr = r.stderr, timed_out = r.timed_out })
		end)
		return nil
	end)
	if not ok then
		cb({ status = 127, stdout = "", stderr = tostring(err), timed_out = false })
	end
end

-- The last `n` non-blank lines of `text`, joined: the useful end of an error output.
function M.tail(text: string, n: number): string
	local out: { string } = {}
	for line in string.gmatch(text, "[^\r\n]+") do
		if string.match(line, "%S") then
			table.insert(out, line)
			if #out > n then
				table.remove(out, 1)
			end
		end
	end
	return table.concat(out, "\n")
end

-- A failed process as one message: its stderr tail, else stdout's, else the exit status.
function M.failure(r: Result, what: string?): string
	if r.timed_out then
		return (what or "命令") .. "超时"
	end
	local msg = M.tail(r.stderr, 4)
	if msg == "" then
		msg = M.tail(r.stdout, 4)
	end
	if msg == "" then
		msg = (what or "命令") .. "失败（退出码 " .. tostring(r.status) .. "）"
	end
	return msg
end

-- POSIX single-quoted shell word.
function M.shell_quote(s: string): string
	if string.match(s, "^[%w%._/:=@%-+,]+$") then
		return s
	end
	return "'" .. string.gsub(s, "'", "'\\''") .. "'"
end

-- Percent-encodes everything but unreserved characters (RFC 3986).
function M.url_encode(s: string): string
	return (string.gsub(s, "[^%w%-%._~]", function(c: string): string
		return string.format("%%%02X", string.byte(c))
	end))
end

function M.url_decode(s: string): string
	local plus = string.gsub(s, "+", " ")
	return (string.gsub(plus, "%%(%x%x)", function(h: string): string
		return string.char(tonumber(h, 16) or 63)
	end))
end

-- `a=1&b=x%20y` → { a = "1", b = "x y" }.
function M.parse_query(q: string): { [string]: string }
	local out: { [string]: string } = {}
	for pair in string.gmatch(q, "[^&]+") do
		local k, v = string.match(pair, "^([^=]*)=(.*)$")
		if k and v then
			out[M.url_decode(k)] = M.url_decode(v)
		else
			out[M.url_decode(pair)] = ""
		end
	end
	return out
end

-- The last percentage printed on `line` ("[====   ] 45% Downloading"), as 0..1.
function M.percent(line: string): number?
	local last: string? = nil
	for p in string.gmatch(line, "(%d+%.?%d*)%%") do
		last = p
	end
	local n = if last then tonumber(last) else nil
	if n == nil then
		return nil
	end
	return math.clamp(n / 100, 0, 1)
end

-- ---------------------------------------------------------------- formatting

-- 1536 → "1.5 KB", 3.2e9 → "3.2 GB" (powers of 1024, one decimal under 10).
function M.size(bytes: number?): string
	if bytes == nil then
		return "—"
	end
	local units = { "B", "KB", "MB", "GB", "TB" }
	local v = bytes
	local i = 1
	while v >= 1024 and i < #units do
		v /= 1024
		i += 1
	end
	if i == 1 then
		return string.format("%d B", v)
	end
	return if v < 10 then string.format("%.1f %s", v, units[i]) else string.format("%d %s", math.floor(v + 0.5), units[i])
end

-- A duration in ms as "4m 12s", "12s", "1h 3m".
function M.duration(ms: number): string
	local s = math.max(0, math.floor(ms / 1000))
	if s < 60 then
		return tostring(s) .. "s"
	elseif s < 3600 then
		return string.format("%dm %ds", s // 60, s % 60)
	end
	return string.format("%dh %dm", s // 3600, (s % 3600) // 60)
end

-- Elapsed time since `then_ms` (tern.now() clock) in Chinese: "刚刚", "3 分钟前", "2 小时前".
function M.ago(now_ms: number, then_ms: number): string
	local s = math.max(0, (now_ms - then_ms) / 1000)
	if s < 10 then
		return "刚刚"
	elseif s < 60 then
		return string.format("%d 秒前", math.floor(s))
	elseif s < 3600 then
		return string.format("%d 分钟前", math.floor(s / 60))
	elseif s < 86400 then
		return string.format("%d 小时前", math.floor(s / 3600))
	end
	return string.format("%d 天前", math.floor(s / 86400))
end

-- Stable sort by a key function (Luau's table.sort isn't stable).
function M.sort_by<T>(list: { T }, key: (T) -> string)
	local idx: { [T]: number } = {}
	for i, v in list do
		idx[v] = i
	end
	table.sort(list, function(a: T, b: T): boolean
		local ka, kb = key(a), key(b)
		if ka ~= kb then
			return ka < kb
		end
		return idx[a] < idx[b]
	end)
end

-- Natural comparison key: digit runs zero-padded so "API 9" sorts before "API 10".
function M.natural(s: string): string
	return (string.gsub(string.lower(s), "%d+", function(d: string): string
		return string.rep("0", math.max(0, 8 - #d)) .. d
	end))
end

return M
