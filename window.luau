-- Tab Alert Flash v0.4.1:
--   - Active tab (.on): elevated Liquid Glass focus lens (theme-harmonious polarity, luminous rim & neutral anchor pill)
--   - Running (working): understated breathing mist + focused left light bar
--   - Done: fixed emerald green liquid-glass gradient
--   - Waiting for input/choice: fixed amber yellow liquid-glass gradient
--   - Failed / error: fixed crimson red liquid-glass gradient
-- Includes local kv persistence and optional cross-machine bidirectional sync via tern-alert-sync.

type AlertKind = "done" | "waiting" | "failed"
type AlertEntry = {
	host: string,
	pane: string,
	kind: AlertKind,
}

local P52 = 4503599627370496 -- 2^52: remote packed pane flag
local P46 = 70368744177664 -- 2^46: remote host slot shift in Lua pane id
local P20 = 1048576 -- 2^20: generation shift in Lua pane id
local E9 = 1000000000

local unread: { [string]: AlertEntry } = {}
local seen_active: { [string]: boolean } = {}
local enabled = true
local unloaded = false

-- Live host / pane topology maps (rebuilt from cx)
local local_host_key = "local"
local slot_to_host: { [number]: string } = {}
local host_to_slot: { [string]: number } = {}
local alive_keys: { [string]: boolean } = {}
local pane_to_key: { [number]: string } = {}
local pane_to_parts: { [number]: { host: string, pane: string } } = {}
local last_active_keys: { [string]: { host: string, pane: string } } = {}

-- Sync hub state
local sync_urls: { string } = {}
local sync_token: string? = nil
local active_url_idx = 1
local sync_rev = -1
local pending_posts = 0
local poll_in_flight = false
local poll_backoff_ms = 1000
local sync_connected = false
local sync_last_err: string? = nil

-- Decode Lua pane number (< 2^53) -> (host_slot, raw_pane_decimal_string).
-- Local panes (< 2^52): slot = 0, raw = pane.
-- Remote panes: bit52=1 | slot[51:46] | gen[45:20] | seq[19:0] -> raw u64 = (gen << 32) | seq.
local function decode_lua_pane(pane: number): (number, string)
	if pane < P52 then
		return 0, string.format("%.0f", pane)
	end
	local rem = pane - P52
	local slot = math.floor(rem / P46)
	local rem2 = rem - slot * P46
	local gen = math.floor(rem2 / P20)
	local seq = rem2 - gen * P20

	-- Exact base-1e9 limb math for gen * 2^32 + seq (2^32 = 4 * 1e9 + 294967296)
	local g_hi = math.floor(gen / 10000)
	local g_lo = gen - g_hi * 10000
	local lo = g_hi * 672960000 + g_lo * 294967296 + seq
	local carry = math.floor(lo / E9)
	lo = lo - carry * E9
	local hi = gen * 4 + g_hi * 2949 + carry
	if hi > 0 then
		return slot, string.format("%.0f%09.0f", hi, lo)
	end
	return slot, string.format("%.0f", lo)
end

-- Encode (host_slot, raw_pane_decimal_string) -> exact DOM data-pane 64-bit decimal string.
-- slot == 0: raw_pane directly.
-- slot >= 1: (slot << 56) | raw_pane (2^56 = 72057594 * 1e9 + 37927936).
local function encode_dom_pane(slot: number, raw_pane: string): string
	if slot == 0 then
		return raw_pane
	end
	local len = #raw_pane
	local r_hi = 0
	local r_lo = 0
	if len > 9 then
		r_hi = tonumber(string.sub(raw_pane, 1, len - 9)) or 0
		r_lo = tonumber(string.sub(raw_pane, len - 8)) or 0
	else
		r_lo = tonumber(raw_pane) or 0
	end
	local lo = slot * 37927936 + r_lo
	local carry = math.floor(lo / E9)
	lo = lo - carry * E9
	local hi = slot * 72057594 + r_hi + carry
	return string.format("%.0f%09.0f", hi, lo)
end

local function extract_host_from_text(s: string): string?
	local m = string.match(s, "as%s+[^@%s]+@([^%s%(%)]+)")
	if m and #m > 0 then
		return m
	end
	local m2 = string.match(s, "[^@%s]+@([^%s%(%)]+)")
	if m2 and #m2 > 0 then
		return m2
	end
	return nil
end

local function extract_host_from_identity(ident: any, depth: number): string?
	if ident == nil or depth > 4 then
		return nil
	end
	local t = type(ident)
	if t == "string" then
		return extract_host_from_text(ident)
	end
	if t ~= "table" then
		return nil
	end
	for _, field in ipairs({ "hostname", "host", "machine", "node", "target", "remote", "peer", "as", "user_host", "display", "summary", "text" }) do
		local v = ident[field]
		if type(v) == "string" and #v > 0 then
			local extracted = extract_host_from_text(v)
			if extracted then
				return extracted
			end
			if field == "hostname" or field == "host" or field == "machine" or field == "node" then
				return v
			end
		end
	end
	local n = #ident
	if n > 0 then
		for i = n, 1, -1 do
			local found = extract_host_from_identity(ident[i], depth + 1)
			if found then
				return found
			end
		end
	end
	for _, v in pairs(ident) do
		local found = extract_host_from_identity(v, depth + 1)
		if found then
			return found
		end
	end
	return nil
end

local function canonical_host_key(h: any): string
	if h.kind == "local" then
		if type(h.name) == "string" and #h.name > 0 then
			return h.name
		end
	end
	local from_id = extract_host_from_identity(h.identity, 0)
	if from_id and #from_id > 0 then
		return from_id
	end
	if type(h.name) == "string" and #h.name > 0 then
		return h.name
	end
	return "host-" .. tostring(h.id or 0)
end

local function make_key(host: string, raw_pane: string): string
	return host .. ":" .. raw_pane
end

local function save_kv()
	pcall(function()
		tern.kv.set("unread", unread)
	end)
end

local function load_kv()
	local ok, data = pcall(function()
		return tern.kv.get("unread")
	end)
	if not ok or type(data) ~= "table" then
		return
	end
	for k, v in pairs(data) do
		if type(k) == "string" and type(v) == "table" then
			local host = v.host
			local pane = v.pane
			local kind = v.kind
			if type(host) == "string" and type(pane) == "string" and (kind == "done" or kind == "waiting" or kind == "failed") then
				unread[k] = { host = host, pane = pane, kind = kind }
			end
		end
	end
end

local function load_sync_config()
	local path = tern.plugin.data .. "/sync.json"
	if not tern.fs.exists(path) then
		return
	end
	local ok, raw = pcall(tern.fs.read, path, 65536)
	if not ok or type(raw) ~= "string" then
		return
	end
	local dok, cfg = pcall(tern.json.decode, raw)
	if not dok or type(cfg) ~= "table" then
		return
	end
	if type(cfg.token) == "string" and #cfg.token >= 16 then
		sync_token = cfg.token
	end
	if type(cfg.urls) == "table" then
		local list: { string } = {}
		for _, u in ipairs(cfg.urls) do
			if type(u) == "string" and (string.sub(u, 1, 7) == "http://" or string.sub(u, 1, 8) == "https://") then
				local clean = string.gsub(u, "/+$", "")
				table.insert(list, clean)
			end
		end
		sync_urls = list
	end
end

local function is_sync_configured(): boolean
	return sync_token ~= nil and #sync_urls > 0
end

local function current_sync_url(): string?
	if #sync_urls == 0 then
		return nil
	end
	if active_url_idx < 1 or active_url_idx > #sync_urls then
		active_url_idx = 1
	end
	return sync_urls[active_url_idx]
end

local function rotate_sync_url()
	if #sync_urls > 1 then
		active_url_idx = (active_url_idx % #sync_urls) + 1
	end
end

local function get_tab_keys(tab_id: number?, cx: any): { [string]: { host: string, pane: string } }
	local out: { [string]: { host: string, pane: string } } = {}
	if tab_id == nil or not cx then
		return out
	end
	for _, p in ipairs(cx.session:panes()) do
		if p.tab == tab_id then
			local parts = pane_to_parts[p.pane]
			if parts then
				out[make_key(parts.host, parts.pane)] = parts
			end
		end
	end
	return out
end

local function refresh_host_maps(cx: any)
	if not cx then
		return
	end
	local new_slot_to_host: { [number]: string } = {}
	local new_host_to_slot: { [string]: number } = {}

	for _, h in ipairs(cx.hosts:list()) do
		local hkey = canonical_host_key(h)
		local slot = 0
		if h.kind == "local" then
			slot = 0
			local_host_key = hkey
		else
			slot = tonumber(h.id) or 0
			if type(h.panes) == "table" and #h.panes > 0 then
				local p_slot = decode_lua_pane(h.panes[1])
				if p_slot > 0 then
					slot = p_slot
				end
			end
		end
		new_slot_to_host[slot] = hkey
		if h.kind == "local" or h.state == "connected" then
			new_host_to_slot[hkey] = slot
		end
	end

	slot_to_host = new_slot_to_host
	host_to_slot = new_host_to_slot

	local new_alive: { [string]: boolean } = {}
	local new_pane_to_key: { [number]: string } = {}
	local new_pane_to_parts: { [number]: { host: string, pane: string } } = {}

	for _, p in ipairs(cx.session:panes()) do
		local slot, raw = decode_lua_pane(p.pane)
		local hkey = slot_to_host[slot]
		if hkey then
			local k = make_key(hkey, raw)
			new_alive[k] = true
			new_pane_to_key[p.pane] = k
			new_pane_to_parts[p.pane] = { host = hkey, pane = raw }
		end
	end

	alive_keys = new_alive
	pane_to_key = new_pane_to_key
	pane_to_parts = new_pane_to_parts

	local focused = cx.session:focused()
	if focused then
		local active_tab = cx.session:tab_of(focused)
		if active_tab ~= nil then
			last_active_keys = get_tab_keys(active_tab, cx)
		else
			local parts = pane_to_parts[focused]
			last_active_keys = {}
			if parts then
				last_active_keys[make_key(parts.host, parts.pane)] = parts
			end
		end
	end
end

local function resolve_pane_parts(pane: number, cx: any?): (string?, string?, string?)
	local parts = pane_to_parts[pane]
	if parts then
		return parts.host, parts.pane, make_key(parts.host, parts.pane)
	end
	if cx then
		refresh_host_maps(cx)
		parts = pane_to_parts[pane]
		if parts then
			return parts.host, parts.pane, make_key(parts.host, parts.pane)
		end
	end
	local slot, raw = decode_lua_pane(pane)
	local hkey = slot_to_host[slot]
	if not hkey then
		return nil, nil, nil
	end
	return hkey, raw, make_key(hkey, raw)
end

local function is_in_active_tab(pane: number, cx: any): boolean
	local focused = cx.session:focused()
	if not focused then
		return false
	end
	if focused == pane then
		return true
	end
	local active_tab = cx.session:tab_of(focused)
	local pane_tab = cx.session:tab_of(pane)
	return active_tab ~= nil and pane_tab == active_tab
end

local ACTIVE_SEL = ":is(nav.tn-vt button.nav-row.on, nav#tabbar button.tt.on)"
local ACTIVE_H_SEL = "nav#tabbar button.tt.on"
local TAB_BASE = ":is(nav.tn-vt button.nav-row, nav#tabbar button.tt):not(.on)"
local WORKING_SEL = TAB_BASE .. ':is(.working, :has([data-st="working"]))'
local WORKING_H_SEL = 'nav#tabbar button.tt:not(.on):is(.working, :has([data-st="working"]))'

-- Elevated Liquid Glass focus lens for the currently active tab (.on).
-- Preserves native light/dark theme polarity while lifting the active tab clearly
-- above idle and background-status tabs via frosted glass, crisp specular rim,
-- subtle elevation shadow, bold title, and a clean neutral anchor bar.
local function build_active_tab_rules(): string
	return string.format(
		[[%s {
	border-radius: 10px;
	color: var(--t1);
	background-color: light-dark(
		rgb(255 255 255 / 86%%),
		color-mix(in srgb, var(--t1) 13%%, transparent)
	);
	background-image:
		linear-gradient(
			180deg,
			light-dark(rgb(255 255 255 / 92%%), rgb(255 255 255 / 14%%)) 0%%,
			light-dark(rgb(255 255 255 / 38%%), rgb(255 255 255 / 3%%)) 48%%,
			transparent 56%%,
			light-dark(rgb(15 23 42 / 3%%), rgb(0 0 0 / 12%%)) 100%%
		),
		linear-gradient(
			102deg,
			light-dark(
				color-mix(in srgb, var(--accent) 7%%, transparent),
				color-mix(in srgb, var(--t1) 6%%, transparent)
			) 0%%,
			transparent 65%%
		);
	backdrop-filter: glass(
		0.58 100%%,
		light-dark(
			rgb(255 255 255 / 50%%),
			color-mix(in srgb, var(--t1) 8%%, transparent)
		)
	);
	box-shadow:
		inset 0 1px 0 light-dark(rgb(255 255 255 / 95%%), rgb(255 255 255 / 32%%)),
		inset 0 -1px 0 light-dark(rgb(15 23 42 / 6%%), rgb(0 0 0 / 24%%)),
		inset 0 0 0 1.25px light-dark(
			color-mix(in srgb, var(--accent) 38%%, rgb(15 23 42 / 14%%)),
			rgb(255 255 255 / 30%%)
		),
		0 2px 10px -2px light-dark(rgb(15 23 42 / 14%%), rgb(0 0 0 / 44%%)),
		0 1px 2px light-dark(rgb(15 23 42 / 8%%), rgb(0 0 0 / 26%%));
	transition:
		background-color 0.2s var(--ease),
		box-shadow 0.2s var(--ease),
		backdrop-filter 0.2s var(--ease);
}
%s:hover {
	background-color: light-dark(
		rgb(255 255 255 / 92%%),
		color-mix(in srgb, var(--t1) 17%%, transparent)
	);
	box-shadow:
		inset 0 1px 0 light-dark(rgb(255 255 255 / 100%%), rgb(255 255 255 / 40%%)),
		inset 0 -1px 0 light-dark(rgb(15 23 42 / 7%%), rgb(0 0 0 / 24%%)),
		inset 0 0 0 1.25px light-dark(
			color-mix(in srgb, var(--accent) 48%%, rgb(15 23 42 / 16%%)),
			rgb(255 255 255 / 40%%)
		),
		0 3px 12px -2px light-dark(rgb(15 23 42 / 16%%), rgb(0 0 0 / 48%%)),
		0 1px 2px light-dark(rgb(15 23 42 / 10%%), rgb(0 0 0 / 28%%));
}
%s:not(.arrive)::before {
	content: "";
	position: absolute;
	left: 3px;
	top: 5px;
	bottom: 5px;
	width: 3px;
	border-radius: 999px;
	pointer-events: none;
	opacity: 1;
	background: light-dark(
		color-mix(in srgb, var(--t1) 78%%, var(--accent)),
		rgb(255 255 255 / 90%%)
	);
	box-shadow: 0 0 6px light-dark(
		color-mix(in srgb, var(--accent) 32%%, transparent),
		rgb(255 255 255 / 42%%)
	);
}
%s:not(.arrive)::before {
	left: 10px;
	right: 10px;
	top: auto;
	bottom: 2px;
	width: auto;
	height: 2.5px;
}
%s :is(.lbl, .nm) {
	font-weight: 600;
}
%s:not(.working) :is(.lbl, .nm) {
	color: var(--t1);
}]],
		ACTIVE_SEL,
		ACTIVE_SEL,
		ACTIVE_SEL,
		ACTIVE_H_SEL,
		ACTIVE_SEL,
		ACTIVE_SEL
	)
end

local function make_pane_selectors(dom_ids: { string }): (string, string)
	local parts = {}
	for _, id in ipairs(dom_ids) do
		table.insert(parts, string.format('[data-pane="%s"]', id))
	end
	local has_list = table.concat(parts, ", ")
	return string.format("%s:has(%s)", TAB_BASE, has_list),
		string.format("nav#tabbar button.tt:not(.on):has(%s)", has_list)
end

-- Build a fixed liquid-glass gradient rule (for done / failed / waiting).
local function build_fixed_glass_rules(
	sel: string,
	h_sel: string,
	hue: string,
	hue_hi: string,
	hue_tail: string,
	frost: string,
	glass_pct: string,
	grad_start: string,
	grad_mid: string,
	border_pct: string,
	glow_pct: string
): string
	local specular =
		"linear-gradient(180deg, light-dark(rgb(255 255 255 / 48%), rgb(255 255 255 / 12%)) 0%, light-dark(rgb(255 255 255 / 14%), rgb(255 255 255 / 2%)) 45%, transparent 55%, light-dark(rgb(0 0 0 / 3%), rgb(0 0 0 / 10%)) 100%)"
	local wash = string.format(
		"linear-gradient(102deg, color-mix(in srgb, %s %s, transparent) 0%%, color-mix(in srgb, %s %s, transparent) 44%%, color-mix(in srgb, %s 6%%, transparent) 82%%, transparent 100%%)",
		hue_hi,
		grad_start,
		hue,
		grad_mid,
		hue_tail
	)
	local aura = string.format(
		"radial-gradient(circle at 0%% 50%%, color-mix(in srgb, %s 24%%, transparent) 0%%, transparent 60%%)",
		hue_hi
	)

	local body = string.format(
		[[%s {
	animation: none;
	border-radius: 10px;
	background-color: color-mix(in srgb, %s 7%%, transparent);
	background-image:
		%s,
		%s,
		%s;
	backdrop-filter: glass(%s 100%%, color-mix(in srgb, %s %s, transparent));
	box-shadow:
		inset 0 1px 0 light-dark(rgb(255 255 255 / 66%%), rgb(255 255 255 / 18%%)),
		inset 0 -1px 0 light-dark(rgb(255 255 255 / 22%%), rgb(255 255 255 / 5%%)),
		inset 0 0 0 1px color-mix(in srgb, %s %s, transparent),
		inset 14px 0 20px -10px color-mix(in srgb, %s 42%%, transparent),
		0 2px 10px -3px color-mix(in srgb, %s %s, transparent);
	transition:
		background-color 0.28s var(--ease),
		box-shadow 0.28s var(--ease),
		backdrop-filter 0.28s var(--ease),
		filter 0.18s var(--ease);
}
%s:hover {
	background-color: color-mix(in srgb, %s 12%%, transparent);
	filter: brightness(1.07);
}
%s:not(.arrive)::before {
	content: "";
	position: absolute;
	left: 3px;
	top: 5px;
	bottom: 5px;
	width: 3px;
	border-radius: 999px;
	pointer-events: none;
	animation: none;
	opacity: 1;
	background: linear-gradient(180deg, %s 0%%, %s 52%%, %s 100%%);
	box-shadow: 0 0 8px color-mix(in srgb, %s 65%%, transparent);
}
%s:not(.arrive)::before {
	left: 10px;
	right: 10px;
	top: auto;
	bottom: 2px;
	width: auto;
	height: 2.5px;
	background: linear-gradient(90deg, %s 0%%, %s 52%%, %s 100%%);
}]],
		sel,
		hue,
		specular,
		wash,
		aura,
		frost,
		hue,
		glass_pct,
		hue,
		border_pct,
		hue_hi,
		hue,
		glow_pct,
		sel,
		hue,
		sel,
		hue_hi,
		hue,
		hue_tail,
		hue,
		h_sel,
		hue_hi,
		hue,
		hue_tail
	)
	return body
end

-- Build the understated breathing cyan-blue rule for actively working agents.
-- Keeps background whisper-light so the left breathing bar carries live status
-- without overpowering the active tab capsule or finished state pills.
local function build_working_glass_rules(): (string, string)
	local specular =
		"linear-gradient(180deg, light-dark(rgb(255 255 255 / 30%), rgb(255 255 255 / 7%)) 0%, transparent 50%)"
	local wash =
		"linear-gradient(100deg, color-mix(in srgb, var(--a1) 11%, transparent) 0%, color-mix(in srgb, var(--accent) 5%, transparent) 38%, transparent 72%)"
	local aura =
		"radial-gradient(circle at 0% 50%, color-mix(in srgb, var(--a1) 13%, transparent) 0%, transparent 46%)"

	local rule = string.format(
		[[%s {
	border-radius: 10px;
	background-image:
		%s,
		%s,
		%s;
	animation: taf-glass-working-breathe 2.4s ease-in-out infinite;
	transition:
		background-color 0.28s var(--ease),
		box-shadow 0.28s var(--ease),
		backdrop-filter 0.28s var(--ease),
		filter 0.18s var(--ease);
}
%s:hover {
	filter: brightness(1.05);
}
%s:not(.arrive)::before {
	content: "";
	position: absolute;
	left: 3px;
	top: 6px;
	bottom: 6px;
	width: 2.5px;
	border-radius: 999px;
	pointer-events: none;
	background: linear-gradient(180deg, var(--a1) 0%%, var(--accent) 52%%, var(--a2) 100%%);
	animation: taf-bar-working-breathe 2.4s ease-in-out infinite;
}
%s:not(.arrive)::before {
	left: 12px;
	right: 12px;
	top: auto;
	bottom: 2px;
	width: auto;
	height: 2px;
	background: linear-gradient(90deg, var(--a1) 0%%, var(--accent) 52%%, var(--a2) 100%%);
}]],
		WORKING_SEL,
		specular,
		wash,
		aura,
		WORKING_SEL,
		WORKING_SEL,
		WORKING_H_SEL
	)

	local reduced = string.format(
		[[	%s {
		animation: none;
		background-color: color-mix(in srgb, var(--accent) 5%%, transparent);
		backdrop-filter: glass(0.22 60%%, color-mix(in srgb, var(--accent) 6%%, transparent));
		box-shadow:
			inset 0 1px 0 light-dark(rgb(255 255 255 / 40%%), rgb(255 255 255 / 10%%)),
			inset 0 0 0 1px color-mix(in srgb, var(--accent) 20%%, transparent),
			inset 12px 0 16px -10px color-mix(in srgb, var(--a1) 22%%, transparent);
	}
	%s:not(.arrive)::before {
		animation: none;
		opacity: 0.85;
		box-shadow: 0 0 5px color-mix(in srgb, var(--a1) 55%%, transparent);
	}]],
		WORKING_SEL,
		WORKING_SEL
	)

	return rule, reduced
end

local function rebuild_css()
	if not enabled then
		tern.css("active", "")
		return
	end

	local done_ids: { string } = {}
	local failed_ids: { string } = {}
	local waiting_ids: { string } = {}

	local has_alive = next(alive_keys) ~= nil

	for key, entry in pairs(unread) do
		local slot = host_to_slot[entry.host]
		if slot ~= nil and (not has_alive or alive_keys[key]) then
			local dom_id = encode_dom_pane(slot, entry.pane)
			if entry.kind == "waiting" then
				table.insert(waiting_ids, dom_id)
			elseif entry.kind == "failed" then
				table.insert(failed_ids, dom_id)
			else
				table.insert(done_ids, dom_id)
			end
		end
	end

	table.sort(done_ids)
	table.sort(failed_ids)
	table.sort(waiting_ids)

	local rules: { string } = {}

	table.insert(rules, build_active_tab_rules())

	-- Cascade order (equal specificity, later wins on multi-pane tabs):
	-- done (fixed green) < failed (fixed red) < working (breathing cyan-blue) < waiting (fixed amber)
	if #done_ids > 0 then
		local sel, h_sel = make_pane_selectors(done_ids)
		table.insert(
			rules,
			build_fixed_glass_rules(
				sel,
				h_sel,
				"var(--ok)",
				"color-mix(in srgb, var(--ok) 74%, var(--a1))",
				"color-mix(in srgb, var(--ok) 80%, #0d6b45)",
				"0.42",
				"15%",
				"28%",
				"14%",
				"38%",
				"24%"
			)
		)
	end

	if #failed_ids > 0 then
		local sel, h_sel = make_pane_selectors(failed_ids)
		table.insert(
			rules,
			build_fixed_glass_rules(
				sel,
				h_sel,
				"var(--bad)",
				"color-mix(in srgb, var(--bad) 78%, #ff9ea6)",
				"color-mix(in srgb, var(--bad) 82%, #8c1726)",
				"0.46",
				"18%",
				"32%",
				"16%",
				"44%",
				"28%"
			)
		)
	end

	local working_rule, working_reduced = build_working_glass_rules()
	table.insert(rules, working_rule)

	local waiting_parts = { '[data-st="waiting"]' }
	for _, id in ipairs(waiting_ids) do
		table.insert(waiting_parts, string.format('[data-pane="%s"]', id))
	end
	local waiting_has = table.concat(waiting_parts, ", ")
	local waiting_sel = string.format("%s:has(%s)", TAB_BASE, waiting_has)
	local waiting_h_sel = string.format("nav#tabbar button.tt:not(.on):has(%s)", waiting_has)
	table.insert(
		rules,
		build_fixed_glass_rules(
			waiting_sel,
			waiting_h_sel,
			"var(--warn)",
			"color-mix(in srgb, var(--warn) 76%, #fff1a8)",
			"color-mix(in srgb, var(--warn) 82%, var(--ink-pen))",
			"0.46",
			"18%",
			"32%",
			"17%",
			"46%",
			"28%"
		)
	)

	local css = table.concat(rules, "\n")
		.. "\n@media (prefers-reduced-motion: reduce) {\n"
		.. working_reduced
		.. "\n}\n"

	tern.css("active", css)
end

local function apply_remote_snapshot(rev: number, entries: any, cx: any?)
	if cx then
		refresh_host_maps(cx)
	end
	if type(entries) ~= "table" then
		sync_rev = rev
		rebuild_css()
		return
	end
	local next_unread: { [string]: AlertEntry } = {}
	for k, v in pairs(entries) do
		if type(k) == "string" and type(v) == "table" then
			local host = v.host
			local pane = v.pane
			local kind = v.kind
			if type(host) == "string" and type(pane) == "string" and (kind == "done" or kind == "waiting" or kind == "failed") then
				next_unread[k] = { host = host, pane = pane, kind = kind }
			end
		end
	end
	sync_rev = rev
	unread = next_unread
	save_kv()
	rebuild_css()
end

local function push_ops(ops: { any })
	if unloaded or not is_sync_configured() or #ops == 0 then
		return
	end
	local url = current_sync_url()
	if not url or not sync_token then
		return
	end
	local body = tern.json.encode({
		source = local_host_key,
		ops = ops,
	})
	pending_posts += 1
	tern.fetch(url .. "/events", {
		method = "POST",
		headers = {
			["Content-Type"] = "application/json",
			["X-Sync-Token"] = sync_token,
		},
		body = body,
		timeout_ms = 5000,
	}, function(res, cx)
		pending_posts = math.max(0, pending_posts - 1)
		if unloaded then
			return
		end
		if res.error or res.status ~= 200 then
			sync_connected = false
			sync_last_err = res.error or ("HTTP " .. tostring(res.status))
			rotate_sync_url()
			return
		end
		sync_connected = true
		sync_last_err = nil
		local ok, data = pcall(tern.json.decode, res.body)
		if ok and type(data) == "table" and data.ok and type(data.rev) == "number" then
			if pending_posts == 0 and data.entries ~= nil then
				apply_remote_snapshot(data.rev, data.entries, cx)
			elseif data.rev > sync_rev then
				sync_rev = data.rev
			end
		end
	end)
end

local start_poll: () -> ()

local function schedule_poll(delay_ms: number)
	if unloaded or not is_sync_configured() then
		return
	end
	tern.timer(delay_ms, function(_cx)
		if not unloaded then
			start_poll()
		end
	end)
end

start_poll = function()
	if unloaded or poll_in_flight or not is_sync_configured() then
		return
	end
	local url = current_sync_url()
	if not url or not sync_token then
		return
	end
	poll_in_flight = true
	local query = if sync_rev >= 0
		then string.format("/state?since=%d&wait=25", sync_rev)
		else "/state?wait=0"
	local timeout = if sync_rev >= 0 then 30000 else 5000
	tern.fetch(url .. query, {
		method = "GET",
		headers = {
			["X-Sync-Token"] = sync_token,
		},
		timeout_ms = timeout,
	}, function(res, cx)
		poll_in_flight = false
		if unloaded then
			return
		end
		if res.error or res.status ~= 200 then
			sync_connected = false
			sync_last_err = res.error or ("HTTP " .. tostring(res.status))
			rotate_sync_url()
			local delay = poll_backoff_ms
			poll_backoff_ms = math.min(15000, poll_backoff_ms * 2)
			schedule_poll(delay)
			return
		end
		sync_connected = true
		sync_last_err = nil
		poll_backoff_ms = 1000
		local ok, data = pcall(tern.json.decode, res.body)
		if ok and type(data) == "table" and data.ok and type(data.rev) == "number" then
			if data.entries ~= nil and pending_posts == 0 then
				apply_remote_snapshot(data.rev, data.entries, cx)
			elseif cx then
				refresh_host_maps(cx)
				rebuild_css()
			end
		end
		schedule_poll(50)
	end)
end

local function set_pane_unread(pane: number, kind: AlertKind?, cx: any?, op_override: string?)
	if cx then
		refresh_host_maps(cx)
	end
	local host, raw, key = resolve_pane_parts(pane, cx)
	if not host or not raw or not key then
		return
	end

	if kind ~= nil and cx ~= nil and is_in_active_tab(pane, cx) then
		seen_active[key] = true
		return
	end

	seen_active[key] = nil
	local cur = unread[key]
	if kind == nil then
		local op = op_override or "clear"
		if cur ~= nil then
			unread[key] = nil
			save_kv()
			rebuild_css()
		end
		push_ops({ { op = op, host = host, pane = raw } })
	else
		if cur == nil or cur.kind ~= kind then
			unread[key] = { host = host, pane = raw, kind = kind }
			save_kv()
			rebuild_css()
		end
		push_ops({ { op = "set", host = host, pane = raw, kind = kind } })
	end
end

local function seed(cx: any, allow_retry: boolean)
	if not cx then
		return
	end
	refresh_host_maps(cx)

	local seed_ops: { any } = {}
	local local_changed = false

	for _, p in ipairs(cx.session:panes()) do
		if p.alert and not p.busy and not is_in_active_tab(p.pane, cx) then
			local host, raw, key = resolve_pane_parts(p.pane, cx)
			if host and raw and key then
				local kind: AlertKind = if p.error then "failed" else "done"
				table.insert(seed_ops, { op = "seed", host = host, pane = raw, kind = kind })
				if not is_sync_configured() and unread[key] == nil then
					unread[key] = { host = host, pane = raw, kind = kind }
					local_changed = true
				end
			end
		end
	end

	for _, a in ipairs(cx.agents:list()) do
		if a.state == "waiting_input" and not is_in_active_tab(a.pane, cx) then
			local host, raw, key = resolve_pane_parts(a.pane, cx)
			if host and raw and key then
				table.insert(seed_ops, { op = "seed", host = host, pane = raw, kind = "waiting" })
				if not is_sync_configured() and (unread[key] == nil or unread[key].kind ~= "waiting") then
					unread[key] = { host = host, pane = raw, kind = "waiting" }
					local_changed = true
				end
			end
		end
	end

	if local_changed then
		save_kv()
	end
	rebuild_css()

	if is_sync_configured() then
		if #seed_ops > 0 then
			push_ops(seed_ops)
		end
		start_poll()
	end

	if allow_retry then
		local hlist = {}
		for _, h in ipairs(cx.hosts:list()) do
			local slot = host_to_slot[canonical_host_key(h)]
			table.insert(hlist, string.format("%s(id=%s,kind=%s,state=%s)->%s[slot=%s]", tostring(h.name), tostring(h.id), tostring(h.kind), tostring(h.state), canonical_host_key(h), tostring(slot)))
		end
		tern.log.info("tab-alert-flash v0.4.1 hosts: " .. table.concat(hlist, "; ") .. " | sync=" .. tostring(is_sync_configured()))

		for _, h in ipairs(cx.hosts:list()) do
			if h.kind == "remote" and (h.state == "connecting" or h.state == "reconnecting") then
				tern.timer(2500, function(retry_cx)
					if not unloaded then
						seed(retry_cx, false)
					end
				end)
				break
			end
		end
	end
end

load_kv()
load_sync_config()

local seeded = false
local function seed_once(cx: any)
	if seeded or not cx then
		return
	end
	seeded = true
	seed(cx, true)
end

tern.on("window_start", function(cx)
	seed_once(cx)
end)

-- Also seed after a hot reload (window_start does not re-fire on plugin reload).
tern.timer(50, function(cx)
	seed_once(cx)
end)

tern.on("agent_finished", function(ev, cx)
	if ev.result == "closed" then
		set_pane_unread(ev.pane, nil, cx, "close")
	elseif ev.result == "failed" then
		set_pane_unread(ev.pane, "failed", cx)
	elseif ev.result == "done" then
		set_pane_unread(ev.pane, "done", cx)
	end
end)

tern.on("agent_state", function(ev, cx)
	if ev.new == "waiting_input" then
		set_pane_unread(ev.pane, "waiting", cx)
	elseif ev.new == "working" then
		set_pane_unread(ev.pane, nil, cx, "clear")
	elseif ev.old == "working" and ev.new == "idle" then
		local _, _, key = resolve_pane_parts(ev.pane, cx)
		if key and unread[key] == nil then
			set_pane_unread(ev.pane, "done", cx)
		end
	elseif ev.old == "waiting_input" and ev.new == "idle" then
		local _, _, key = resolve_pane_parts(ev.pane, cx)
		if key and unread[key] ~= nil and unread[key].kind == "waiting" then
			set_pane_unread(ev.pane, nil, cx, "clear")
		end
	end
end)

tern.on("focus", function(ev, cx)
	local prev_active = last_active_keys
	refresh_host_maps(cx)

	local clear_ops: { any } = {}
	local clear_seen: { [string]: boolean } = {}
	local changed = false

	local function queue_clear(host: string, raw: string)
		local k = make_key(host, raw)
		if clear_seen[k] then
			return
		end
		clear_seen[k] = true
		seen_active[k] = nil
		if unread[k] ~= nil then
			unread[k] = nil
			changed = true
		end
		table.insert(clear_ops, { op = "clear", host = host, pane = raw })
	end

	local host, raw, fkey = resolve_pane_parts(ev.pane, cx)
	if host and raw and fkey and (unread[fkey] ~= nil or seen_active[fkey]) then
		queue_clear(host, raw)
	end
	if ev.tab ~= nil then
		for k, parts in pairs(get_tab_keys(ev.tab, cx)) do
			if unread[k] ~= nil or seen_active[k] then
				queue_clear(parts.host, parts.pane)
			end
		end
	end

	for k, parts in pairs(prev_active) do
		if seen_active[k] and not last_active_keys[k] then
			queue_clear(parts.host, parts.pane)
		end
	end

	if changed then
		save_kv()
		rebuild_css()
	end
	if #clear_ops > 0 then
		push_ops(clear_ops)
	end
end)

tern.on("pane_closed", function(ev, cx)
	set_pane_unread(ev.pane, nil, cx, "close")
end)

tern.on("tab_closed", function(_ev, cx)
	refresh_host_maps(cx)
	local close_ops: { any } = {}
	local changed = false
	for k, entry in pairs(unread) do
		if host_to_slot[entry.host] ~= nil and not alive_keys[k] then
			unread[k] = nil
			seen_active[k] = nil
			changed = true
			table.insert(close_ops, { op = "close", host = entry.host, pane = entry.pane })
		end
	end
	if changed then
		save_kv()
		rebuild_css()
	end
	if #close_ops > 0 then
		push_ops(close_ops)
	end
end)

tern.on("unload", function()
	unloaded = true
	tern.css("active", "")
end)

tern.command({
	id = "clear",
	title = "Clear all tab alerts",
	icon = "bell",
	run = function()
		unread = {}
		seen_active = {}
		save_kv()
		rebuild_css()
		push_ops({ { op = "clear_all" } })
	end,
})

tern.command({
	id = "toggle",
	title = "Toggle tab alert highlights",
	icon = "bell",
	run = function(cx)
		enabled = not enabled
		rebuild_css()
		cx:toast("info", if enabled then "Tab alert highlights: ON" else "Tab alert highlights: OFF")
	end,
})

tern.command({
	id = "status",
	title = "Tab alert sync status",
	icon = "bell",
	run = function(cx)
		refresh_host_maps(cx)
		local count = 0
		for _ in pairs(unread) do
			count += 1
		end
		local sync_str = if not is_sync_configured()
			then "local only"
			elseif sync_connected then string.format("connected (rev %d, %s)", sync_rev, current_sync_url() or "?")
			else ("offline: " .. tostring(sync_last_err or "reconnecting"))
		cx:toast("info", string.format("Alerts: %d | Sync: %s | Host: %s", count, sync_str, local_host_key))
	end,
})
