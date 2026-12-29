-- 使用统计 · 按设备视图（原 statsdata.lua collect 第 6 节，N17 按职责拆出）。
-- 纯投影：只读 ctx/rows/ledger，写回 d.dev_totals / d.dev_rows / d.dev_days / d.dev_key_day_rows
-- 等字段；不碰数据源口径，也不改 D12 守卫的判据本体（M.invariants 仍由调用方传入）。
local M = {}

function M.build(d, rows, share_base, ctx)
	local ledger, meta, labels, key_on, nz = ctx.ledger, ctx.meta, ctx.labels, ctx.key_on, ctx.nz
	local service_name, invariants = ctx.service_name, ctx.invariants
	local dates, rrows = ctx.dates, ctx.rrows
	for _, r in ipairs(rows) do
		local dev = r.device or ""
		if dev ~= "" then
			d.dev_totals[dev] = (d.dev_totals[dev] or 0) + r.minutes
		end
	end
	local drows = {}
	for dev, v in pairs(d.dev_totals) do
		drows[#drows + 1] = { device = dev, minutes = v,
			share = (share_base > 0) and math.floor(v * 100 / share_base + 0.5) or 0 }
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
	-- 读入后**不做任何缩放/补造**（冻结规格 §1）：n 行就是采样侧按实际命中证据写的分钟，
	-- 与台账对不上时如实显示差额；旧数据没 n 行就显示 `-`，不按比例缩放也没有「无 n 时整笔进未归类」。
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
		-- B4：实际命中证据 v 与 n 赢家按同一 (key,nr,target) 取较大值合并，不丢弃；
		-- 多目标同分钟各 1 分时父行与明细同步（各自最多计一次，不重复计同一目标）。
		-- 仅当该 (key,nr) 的 n 行带赢家目标（5 列）时，v 里其它目标的证据分钟才是额外命中证据；
		-- n 行无目标（4 列，老数据/未归因）时 v 只是这些 n 分钟的拆分，不得再加（W365.2/W366.1）。
		for key, bynr in pairs(d.diag_v_tgt or {}) do
			for nr, bt in pairs(bynr) do
				local fn = fold_nr(key, nr)
				local ntgt = ((d.diag_n_tgt or {})[key] or {})[nr]
				if ntgt then
					for tgt, v in pairs(bt) do
						local nv = tonumber(ntgt[tgt]) or 0
						v = tonumber(v) or 0
						if v > nv then bump(key, today, fn, v - nv) end
					end
				else
					-- N4：v-only 的 (key,nr)（没有任何 n 行覆盖）也必须进入父级
					-- 名称合计；否则详情有 v 目标分钟、父行 total 却是 nil(-)，
					-- 差额算成负数被模板整行隐藏。若该 nr 已有 n 分钟（4 列无目标
					-- 的老 n 行），按 W366.1 v 只是这些 n 分钟的拆分，不得再加。
					local nmin = tonumber((((d.diag_n_today or {})[key] or {})[nr]) or 0)
					if nmin <= 0 then
						local addv = 0
						for _, vv in pairs(bt) do addv = addv + (tonumber(vv) or 0) end
						if addv > 0 then bump(key, today, fn, addv) end
					end
				end
			end
		end
	end
	-- 冻结规格 §1：退回「flowtop/上一分钟最大流量猜目标」与旧等比缩放伪造守恒——
	-- 名称分钟的唯一来源是采样侧按实际命中证据写的 n 行（多目标同分钟各记一次，
	-- Σ名称可 >= 条目分钟）；不再按台账额度等比缩放、不删无台账天的 n 行、
	-- 不用台账补造「未归类」名称行（旧数据如实显示 `-`）。
	local ledfill = {}
	-- ledger_only 说明行（W366.3）：**只记录、不造分钟**。某天某条目有台账额度、
	-- 但整天没有任何 n/v 行 ⇒ 这些分钟已经在父行合计里，却无法归到任何封锁名称。
	-- 这里只把这类 (key,dt) 记进 ledfill，交给 name_subs(nr=0) 产出「只有台账汇总」
	-- 的差额说明；**不往 kdayname 里插 nr=0**（插了就是伪造名称归属，正是规格 §1 禁止的）。
	for dt, perkey in pairs(ledger) do
		for key, ent in pairs(perkey) do
			ent = tonumber(ent) or 0
			if ent > 0 then
				-- 「有明细」要同时看 n 行（赢家归属）与 v 行（实际命中证据）：
				-- 只有 v 行的天也有可展开的目标明细，不能再被当成「只有台账汇总」。
				local has_n = false
				local tod = (d.diag_n_today or {})[key]
				local vtd = (d.diag_v_today or {})[key]
				if dt == today and tod then
					for _, v in pairs(tod) do
						if (tonumber(v) or 0) > 0 then has_n = true; break end
					end
				else
					local byk = ((d.diag_day_name or {})[dt] or {})[key]
					if byk then
						for _, v in pairs(byk) do
							if (tonumber(v) or 0) > 0 then has_n = true; break end
						end
					end
				end
				if not has_n and dt == today and vtd then
					for _, v in pairs(vtd) do
						if (tonumber(v) or 0) > 0 then has_n = true; break end
					end
				end
				if not has_n then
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
			-- 实际命中证据（v 行）：采样侧同一 tick 里过阈值的每个目标各记一次（不只赢家）。
			-- 它只**补** n 行没覆盖到的目标（同 (key,nr,target) 两边都有 ⇒ 只算一次，不重复计），
			-- 也只在 nr≥1 行拿不到 n 赢家时提供可展开的目标。v 行只有「今天」（历史无此表）。
			local tgt_v = {}
			for x, bt in pairs((d.diag_v_tgt or {})[key] or {}) do
				if fold_nr(key, x) == nr then
					for t, v in pairs(bt) do tgt_v[t] = (tgt_v[t] or 0) + (tonumber(v) or 0) end
				end
			end
			-- V3-1 第 2 步：差额父行必须与明细**同源** —— 用原始 n 分钟（diag_n_today /
			-- diag_day_name，折叠后），**不是**按台账缩放后的 kdayname。
			-- 恒等式：明细 Σ ≤ raw（每条 n 分钟只落在某一个 (key, 折叠后行号, 目标) 上）。
			-- S5：raw 必须是原始 n 行按 fold_nr 折叠后的**求和**（不是对折叠映射取值，
			-- 也不是取 max）；否则越界/重复行号折叠后的差额会算错。
			local raw_today = 0
			if today then
				for x, v in pairs((d.diag_n_today or {})[key] or {}) do
					if fold_nr(key, x) == nr then raw_today = raw_today + (tonumber(v) or 0) end
				end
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
			if nr ~= 0 and next(tgt_n) == nil and next(tgt_v) == nil then
				if (raw_today or 0) + (raw_total or 0) > 0 then return empty_subs() end
				return nil, 0
			end
			local tgset, order = {}, {}
			local function add(t)
				if not tgset[t] then tgset[t] = true; order[#order + 1] = t end
			end
			for t in pairs(tgt_n) do add(t) end
			for t in pairs(tgt_v) do add(t) end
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
				-- B4：同目标 n 赢家与 v 证据取较大值合并（不丢弃证据、不重复计同分钟）。
				-- 只有 v 超过 n 赢家（或 n 赢家缺失）时才标证据；v==n 说明分钟已由 n 归属（W365.5）。
				local ev = false
				if today and tgt_v[tgt] then
					if not ntv or tgt_v[tgt] > ntv then ntv = tgt_v[tgt]; ev = true end
				end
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
					ptr = ptr, service = ptr and service_name(ptr) or nil,
					tmode = tmode or nil,
					-- ev：这个目标的今天分钟来自**实际命中证据**（v 行），不是 n 行赢家归属。
					-- 页面据此标注「实际命中证据」—— 不得写成推测/推断。
					evidence = ev or nil,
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
				local u_today = (subs.raw_today or 0) - (subs.sum_today or 0)
				local u_total = (subs.raw_total or 0) - (subs.sum_total or 0)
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
						local u_today = (nsubs.raw_today or 0) - (nsubs.sum_today or 0)
						local u_total = (nsubs.raw_total or 0) - (nsubs.sum_total or 0)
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
	local drift = invariants({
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
end

return M
