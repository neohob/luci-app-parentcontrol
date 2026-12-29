-- 使用统计：读 shell 的 stats_tsv（解析走 tsv.lua），做分析，供看板模板渲染。
-- 本文件是被 require 的子模块 —— 不能用 LuCI 注入的全局（translate 等），必须显式 require。
local i18n = require "luci.i18n"
local tsv = require "luci.model.cbi.parentcontrol.tsv"
local devnames = require "luci.model.cbi.parentcontrol.devnames"

local M = {}

-- A94/第 11k 轮：`entry` 行的 MAC 字段现在是**逗号连接的 MAC 列表**（一条目多设备）。
-- 逐个映射设备名（无已知名的用 MAC 原样），以 ` / ` 连接；一个都没有则返回空串
-- （空串让模板的「未指定设备」兜底生效，也保证未绑设备的条目不进「按设备分析」）。
-- 诊断明细（diag 行）传单个 MAC 也走这里，行为不变（有名字用名字，否则原样 MAC）。
function M.device_name(mac)
	local out = {}
	for m in tostring(mac or ""):gmatch("[^,]+") do
		local t = m:gsub("^%s+", ""):gsub("%s+$", "")
		if t ~= "" then
			local n = devnames.name(t)
			out[#out + 1] = (n ~= "" and n or t)
		end
	end
	return table.concat(out, " / ")
end

local statsutil = require "luci.model.cbi.parentcontrol.statsutil"
local prev_day, weekday_cn, date_iso = statsutil.prev_day, statsutil.weekday_cn, statsutil.date_iso
M.service_name = statsutil.service_name

-- D12 不变式守卫（F-R2-3）：纯函数，可喂人造数据做行为测试。
-- ① Σ_day dev_day_rows[dev].by == dev_rows[dev].minutes；
-- ② 台账合计 == Σ hist_key(窗口) + Σ 窗口内重置。
function M.invariants(d)
	d = d or {}
	local dev_rows = d.dev_rows or {}
	local dev_days = d.dev_days or {}
	local days     = d.days     or {}
	local ledger   = d.ledger   or {}
	local dates    = d.dates    or {}
	local hist_key = d.hist_key or {}
	local rrows    = d.rrows    or {}
	local drift
	for _, row in ipairs(dev_rows) do
		local byday = dev_days[row.device]
		local total = 0
		if byday then
			for _, v in pairs(byday) do total = total + v end
		end
		if total ~= row.minutes then
			drift = (drift and (drift .. "; ") or "")
				.. row.device .. " matrix=" .. total .. " != rows=" .. row.minutes
		end
	end
	local total_ledger, total_source = 0, 0
	for _, day in ipairs(days) do
		for _, v in pairs(ledger[day.date] or {}) do total_ledger = total_ledger + v end
	end
	for _, dt in ipairs(dates) do
		for _, v in pairs(hist_key[dt] or {}) do total_source = total_source + v end
	end
	for _, r in ipairs(rrows) do total_source = total_source + r.before end
	if total_ledger ~= total_source then
		drift = (drift and (drift .. "; ") or "")
			.. "ledger=" .. total_ledger .. " != source=" .. total_source
	end
	return drift
end

-- 采集 + 分析
-- A38 惯例：raw 是**可选的测试缝**（直喂人造 TSV 跑归约）。生产调用一律不传参。
function M.collect(raw, opts)
	local d = raw and tsv.parse(raw) or tsv.read(false)
	opts = opts or {}
	local include_disabled = opts.include_disabled
	if include_disabled == nil then
		local ok, http = pcall(require, "luci.http")
		if ok and http and http.formvalue then
			include_disabled = (http.formvalue("include_disabled") == "1")
		end
	end
	d.include_disabled = include_disabled and true or false
	d.reset_by_day = {}
	d.unallocated_by_day = {}
	d.unallocated_total = 0
	d.incomplete = d.incomplete or {}
	d.incomplete_count = #d.incomplete
	d.incomplete_reason = (d.incomplete[#d.incomplete] and d.incomplete[#d.incomplete].reason) or ""
	d.units, d.key_totals, d.dev_totals, d.days = {}, {}, {}, {}

	-- ---------- 分析 ----------
	local meta = d.meta
	local info = i18n.translate

	-- 1) 额度条目：剩余 / 百分比 / 状态 / 预测
	for _, e in ipairs(d.entries) do
		e.device = M.device_name(e.mac)
		e.label = (e.name ~= "" and e.name or (e.module .. "[" .. e.idx .. "]"))
		if e.device ~= "" then e.label2 = e.device end
		if not e.unlimited then
			e.remain = math.max(0, e.quota - e.used)
			e.pct = (e.quota > 0) and math.min(100, math.floor(e.used * 100 / e.quota)) or 0
			if e.used >= e.quota then
				e.status = info("已耗尽")
			else
				e.status = info("放行中")
			end
			-- 预测：额度按自然日（每天 0 点重置），用「当天已过分钟」线性外推
			local nh, nm = (meta.now or "00:00"):match("^(%d?%d):(%d%d)$")
			local elapsed = nh and (tonumber(nh) * 60 + tonumber(nm)) or 0
			if elapsed > 5 and e.used > 0 then
				e.projected = math.floor(e.used * 1440 / elapsed)
			end
		else
			-- 勾了「不限额度」：只判时段，额度不构成限制
			e.remain, e.pct, e.status = nil, 0, info("不限额度")
		end
	end

	-- 2) 「统计单元」：池算一次，私有额度按条目算一次（避免池成员重复计入合计）
	local pooled = {}
	for _, p in ipairs(d.pools) do
		pooled[p.name] = true
		local members = {}
		for m in (p.members or ""):gmatch("[^,]+") do members[#members + 1] = m end
		local pu = {
			name = p.name, kind = "pool", quota = p.quota, used = p.used,
			members = members, unlimited = p.unlimited,
		}
		if p.unlimited then
			-- 池没填额度 = 不限额（成员各自不受池约束，与后端 pc_entry_unlimited 同一口径）
			pu.pct, pu.remain, pu.status = 0, nil, info("不限额度")
		else
			pu.pct = (p.quota > 0) and math.min(100, math.floor(p.used * 100 / p.quota)) or 0
			pu.remain = math.max(0, p.quota - p.used)
			pu.status = (p.used >= p.quota) and info("已耗尽") or info("放行中")
		end
		d.units[#d.units + 1] = pu
	end
	for _, e in ipairs(d.entries) do
		if not (e.pool ~= "" and pooled[e.pool]) then
			d.units[#d.units + 1] = {
				name = e.label, device = e.device, kind = "entry", quota = e.quota,
				used = e.used, pct = e.pct, remain = e.remain, status = e.status,
				projected = e.projected, live_kb = e.live_kb, key = e.key,
				unlimited = e.unlimited,
			}
		end
	end

	-- 3) 最近 30 天窗口（补零），基于 meta.date 往前推。
	-- 顺序固定为「今日 → 往前 29 天」：设备明细矩阵第一列是当天；柱状图在视图里反向画（左旧右新）。
	local dates = {}
	local cur = meta.date and meta.date:gsub("-", "") or nil
	if cur then
		for _ = 1, 30 do
			dates[#dates + 1] = cur
			cur = prev_day(cur)
		end
	end

	-- shell 侧只按行数截取重置日志，30 天窗口由这里定义：
	-- 窗口外的重置不参与任何统计，也不出现在「重置记录」里。
	local inwin = {}
	for _, dt in ipairs(dates) do inwin[dt] = true end
	local rday, rrows = {}, {}
	for _, r in ipairs(d.resets) do
		if inwin[r.date] then
			rday[r.date] = (rday[r.date] or 0) + r.before
			rrows[#rrows + 1] = r
		end
	end
	d.reset_by_day, d.resets = rday, rrows

	-- 今日口径：当前用量 + 今日被重置掉的量（只加一次）
	local today_total = 0
	local today_quota = 0
	for _, u in ipairs(d.units) do
		today_total = today_total + (u.used or 0)
		if (u.quota or 0) > 0 then today_quota = today_quota + u.quota end
	end
	d.today_total = today_total
	d.today_quota = today_quota
	d.today_reset = (meta.date and d.reset_by_day[meta.date:gsub("-", "")]) or 0
	d.today_actual = today_total + d.today_reset

	-- F 集合（§6.5）：默认排除已停用/已删除条目；用户主动包含时整个视图用新 F。
	-- 原始 ledger 保留给不变式与重置记录，视图归约统一经 key_on 过滤。
	local dstate = {}
	for key, nm in pairs(d.names or {}) do dstate[key] = nm.state end
	local function key_on(key)
		if d.include_disabled then return true end
		return (dstate[key] or "on") == "on"
	end
	local excluded_n, excluded_minutes = 0, 0
	for key, nm in pairs(d.names or {}) do
		if (nm.state or "on") ~= "on" and not d.include_disabled then excluded_n = excluded_n + 1 end
	end

	-- D12 单源台账：(day × key) = hist_key 叠加窗口内重置，全文件唯一的分钟数推导。
	-- 不变式：Σ_day dev_day_rows[dev].by == dev_rows[dev].minutes；设备合计 == 条目合计。
	-- d.days / d.key_rows / d.dev_rows / d.dev_day_rows 全部只从本台账纯归约得出。
	local ledger, hist_seen = {}, {}
	for _, dt in ipairs(dates) do ledger[dt] = {} end
	for _, dt in ipairs(dates) do
		-- hist（当天总量）只取「有没有」这个存在位；分钟数一律由台账给出
		if d.hist[dt] ~= nil then hist_seen[dt] = true end
		local per = d.hist_key[dt]
		if per then
			hist_seen[dt] = true
			for key, v in pairs(per) do
				ledger[dt][key] = (ledger[dt][key] or 0) + v
			end
		end
	end
	for _, r in ipairs(rrows) do
		ledger[r.date][r.key] = (ledger[r.date][r.key] or 0) + r.before
	end

	-- §6.5 身份未确认的历史：旧索引/无法明确映射的用量由 shell 单独写 `unallocated` 行；
	-- 兼容老 fixture 仅有 hist 与 histkey 时按残差（hist − Σhistkey）取。无论哪种来源，
	-- 都绝不按现设备同名猜测塞进任何条目；它独立汇总、不进 key_totals/dev_totals/设备矩阵，
	-- 但在「全部历史」总计与占比分母中显式作为未分配参与同一全量分母。
	local unalloc = {}
	for _, dt in ipairs(dates) do
		local hv = d.hist[dt]
		if hv then
			local keyed = 0
			local per = d.hist_key[dt]
			if per then
				for _, v in pairs(per) do keyed = keyed + v end
			end
			local u = (d.unallocated and d.unallocated[dt] ~= nil) and d.unallocated[dt] or (hv - keyed)
			if u > 0 then
				unalloc[dt] = u
				d.unallocated_by_day[dt] = u
				d.unallocated_total = d.unallocated_total + u
			end
		end
	end

	-- 每天的分钟数 = 台账当日合计（含重置）+ 当日身份未确认残差；label 直接挂在条目上，
	-- 「按设备每日用量」矩阵表头直接遍历 d.days（不再单设独立的日期列投影）。
	local maxmin = 0
	for _, dt in ipairs(dates) do
		local minutes = 0
		for key, v in pairs(ledger[dt]) do
			if key_on(key) then
				minutes = minutes + v
			else
				excluded_minutes = excluded_minutes + v
			end
		end
		local uday = unalloc[dt] or 0
		minutes = minutes + uday
		if minutes > maxmin then maxmin = minutes end
		d.days[#d.days + 1] = {
			date = dt, date_iso = date_iso(dt), label = dt:sub(5, 6) .. "-" .. dt:sub(7, 8),
			minutes = minutes, unallocated = uday, weekday = weekday_cn(dt),
			reset = rday[dt] or 0, has = (hist_seen[dt] == true),
		}
	end
	d.days_max = maxmin

	-- 4) 历史汇总（与柱状图、按条目占比同一个 minutes 口径）
	local sum, cnt, mx = 0, 0, 0
	for _, day in ipairs(d.days) do
		if day.has or (day.reset or 0) > 0 then
			sum = sum + day.minutes
			cnt = cnt + 1
			if day.minutes > mx then mx = day.minutes end
		end
	end
	d.hist_sum = sum
	d.hist_days = cnt
	d.hist_avg = (cnt > 0) and math.floor(sum / cnt + 0.5) or 0
	d.hist_max = mx

	-- 5) 按条目（最近 30 天合计 + 占比）—— 台账按 key 归约（重置已在台账里，不再另加）
	--    R7：行带 device 维度，排序挪到 6) 之后按设备分组（见 devrank）
	--    A50/D34：labels / dlabel 的构造 = d.entries（已启用）→ 再并入 d.names（含
	--    off/gone）—— 历史/重置里已停用、已删除的 key 也有名字。三处回退链
	--    （key_rows/reset_rows/诊断 entry）统一为
	--      dlabel[key] or (d.names[key] and d.names[key].label) or ("条目 #" .. (idx+1))
	--    绝不回退原始 key。
	--    key_rows 侧：缺键视为启用（与 key_on 的 `or "on"` 对齐，老数据升级不掉内容）；
	--    仅 reset_rows 视缺键为 stale（那张表不受 key_on 门控，见 :736）。
	local labels = {}
	for _, e in ipairs(d.entries) do labels[e.key] = e end
	for key, nm in pairs(d.names or {}) do
		if not labels[key] then labels[key] = { label = nm.label, state = nm.state } end
	end
	local dlabel = {}
	for _, e in ipairs(d.entries) do dlabel[e.key] = e.label end
	for key, nm in pairs(d.names or {}) do
		if not dlabel[key] then dlabel[key] = nm.label end
	end
	-- key 形如 <module>_<idx>（idx 从 0 起）；兜底「条目 #<idx+1>」，解析失败「条目 #?」
	local function key_idx(key)
		return tonumber(select(2, key:match("^(%w+)_(%d+)$")))
	end
	-- A55/review11 Low-1：空串与 nil 同罪 —— dlabel/d.names 里存了空串时，`or` 链会
	-- 短路出空白名，压掉「条目 #N」兜底。nz() 把空串也视为缺失。
	local function nz(a, b)
		if a ~= nil and a ~= "" then return a end
		return b
	end
	for _, day in ipairs(d.days) do
		for key, v in pairs(ledger[day.date]) do
			if key_on(key) then
				d.key_totals[key] = (d.key_totals[key] or 0) + v
			end
		end
	end
	d.excluded_n = excluded_n
	d.excluded_minutes = excluded_minutes
	-- R7-b / §6.5：F 视图统一使用上方 key_on（默认排除停用，include_disabled 时包含）。
	-- 占比分母 = 已选条目合计 + 身份未确认残差（同一全量分母；残差独立成行，不摊给任何条目）。
	-- d.hist_sum / d.days[].minutes 与分母同口径（含残差），W350 的 F 过滤行为不变。
	local sum_on = 0
	for key, v in pairs(d.key_totals) do
		if key_on(key) then sum_on = sum_on + v end
	end
	local share_base = sum_on + d.unallocated_total
	d.share_base = share_base
	d.unallocated_share = (share_base > 0) and math.floor(d.unallocated_total * 100 / share_base + 0.5) or 0
	local rows = {}
	for key, v in pairs(d.key_totals) do
		if key_on(key) then
		local e = labels[key]
		local _ix = key_idx(key)
		rows[#rows + 1] = {
			key = key,
			-- A50/D34 统一回退链（永不裸 key；A55：nz 让空串也回退，idx 解析失败退「条目 #?」）
			name = nz(dlabel[key], nz(d.names[key] and d.names[key].label,
				"条目 #" .. (_ix and _ix + 1 or "?"))),
			-- n19（r5b）：默认值与 key_on 对齐（那边 `or "on"`）。R7 起已停用条目直接
			-- 从三表剔除 ⇒ 本行只在 key_on 为真时执行，stale 恒 false；字段保留只为
			-- reset_rows / 矩阵旧路径继续有值可读，行为零变化。
			stale = (dstate[key] or "on") ~= "on",
			device = e and e.device or "",
			minutes = v,
			share = (share_base > 0) and math.floor(v * 100 / share_base + 0.5) or 0,
		}
		end
	end

	-- 6) 按设备（把该设备下各条目 30 天用量相加；设备口径：能映射到设备名 device ~= ""）
	require("luci.model.cbi.parentcontrol.statsdev").build(d, rows, share_base, {
		ledger = ledger, meta = meta, labels = labels, key_on = key_on, nz = nz,
		service_name = M.service_name, invariants = M.invariants,
		dates = dates, rrows = rrows,
	})

	-- 7) 重置记录（倒序，带条目名与设备名）
	local rr = {}
	for _, r in ipairs(d.resets) do
		local e = labels[r.key]
		local _ix = key_idx(r.key)
		rr[#rr + 1] = {
			date = r.date, time = r.time, key = r.key,
			-- A50/D34 统一回退链（同 key_rows；A55：nz 让空串也回退，永不裸 key）
			name = nz(dlabel[r.key], nz(d.names[r.key] and d.names[r.key].label,
				"条目 #" .. (_ix and _ix + 1 or "?"))),
			-- 注意：此处**不**跟着改成 "on" —— resets 表不在 R7 的「三表剔除」范围内，
			-- 已停用条目的历史重置行仍应标 stale（区别于上面 key_rows 的恒 false）。
			stale = (dstate[r.key] or "off") ~= "on",
			device = e and e.device or "",
			before = r.before,
		}
	end
	table.sort(rr, function(a, b)
		if a.date ~= b.date then return a.date > b.date end
		return a.time > b.time
	end)
	while #rr > 60 do table.remove(rr) end
	d.reset_rows = rr


	-- ---------- 全流量排行（flow 行）----------
	-- 口径：只含「已启用条目绑定的设备」（shell 侧 sample_traffic 已按设备过滤），
	-- 与黑名单无关 —— 这是这些设备的全部外网流量，按「设备 × 目标」聚合。
	do
		local rows = {}
		for _, f in ipairs(d.flows or {}) do
			local tot = (f.down or 0) + (f.up or 0)
			if tot > 0 then
				rows[#rows + 1] = {
					mac = f.mac, target = f.target,
					host = (f.host ~= "" and f.host or M.device_name(f.mac)),
					-- 目标的可读名（反向解析/服务名）：同一份 ptrmap 口径，没有就是 nil。
					-- 仅供「加入额度统计」新建条目时当 remarks 用，不参与聚合/排序。
					ptr = (function()
						local p = (d.ptr or {})[f.target]
						if p and p ~= "" and p ~= "-" then return M.service_name(p) end
						return nil
					end)(),
					down = f.down, up = f.up, total = tot,
					monitored = f.monitored,
				}
			end
		end
		-- R6（第 5 轮 / 用户裁决）：改成**按设备分组**再截断 —— 原来的全局 TOP-100 会被
		-- 一两条话痨设备霸屏，用户要的是「每台设备自己的前 10 条」。
		-- 组内两类：已纳入额度统计的（monitored）进 inc，其余进 un；各自 total 降序并列 target 升序。
		local order = function(a, b)
			if a.total ~= b.total then return a.total > b.total end
			return a.target < b.target
		end
		local GROUP_CAP = 10
		local gmap, gord = {}, {}
		for _, r in ipairs(rows) do
			local g = gmap[r.mac]
			if not g then
				g = { mac = r.mac, host = nil, total = 0,
					inc = {}, un_top = {}, inc_n = 0, un_n = 0, un_total = 0 }
				gmap[r.mac] = g
				gord[#gord + 1] = g
			end
			-- 设备名：组内第一个非空 host 优先（同一 MAC 的 host 本应一致，取先到的即可）。
			if (not g.host or g.host == "") and r.host ~= "" then g.host = r.host end
			g.total = g.total + r.total
			if r.monitored then
				g.inc_n = g.inc_n + 1
				g.inc[#g.inc + 1] = r
			else
				g.un_n = g.un_n + 1
				g.un_total = g.un_total + r.total
				g.un_top[#g.un_top + 1] = r
			end
		end
		for _, g in ipairs(gord) do
			table.sort(g.inc, order)
			table.sort(g.un_top, order)
			-- inc_n / un_n / un_total / total 是**全量**（模板的「还有 N 条」与合计据此），
			-- 截断只作用在 inc / un_top 两个列表本身。
			g.inc_more = g.inc_n - math.min(g.inc_n, GROUP_CAP)
			g.un_more = g.un_n - math.min(g.un_n, GROUP_CAP)
			while #g.inc > GROUP_CAP do table.remove(g.inc) end
			while #g.un_top > GROUP_CAP do table.remove(g.un_top) end
			if not g.host or g.host == "" then g.host = M.device_name(g.mac) end
		end
		table.sort(gord, function(a, b)
			if a.total ~= b.total then return a.total > b.total end
			return (a.mac or "") < (b.mac or "")
		end)
		-- 合计与条数仍覆盖全量（不被分组截断），否则「排行合计」会被误当成全部流量。
		local gtot = 0
		for _, r in ipairs(rows) do gtot = gtot + r.total end
		d.flow_groups, d.flow_total, d.flow_n = gord, gtot, #rows
	end

	return d
end


return M
