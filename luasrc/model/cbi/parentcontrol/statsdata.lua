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

-- 日期递减：交给 os.time（取中午，避开夏令时边界），别再手写日历
local function prev_day(ymd)
	local y, m, d = ymd:match("^(%d%d%d%d)(%d%d)(%d%d)$")
	if not y then return nil end
	local t = os.time({
		year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 12,
	})
	if not t then return nil end
	return os.date("%Y%m%d", t - 86400)
end

local function weekday_cn(ymd)
	local y, m, d = ymd:match("^(%d%d%d%d)(%d%d)(%d%d)$")
	if not y then return "" end
	local t = os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 12 })
	local w = tonumber(os.date("%w", t))          -- 0=周日
	local cn = { "周日", "周一", "周二", "周三", "周四", "周五", "周六" }
	return cn[w + 1] or ""
end

-- 只用于显示：YYYYMMDD → YYYY-MM-DD（date 字段仍是历史文件键与排序键，两者并存）
local function date_iso(ymd)
	if not ymd then return "" end
	return (ymd:gsub("^(%d%d%d%d)(%d%d)(%d%d)$", "%1-%2-%3"))
end

-- D12 不变式守卫（F-R2-3）：真守卫，不是注释 —— 归约一旦与源数据对不上
-- （如重置被重复叠加、归约口径漂移），页面顶部给出可见标记并留系统日志，绝不静默输出错数。
-- 不变式共两条（第 6 轮 / design §16.1 删除了原 ③）：
--   ① Σ_day dev_day_rows[dev].by == dev_rows[dev].minutes（矩阵 vs 设备合计）
--   ② 台账合计 == Σ hist_key(窗口) + Σ 窗口内重置（台账是唯一源，不被二次计数；
--     第 2 轮复审的注入实验证明：只有②能在 r.before 翻倍时报警）
--
-- 关于被删除的 ③（同设备同日 Σ_条目 devkey[dev][*][day] == devmap[dev][day]）：
-- 它的两侧在 collect() 里同源归约（都由同一次 hist_key / ledger 遍历得出），一旦有人把两遍
-- 合并成一遍就恒等、永不可能报警；而合并是语义中性的。⇒ ③ 不是正确性护栏，而是内部形状
-- 护栏；内部形状只能用静态断言表达，静态断言又必然可伪造（第 5 轮复审 Major-4 用死循环实测
-- 绕过）。故按 design §16.2 A60 删除。③ 想防的真实 bug 类（子行丢数据）已由行为判据覆盖：
-- W204⑨（Σ 子行 == 设备行合计）/ W209（渲染）/ 真机 B137⑤⑥（页面数字对账）。
-- `d.devkey` 仍由调用点传入（W218③ 断言其在场），本函数不再读它 —— 供测试与将来扩展保留。
-- A38（第 4 轮 / review27）：抽成**纯函数**。判据文本与 collect() 内联版逐字相同，只把原来
-- 捕获的闭包局部表改成从参数 d 取（dev_rows / dev_days / days / ledger / dates /
-- hist_key / rrows；devkey 已随 ③ 不再读取，调用点仍传）。这样可以直接喂**人造矛盾数据**
-- 断言「报警器真的会响」（W215 行为用例），
-- 而不必再写「这段代码不是死的」这类不可证伪的静态断言 —— helper 抽取、等价假条件
-- （`if false and X then`）、字符串诱饵都已被复审实测证明能绕过后者。
-- 入参缺省一律按空表处理（空/半截输入返回 nil、不抛）；不写 d，不依赖全局。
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

-- R76-A（round76，round79 收窄）：把 PTR 反查主机名派生成一个**可注册域**，用作「反解主机名」列的值。
-- 输入**只能**是 PTR 主机名 —— 不许把 IP/目标串当名字，也不许臆造品牌名。
--   有 PTR ⇒ 取可注册域（去机器名前缀，末两段；末两段是 co.uk/com.cn 这类二级后缀时取三段）
--              a23-45-173-0.deploy.static.akamaitechnologies.com ⇒ akamaitechnologies.com
--              server-13-32-1-1.cloudfront.net                    ⇒ cloudfront.net
--   无 PTR ⇒ **nil**。调用方据此显示「-」。
-- 用户已明确否决「内置 ASN→服务名常识表」：**ASN 是托管方不是应用**（同一腾讯云/阿里云网段
-- 上可能跑着别家的游戏），任何 ASN→应用映射都会误导。round79 起 ASN 整条链已删除，这个函数
-- 的输入唯一来源是 tick 里 rev_ptr_sweep 写的 $USAGE_DIR/ptrmap（经 stats_tsv 的 ptr 行）。
local SLD2 = {
	["co.uk"] = true, ["org.uk"] = true, ["ac.uk"] = true, ["gov.uk"] = true,
	["com.cn"] = true, ["net.cn"] = true, ["org.cn"] = true, ["gov.cn"] = true,
	["edu.cn"] = true, ["com.au"] = true, ["net.au"] = true, ["co.jp"] = true,
	["co.kr"] = true, ["com.br"] = true, ["com.tw"] = true, ["com.hk"] = true,
	["com.sg"] = true, ["co.nz"] = true, ["co.in"] = true, ["com.mx"] = true,
	["com.tr"] = true, ["com.ru"] = true, ["co.za"] = true,
}
function M.service_name(ptr)
	local p = tostring(ptr or ""):gsub("%s+$", ""):gsub("%.$", "")
	p = p:lower()
	-- round79 R4：`-` 是 ptrmap 里「阴性 / 没查到」的占位，不是域名 —— 必须当没有，
	-- 否则它会一路变成服务名 `-` 并预填进「归入条目」的名称里。
	if p ~= "" and p ~= "-" then
		local lab = {}
		for seg in p:gmatch("[^.]+") do lab[#lab + 1] = seg end
		local n = #lab
		if n >= 3 then
			local two = lab[n - 1] .. "." .. lab[n]
			if SLD2[two] then return lab[n - 2] .. "." .. two end
			return two
		end
		return p   -- 1 或 2 段：本身已是可注册域（或单标签主机名），原样用
	end
	-- 只认 PTR。没有 PTR 就返回 nil（不回落到任何组织代号）。
	return nil
end

-- 采集 + 分析
-- A38 惯例：raw 是**可选的测试缝**（直喂人造 TSV 跑归约）。生产调用一律不传参。
function M.collect(raw)
	local d = raw and tsv.parse(raw) or tsv.read(false)
	d.reset_by_day = {}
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

	-- 每天的分钟数 = 台账当日合计（含重置）；label 直接挂在条目上，
	-- 「按设备每日用量」矩阵表头直接遍历 d.days（不再单设独立的日期列投影）。
	local maxmin = 0
	for _, dt in ipairs(dates) do
		local minutes = 0
		for _, v in pairs(ledger[dt]) do minutes = minutes + v end
		if minutes > maxmin then maxmin = minutes end
		d.days[#d.days + 1] = {
			date = dt, date_iso = date_iso(dt), label = dt:sub(5, 6) .. "-" .. dt:sub(7, 8),
			minutes = minutes, weekday = weekday_cn(dt),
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
	local dstate = {}
	for key, nm in pairs(d.names or {}) do dstate[key] = nm.state end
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
			d.key_totals[key] = (d.key_totals[key] or 0) + v
		end
	end
	-- R7-b（用户裁决「未启用条目完全不显示」）：enable=0 的条目在下面三处归约里**一行都不出现**
	-- （key_rows / dev_rows / dev_day_rows / dev_key_day_rows）。名单缺行（老数据/老 shell）
	-- 视为启用 —— 判据沿用 D6 的老口径 `or "on"`，绝不改成 `or "off"`。
	local function key_on(key)
		return (dstate[key] or "on") == "on"
	end
	-- 占比分母：过滤后若继续用 sum（含未启用条目）占比之和会 < 100%，故另算只含已启用条目的
	-- sum_on 作分母；d.hist_sum / d.days[].minutes（顶部柱状图与「总计」行）**保持全量**。
	local sum_on = 0
	for key, v in pairs(d.key_totals) do
		if key_on(key) then sum_on = sum_on + v end
	end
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
			share = (sum_on > 0) and math.floor(v * 100 / sum_on + 0.5) or 0,
		}
		end
	end

	-- 6) 按设备（把该设备下各条目 30 天用量相加；设备口径：能映射到设备名 device ~= ""）
	for _, r in ipairs(rows) do
		local dev = r.device or ""
		if dev ~= "" then
			d.dev_totals[dev] = (d.dev_totals[dev] or 0) + r.minutes
		end
	end
	local drows = {}
	for dev, v in pairs(d.dev_totals) do
		drows[#drows + 1] = { device = dev, minutes = v,
			share = (sum_on > 0) and math.floor(v * 100 / sum_on + 0.5) or 0 }
	end
	table.sort(drows, function(a, b) return a.minutes > b.minutes end)
	d.dev_rows = drows

	-- R7：key_rows 按设备分组排序 —— 设备顺序沿用 dev_rows（30 天用量多者在前），
	-- 组内按条目分钟降序；映射不到设备名（device == ""）的条目整体排最后。
	-- 纯归约：只重排上面的 rows，不动台账、不动数据源口径，也不动 D12 守卫。
	local devrank = {}
	for i, dr in ipairs(drows) do devrank[dr.device] = i end
	table.sort(rows, function(x, y)
		local rx = x.device ~= "" and devrank[x.device] or math.huge
		local ry = y.device ~= "" and devrank[y.device] or math.huge
		if rx ~= ry then return rx < ry end
		return x.minutes > y.minutes
	end)
	d.key_rows = rows

	-- R3/A1：条目子行的展示名/停用态**复用** key_rows 同一份回退链（A50/D34 的 nz 链），
	-- 避免矩阵里另写一套导致「按设备+条目」与矩阵显示不一致。
	local kmeta = {}
	for _, r in ipairs(rows) do kmeta[r.key] = r end

	-- 6b) 按设备每日矩阵：台账按 (设备, day) 归约；设备判定与「按设备分析」同一口径
	--     （能映射到设备名 device ~= "" 的条目才进表，与上面 dev_totals 完全一致）。
	local devmap = {}
	for _, day in ipairs(d.days) do
		for key, v in pairs(ledger[day.date]) do
			local ent = labels[key]
			local dev = (ent and ent.device) or ""
			if dev ~= "" and key_on(key) then
				devmap[dev] = devmap[dev] or {}
				devmap[dev][day.date] = (devmap[dev][day.date] or 0) + v
			end
		end
	end
	d.dev_days = devmap
	local ddrows = {}
	for dev, by in pairs(devmap) do
		local total = 0
		for _, v in pairs(by) do total = total + v end
		ddrows[#ddrows + 1] = { device = dev, total = total, by = by }
	end
	table.sort(ddrows, function(x, y)
		if x.total ~= y.total then return x.total > y.total end
		return x.device < y.device
	end)
	d.dev_day_rows = ddrows

	-- 6c) 设备 × 条目 × 日期：在 devmap 基础上再拆一层条目。口径与 devmap 完全一致
	--     （device ~= "" 才进表）。第二层归约漂移由测试侧 W204⑥⑦⑨ 承担。
	local devkey = {}
	for _, day in ipairs(d.days) do
		for key, v in pairs(ledger[day.date]) do
			local ent = labels[key]
			local dev = (ent and ent.device) or ""
			if dev ~= "" and key_on(key) then
				local dk = devkey[dev]
				if not dk then dk = {}; devkey[dev] = dk end
				local kk = dk[key]
				if not kk then kk = {}; dk[key] = kk end
				kk[day.date] = (kk[day.date] or 0) + v
			end
		end
	end
	local kdrows = {}
	-- 6d) P-C/D2/D5：名称维度的分钟（D1-v2 口径见下）。
	--     名称行文案来自 appname；分钟来自采样侧写的 n 行（diagntoday / diagdayname）。
	--     appname 缺失 ⇒ name_n() 恒 0 ⇒ 不产生名称子行，行为完全回退（D7）。
	--     注：`appmap`（目标→行号）自第 2 轮起**不再被 Lua 消费** —— 归约已下沉到采样侧
	--     按 tick 记账，Lua 再用 appmap 对目标分钟求和就会复活 L1（同一名称多目标被
	--     计 N 倍）。该 TSV 行仍由 shell 导出并由测试锁死格式/恒等性（W244），供排查。
	local nrnames = {}
	for key, bynr in pairs(d.app_names or {}) do
		local t = {}
		for nr, nm in pairs(bynr) do t[tonumber(nr) or 0] = nm end
		nrnames[key] = t
	end
	local function name_n(key)
		local t = nrnames[key]
		if not t then return 0 end
		local n = 0
		for _ in pairs(t) do n = n + 1 end
		return n
	end
	-- key → 日期 → 名称行号 → 分钟。
	-- 名称分钟 = 本设备/条目额度按封锁名称的分类（与额度同一概念）：采样侧仅在
	-- 额度 +1 的那一 tick 写一条 n 行。今天 `diagntoday`、历史 `diagdayname`。
	-- 读入后若与台账不一致，按比例缩放到额度（或无 n 时整笔进未归类），见下方校正。
	local kdayname = {}
	local function bump(key, dt, nr, v)
		local perf = kdayname[key]
		if not perf then perf = {}; kdayname[key] = perf end
		local per = perf[dt]
		if not per then per = {}; perf[dt] = per end
		per[nr] = (per[nr] or 0) + v
	end
	-- L2：行号越界（> 声称的名称行数或 < 0）折算进「未归类」（nr 0），**不丢分钟**。
	-- 可达性：陈旧 .map（L9 接受的陈旧窗口）或 appname 行缺失。
	local function fold_nr(key, nr)
		nr = tonumber(nr) or 0
		if nr >= 1 and nr <= name_n(key) then return nr end
		return 0
	end
	local today = meta.date and meta.date:gsub("-", "") or nil
	for _, day in ipairs(d.days) do
		local per = (d.diag_day_name or {})[day.date]
		if per and day.date ~= today then
			for key, bynr in pairs(per) do
				for nr, v in pairs(bynr) do bump(key, day.date, fold_nr(key, nr), v) end
			end
		end
	end
	if today then
		for key, bynr in pairs(d.diag_n_today or {}) do
			for nr, v in pairs(bynr) do bump(key, today, fold_nr(key, nr), v) end
		end
	end
	-- 名称行必须与当天额度同一笔账：Σ名称（含未归类）== 台账条目分钟。
	-- 旧口径名称可能虚高或缺失 —— 有额度时按比例缩放到额度；名称全无则整笔进「未归类」；
	-- 绝不能把有额度的天显示成名称全 `-`（柱状图有量、展开却空白）。
	for key, perf in pairs(kdayname) do
		for dt, per in pairs(perf) do
			local ns, ent = 0, (ledger[dt] and ledger[dt][key]) or 0
			for _, v in pairs(per) do ns = ns + (tonumber(v) or 0) end
			if ent <= 0 then
				perf[dt] = nil
			elseif ns <= 0 then
				perf[dt] = { [0] = ent }
			elseif ns ~= ent then
				-- V3-2（r6-n1-t）：本页确实对个别行做了等比缩放 —— 页级标记，
				-- 模板脚注据此明说「明细之和可能不等于该行合计」。
				d.name_scaled = true
				local scaled, used, best_nr, best_v = {}, 0, nil, -1
				for nr, v in pairs(per) do
					v = tonumber(v) or 0
					local s = math.floor(v * ent / ns + 0.5)
					if s > 0 then
						scaled[nr] = s
						used = used + s
						if s > best_v or (s == best_v and (best_nr == nil or nr < best_nr)) then
							best_v, best_nr = s, nr
						end
					end
				end
				local diff = ent - used
				if diff ~= 0 and best_nr ~= nil then
					scaled[best_nr] = scaled[best_nr] + diff
					if scaled[best_nr] <= 0 then scaled[best_nr] = nil end
				elseif diff > 0 then
					scaled[0] = (scaled[0] or 0) + diff
				end
				perf[dt] = scaled
			end
		end
	end
	-- 台账有额度、但整天没有任何 n 行：仍要能展开看到用量 → 记入未归类。
	-- V4-1（r7 用户报障）：同时记下「纯靠台账补出来的额度」`ledfill[key][dt]`
	-- （**只在实际插入时记**，该天已有名称记录的天绝不记，否则差额双计），
	-- 供 name_subs 把这类天变成可见的差额行 —— 否则行上有分钟、subs 为 nil ⇒ 点不动。
	local ledfill = {}
	for dt, perkey in pairs(ledger) do
		for key, ent in pairs(perkey) do
			ent = tonumber(ent) or 0
			if ent > 0 then
				local perf = kdayname[key]
				if not perf then perf = {}; kdayname[key] = perf end
				if not perf[dt] then
					perf[dt] = { [0] = ent }
					ledfill[key] = ledfill[key] or {}
					ledfill[key][dt] = ent
				end
			end
		end
	end
	for _, dr in ipairs(ddrows) do
		local sub = devkey[dr.device] or {}
		local keys = {}
		for k, by in pairs(sub) do
			local t = 0
			for _, v in pairs(by) do t = t + v end
			keys[#keys + 1] = { key = k, total = t, by = by }
		end
		-- A1：设备内条目按 total 降序，并列按 key 升序（字符串序；key_rows 的比较器**无** key 兜底，见 design §12.4-3）
		table.sort(keys, function(a, b)
			if a.total ~= b.total then return a.total > b.total end
			return a.key < b.key
		end)
		-- A18/L5：单条目设备（nkey==1）没有可展开的子行，条目名必须**在行内**给出 ——
		-- 否则「每个设备要能看到它命中的每个条目（封锁名称）」在这个子集上不成立。
		-- 名字复用 key_rows 的同一份 kmeta 回退链（不另写一套，防两处显示分叉）。
		local only, nmode = nil, false
		if #keys == 1 then
			local m1 = kmeta[keys[1].key]
			only = { name = m1 and m1.name or "（未知条目）",
				stale = (m1 and m1.stale) or false }
			-- D5：单条目但该条目 ≥2 个名称行 ⇒ 子行改成名称（两种子行互斥）
			nmode = (name_n(keys[1].key) >= 2)
		end
		-- R76-D（round76）：「（未归类）」行 + 每目标明细（subs）**抽成共用逻辑**。
		-- 之前它只在 `elseif nmode then`（单条目设备 + ≥2 个名称行）里算 ⇒ 多条目设备、
		-- 单名称条目根本没有这一行（用户看到的「没有归入按钮」就是这个原因）。
		-- 现在的规则：**只要该 (设备, 条目) 有未归类数据**（窗口内有 nr=0 的名称分钟，
		-- 或该条目有 appmap 里 nr=0 的目标），就生成一行 kind="name"/nr=0 并挂 subs。
		-- 具名名称行仍然**只在 nmode 为真时**出现（多条目设备只补「（未归类）」这一行，
		-- 不把每个名称都铺开 —— 那会让表爆炸）。
		-- 名称行明细：该 (key, nr) 下的每目标额度分钟。
		-- 数据源优先级：n 行赢家归属（diag_n_tgt / diag_day_ntgt）> 仅 nr=0 时可退回 t 口径。
		-- r6-v2：明细必须挂到**每一条**封锁名称行（nr≥0），否则真机上「今天有 t 行但全映射到
		-- nr≥1」时未归类明细全是 `-`；B 修好后未归类变 0 ⇒ 明细表彻底空掉。
		local function name_subs(key, nr)
			local amap = (d.app_map or {})[key] or {}
			-- V3-1（r6-n1）：行号先折叠 —— `kdayname` 的父行是折叠后的（fold_nr），
			-- 明细若不折叠，已删名称行（越界行号 ⇒ 折进未归类）的分钟既不在明细里、
			-- 又会被当成差额。所有按 nr 取值的记录都遍历后筛 fold_nr(key,x)==nr。
			local tgt_n = {}
			for x, bt in pairs((d.diag_n_tgt or {})[key] or {}) do
				if fold_nr(key, x) == nr then
					for t, v in pairs(bt) do tgt_n[t] = (tgt_n[t] or 0) + (tonumber(v) or 0) end
				end
			end
			-- V3-1 第 2 步：差额父行必须与明细**同源** —— 用原始 n 分钟（diag_n_today /
			-- diag_day_name，折叠后），**不是**按台账缩放后的 kdayname。
			-- 恒等式：明细 Σ ≤ raw（每条 n 分钟只落在某一个 (key, 折叠后行号, 目标) 上）。
			local raw_today = 0
			for x, v in pairs((d.diag_n_today or {})[key] or {}) do
				if fold_nr(key, x) == nr then raw_today = raw_today + (tonumber(v) or 0) end
			end
			local raw_by, raw_total = {}, 0
			-- V4-1（r7 用户报障）：「只有台账、连 n 行都没有」的天，显示值来自
			-- `perf[dt] = { [0] = ent }` 兜底（上面 ledfill），而 raw_* 只认 n 行 ⇒
			-- 这里用 ledfill 补上，并标 ledger_only 让模板换一句文案。兜底只产 nr=0。
			local ledger_only = false
			local _lf = (ledfill or {})[key] or {}
			if nr == 0 and raw_today == 0 and _lf[today] then
				raw_today = _lf[today]
				ledger_only = true
			end
			for _, day in ipairs(d.days) do
				if day.date ~= today then
					local s = 0
					for x, v in pairs(((d.diag_day_name or {})[day.date] or {})[key] or {}) do
						if fold_nr(key, x) == nr then s = s + (tonumber(v) or 0) end
					end
					if s > 0 then
						raw_by[day.date] = s
						raw_total = raw_total + s
					elseif nr == 0 and _lf[day.date] then
						-- 历史天也只有台账：同一分支累加（不要另写一处再加，否则重复计）
						raw_by[day.date] = _lf[day.date]
						raw_total = raw_total + _lf[day.date]
						ledger_only = true
					end
				end
			end
			raw_total = raw_total + raw_today
			local function empty_subs()
				return { head = { target = "目标", service = "反解主机名",
					today = "今天", total = "近 30 天", note = "备注" },
					rows = {}, sum_today = 0, sum_total = 0,
					raw_today = raw_today, raw_total = raw_total,
					ledger_only = ledger_only or nil } , 0
			end
			-- 具名名称行（nr≥1）没有「n 行赢家目标」就不可展开：t 行不带名称行号。
			-- 但原始 n 分钟 > 0 时仍返回空明细（V3-3/r6-n2）：页面只显示差额行，
			-- 「明细凑不出目标」本身可见，而不是整行消失。
			if nr ~= 0 and next(tgt_n) == nil then
				if (raw_today or 0) + (raw_total or 0) > 0 then return empty_subs() end
				return nil, 0
			end
			local tgset, order = {}, {}
			local function add(t)
				if not tgset[t] then tgset[t] = true; order[#order + 1] = t end
			end
			for t in pairs(tgt_n) do add(t) end
			for t, anr in pairs(amap) do
				if (tonumber(anr) or 0) == nr then add(t) end
			end
			local tmin = {}
			for _, r in ipairs(d.diag_tgt or {}) do
				if r.key == key then tmin[r.target] = r.minutes end
			end
			local n0 = 0
			if today then n0 = (((kdayname[key] or {})[today]) or {})[nr] or 0 end
			local acc = {}
			for _, tgt in ipairs(order) do
				local sby, stot, sn, tmode = {}, 0, 0, nil
				-- 今天一律取 n 行（diag_n_tgt），历史才走 diagdayname：两侧同源，
				-- 且不会把今天的 n 分钟在「今天列」与「历史循环」里各算一次。
				for _, day in ipairs(d.days) do
					if day.date ~= today then
						local v = 0
						for x, bt in pairs(((d.diag_day_ntgt or {})[day.date] or {})[key] or {}) do
							if fold_nr(key, x) == nr then v = v + (tonumber(bt[tgt]) or 0) end
						end
						if v > 0 then sby[day.date] = v; stot = stot + v; sn = sn + 1 end
					end
				end
				local ntv = today and tgt_n[tgt] or nil
				if ntv then sby[today] = ntv; stot = stot + ntv; sn = sn + 1 end
				-- 仅未归类行允许退回「每目标活跃分钟」（t 行不带名称行号，无法归到 nr≥1）。
				if sn == 0 and nr == 0 then
					-- 只要走到这里就标 ※（tmode），哪怕 t 行也没值 —— 与改前一致：
					-- 该目标没有任何额度分钟归属，这才是用户要知道的事实。
					tmode = true
					for _, day in ipairs(d.days) do
						local v = ((d.diag_day_tgt or {})[day.date] or {})[key .. "|" .. tgt]
						if v then sby[day.date] = v; stot = stot + v; sn = sn + 1 end
					end
				end
				local _p = (d.ptr or {})[tgt]
				local ptr = (_p and _p ~= "" and _p ~= "-") and _p or nil
				local hint = ((d.dns_hint or {})[key] or {})[tgt]
				if hint == "" then hint = nil end
				local tmv = ntv or (tmode and tmin[tgt] or nil)
				acc[#acc + 1] = { target = tgt,
					today = tmv,
					by = sby, hint = hint,
					total = (sn > 0) and stot or nil,
					ptr = ptr, service = ptr and M.service_name(ptr) or nil,
					tmode = tmode or nil,
					-- 「不在任何封锁名称行」：结构映射里没有它，只能靠 n 分钟出现
					unnamed = (nr == 0 and amap[tgt] == nil) and true or nil,
					-- design §4.2：不在名单内的设备独占的目标有 t 行、但名称分钟只算名单内
					-- 设备 ⇒ 不产生 n(0) 分钟。不标一句，用户会以为是 bug。
					-- （r6-v2 保留：W262.3/W262.4 钉住这个字段，且不在 testplan §2 允许改动表里）
					solo = (nr == 0 and (tmv or 0) > 0 and n0 == 0) and true or nil }
			end
			-- 全序：今日分钟降序（无记录排最后），同分按目标名升序 —— 与其它表同口径。
			table.sort(acc, function(a, b)
				local am, bm = a.today or -1, b.today or -1
				if am ~= bm then return am > bm end
				return a.target < b.target
			end)
			-- A7（plan §1.3(d)）：差额可见 —— 父行的分钟不一定能全部拆到目标上（升级前的
			-- n 行没有目标列，采样时也可能没有流量明细）。必须在 TOP 截断**之前**累计，
			-- 否则折叠掉的条目会让差额消失；tmode 是 t 口径，不计入。
			local n_today, n_total = 0, 0
			for _, a in ipairs(acc) do
				if not a.tmode then
					n_today = n_today + (a.today or 0)
					n_total = n_total + (a.total or 0)
				end
			end
			-- R76-B：只渲染前 10 条（今日分钟降序），第 11 条起折叠成一行计数。
			local TOP = 10
			local more = 0
			if #acc > TOP then
				more = #acc - TOP
				for _ = #acc, TOP + 1, -1 do acc[_] = nil end
			end
			if #acc == 0 then
				-- V3-3（r6-n2）：一个目标都凑不出、但原始 n 分钟 > 0 ⇒ 仍返回空明细，
				-- 让页面只渲染差额行（否则这部分分钟在页面上完全不可见、也无解释）。
				if (raw_today or 0) + (raw_total or 0) > 0 then return empty_subs() end
				return nil, 0
			end
			-- V3-4（r6-n5）：明细全带 ※ ⇒ 差额行要说明「不计入本对照」。
			local tmode_only = (#acc > 0)
			if tmode_only then
				for _, a in ipairs(acc) do if not a.tmode then tmode_only = false; break end end
			end
			return { head = { target = "目标", service = "反解主机名",
				today = "今天", total = "近 30 天", note = "备注" },
				rows = acc, sum_today = n_today, sum_total = n_total,
				raw_today = raw_today, raw_total = raw_total,
				tmode_only = tmode_only or nil,
				ledger_only = ledger_only or nil }, more
		end
		local function unc_row(key)
			local perday = kdayname[key] or {}
			local has0 = false
			for _, day in ipairs(d.days) do
				if (perday[day.date] or {})[0] then has0 = true end
			end
			-- 明细数据全部来自已有 TSV 行（appmap + diagtgt/diagdaytgt），**不新增任何采样**；
			-- 「反解主机名」列的值来自 ptr 行（只读 ptrmap，不发起任何 DNS 查询）。
			-- r6-v2：明细统一由 name_subs 生成 —— 未归类行 = name_subs(key, 0)，
			-- 具名名称行 = name_subs(key, nr)，两边同一套口径，不会互相串号。
			local subs, subs_more = name_subs(key, 0)
			if subs then
				local m1 = kmeta[key]
				subs.keyname = (m1 and m1.name) or "（未知条目）"
				subs.key = key
				subs.device = dr.device
			end
			-- 出现条件：有 nr=0 的名称分钟记录（has0），**或** 有 nr=0 目标的每目标分钟
			-- （subs）。后者必须留着：名单外设备独占的目标永远不会有 n(0) 分钟，
			-- 只看 has0 会让这些目标在页面上彻底消失。
			if not (has0 or subs) then return nil end
			local by, total, nrec = {}, 0, 0
			for _, day in ipairs(d.days) do
				local v = (perday[day.date] or {})[0]
				if v then by[day.date] = v; total = total + v; nrec = nrec + 1 end
			end
			-- A7/V3-1：差额 = 原始折叠后 n 分钟 − 明细能对上的部分（同源，不用缩放后的 perday）。
			if subs then
				local u_today = math.max(0, (subs.raw_today or 0) - (subs.sum_today or 0))
				local u_total = math.max(0, (subs.raw_total or 0) - (subs.sum_total or 0))
				if u_today > 0 or u_total > 0 then
					subs.unknown_today = u_today
					subs.unknown_total = u_total
				end
			end
			return { kind = "name", device = dr.device, key = key, nr = 0,
				name = "（未归类）", total = (nrec > 0) and total or nil, by = by,
				subs = subs, subs_more = subs_more }
		end
		-- 单条目设备的未归类行要在这里先算出来：它决定设备行是否可展开
		-- （不可展开 ⇒ 那一行永远 display:none，等于看不到）。
		local u1 = nil
		if #keys == 1 then u1 = unc_row(keys[1].key) end
		kdrows[#kdrows + 1] = { kind = "dev", device = dr.device,
			total = dr.total, nkey = #keys, by = dr.by, only = only,
			nname = nmode and name_n(keys[1].key) or 0,
			expandable = ((#keys >= 2) or nmode or (u1 ~= nil)) }
		if #keys >= 2 then                      -- A3：单条目设备不产子行
			for _, k in ipairs(keys) do
				local m = kmeta[k.key]
				kdrows[#kdrows + 1] = { kind = "key", device = dr.device,
					key = k.key,
					-- A20/I1：回退链的最后一档**不许**是裸 key（`weburl_3` 之类内部
					-- 名字会漏到页面上）。kmeta 缺项时给可读占位，绝不回显 key。
					name = m and m.name or "（未知条目）",
					stale = (m and m.stale) or false,
					total = k.total, by = k.by }
				-- R76-D：多条目设备也补一行「（未归类）」（**每个**条目最多一行），
				-- 否则这类设备的目标明细与归入按钮永远没有落点。
				local u = unc_row(k.key)
				if u then kdrows[#kdrows + 1] = u end
			end
		else
			local key = keys[1].key
			if nmode then
				-- D5：单条目 ≥2 个名称行 ⇒ 子行改成「名称」（与条目子行互斥，不叠加）。
				-- 行序 = apps 行序；未归类（nr 0）排最后。
				-- L5：**没有记录的日期留空（模板印 `-`）**，不填 0 —— 与条目子行同口径，
				-- 否则 30 列全 0 会把「哪天真的有量」淹掉。
				local nm = nrnames[key] or {}
				local perday = kdayname[key] or {}
				-- F-2（round70）：整个窗口**一条记录都没有**的名称行，`total` 置 nil 而不是 0 ——
				-- 模板据此印 `-`（与日格同口径）。写 0 会把「没有名称维度的记录」读成「用了 0 分钟」。
				for nr = 1, name_n(key) do
					local by, total, nrec = {}, 0, 0
					for _, day in ipairs(d.days) do
						local v = (perday[day.date] or {})[nr]
						if v then by[day.date] = v; total = total + v; nrec = nrec + 1 end
					end
					local nsubs, nmore = name_subs(key, nr)
					-- A7/V3-1：具名名称行同一套口径 —— 差额父行用原始折叠后 n 分钟。
					if nsubs then
						local u_today = math.max(0, (nsubs.raw_today or 0) - (nsubs.sum_today or 0))
						local u_total = math.max(0, (nsubs.raw_total or 0) - (nsubs.sum_total or 0))
						if u_today > 0 or u_total > 0 then
							nsubs.unknown_today = u_today
							nsubs.unknown_total = u_total
						end
					end
					kdrows[#kdrows + 1] = { kind = "name", device = dr.device, key = key,
						nr = nr, name = nm[nr] or ("名称 #" .. nr),
						total = (nrec > 0) and total or nil, by = by,
						-- r6-v2：每条封锁名称行都能展开到它名下的目标明细
						-- （旧数据无 diag_n_tgt ⇒ name_subs 返 nil ⇒ 不可展开，行为同改前）。
						subs = nsubs, subs_more = nmore }
				end
			end
			-- 具名名称行只在 nmode 为真时出现；未归类行只要有未归类数据就出现
			-- （单名称条目以前完全没有这一行 ⇒ 也就没有明细与归入按钮）。
			if u1 then kdrows[#kdrows + 1] = u1 end
		end
	end
	d.dev_key_day_rows = kdrows

	-- D12 不变式守卫（F-R2-3）：真守卫，不是注释 —— 归约一旦与源数据对不上
	-- （如重置被重复叠加、归约口径漂移），页面顶部给出可见标记并留系统日志，
	-- 绝不静默输出错数。两条不变式：
	--   ① Σ_day dev_day_rows[dev].by == dev_rows[dev].minutes（矩阵 vs 设备合计）
	--   ② 台账合计 == Σ hist_key(窗口) + Σ 窗口内重置（台账是唯一源，不被二次计数；
	--     第 2 轮复审的注入实验证明：只有②能在 r.before 翻倍时报警）
	-- 原 ③（同设备同日 Σ_条目 devkey[dev][*][day] == devmap[dev][day]）已按 design §16.1
	-- 取消：它与 ① 同源归约、恒真不可证伪。其原覆盖类（第二层归约漂移，产品侧静默）
	-- 由测试侧 W204⑥⑦⑨ 承担 —— 那里才是这一类的真牙。
	-- A38：判据本体搬进 M.invariants(d)（纯函数，可喂人造数据做行为测试），这里只是一次调用。
	local drift = M.invariants({
		dev_rows = d.dev_rows, dev_days = devmap, devkey = devkey,
		days = d.days, ledger = ledger, dates = dates,
		hist_key = d.hist_key, rrows = rrows,
	})
	if drift then
		d.invariant_drift = drift
		pcall(function()
			(require "luci.sys").log("parentcontrol: D12 invariant drift: " .. drift)
		end)
	end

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
