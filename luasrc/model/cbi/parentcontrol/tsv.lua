-- stats_tsv 的唯一解析器 —— 列定义（契约）只在这里写一次。
-- 列表页(ui.lua)与看板(statsdata.lua)都必须走这里：两边各按下标解析过一次，
-- 结果就是 shell 侧改了列之后其中一个漏改、整列静默显示错值（显示 "-" 或错位的数字）。
local sys = require "luci.sys"
local util = require "luci.util"

local M = {}

local function num(s, def)
	local n = tonumber(s)
	if n == nil then return def or 0 end
	return n
end

-- 列定义（与 root/etc/init.d/parentcontrol 的 stats_tsv printf 一一对应）：
--   meta    <date> <daytype> <min_kb> <keep> <now>
--   entry   <key> <module> <idx> <备注> <MAC 列表> <额度> <已用> <池> <本分钟KB> <不限额度>
--           （第 11k 轮 A94：第 5 字段从单个 mac 变为**逗号连接的 MAC 列表**（行序、去重、
--            空则空串）；它仍只是**一个** TSV 字段 —— 不含 Tab/换行，列数不变）
--   name    <key> <显示名> <on|off|gone>（完整模式才有：on/off/gone 的权威展示名单，A50/D34）
--   pool    <name> <quota> <used> <members,>
--   hist    <YYYYMMDD> <minutes>
--   histkey <YYYYMMDD> <key> <minutes>
--   unallocated <YYYYMMDD> <minutes>（旧索引/无法明确映射到规则身份的已确认未分配量）
--   reset   <YYYYMMDD> <HH:MM:SS> <key> <重置前已用分钟>
--   diag    <entry_key> <name> <mac> <ip> <hostname> <online> <today_minutes> <first> <last>
--   diagtgt <entry_key> <target> <today_minutes>
--   diagday <YYYYMMDD> <entry_key> <mac> <minutes>
--   appmap  <key> <行序号> <target>
--           —— 目标 → 名称行号（0 = 未归类）。第 1 轮引入、round66 L-7 删掉过（当时 Lua 侧
--              不需要它），**round74（R74-C）重新解析**：「（未归类）」行要展开到具体目标，
--              所需的目标集合只存在于这一行里（`.map` 只由 shell 读，Lua 拿不到）。
--   diagdaytgt <YYYYMMDD> <key> <target> <minutes>
--           —— 同上，按天×目标的分钟（R74-C 一起恢复解析）。
--   dnshint <key> <target> <names>
--           —— round78：未归类目标的**反解线索**（L1 PTR + L2 被动 DNS），`names` 用 `;` 连接、
--              最多 3 个、先 PTR 再按被动 DNS 计数降序、同名去重。一个线索都没有时**整行不输出**
--              ⇒ 缺行 = 没有线索（UI 不渲染「反解：」小字，也不写「暂无」）。缺行（老 shell）
--              与「没有线索」同义，完全向后兼容。
--   ptr     <target> <名字|->
--           —— round79：未归类目标的**反解主机名**（L1 PTR），给统计页「反解主机名」列用。
--              只读 `$USAGE_DIR/ptrmap`（tick 里的 rev_ptr_sweep 写的），**统计页零 DNS**；
--              阴性缓存与「还没查过」都输出 `-`。缺行（老 shell / 开关关闭）= 没有 PTR ⇒ 页面显示 `-`，
--              完全向后兼容。（round74 那套「按目标查归属网络」的行与对应的惰性读取函数
--              已在 round79 整条删除 —— 统计页不再发起任何外部查询。）
--   flow    <mac> <主机名|-> <目标> <下行字节> <上行字节> <已在监控 0|1>
--           —— 「启用设备的全流量排行」：只对已启用条目绑定的设备采样（sample_traffic 写
--              `$USAGE_DIR/traffic/<YYYYMMDD>`），与黑名单无关 —— 这是**全部**外网流量，
--              按「设备 × 目标」聚合。页面对它只读，不触发任何采样。
--              「已在监控」= 该目标已是某个已启用 weburl 条目的封锁目标（pc_monitored_targets），
--              UI 据此把「加入监控」按钮置灰，防止重复添加。
--              缺行（老 shell / 还没采样）= 没有排行数据 ⇒ 整块不渲染，完全向后兼容。
--   flowstate <on|off>
--           —— M1d：设备内核计数器 nf_conntrack_acct 当前是否可用。首行形态（在 flow 行之前），
--              由 traffic_tsv 无条件输出；off = 已降级（采样拿不到 bytes=，排行必然为空），
--              UI 据此显示「流量统计未启用」而不是「还没有数据」。缺行（老 shell）= 视为 on。
--   appname <key> <行序号> <名称>
--           —— 一个条目里「封锁名称行」的显示名（行序号从 1 起，与 apps 行序/`pc_apps_rows`
--              一致；名称空的行已由 shell 回退成该行域名首项）。缺行（老 shell）=「无名称维度」。
--   diagv   <key> <行序号> <minutes> <target>
--           —— 冻结规格 §1：**实际命中证据**（采样侧计数器过阈值才写）。目标列必填，
--              缺列/空目标的畸形行整行忽略；同一 (key,nr,target) 多行按增量**累加**。
--              diag_v_today[key][nr] 是该名称行今天证据分钟合计（可 ≥ 父行额度分钟）。
--   incomplete <ts> <原因>
--           —— 证据文件有界（超 PC_DIAG_MAX_ROWS 就停写）或采样期间出错时的**显式缺口**
--              标记（原因如 diag-overflow）。缺行 = 没有缺口记录；UI 据此提示「数据不完整」，
--              绝不把缺口当 0 分钟静默掉。
--   diagntoday  <key> <行序号> <minutes> [<target>]
--           —— D9/D1-v2（第 2 轮）：**今天**该名称行的分钟数。由采样侧「按名称按 tick
--              记一次」写成（同一 tick 内同一名称只 +1，不再把名下多个目标的分钟相加）。
--              行序号 0 = 未归类。缺行（老 shell / 升级前的日文件）= 该天名称列显示 `-`。
--              第 5 列是 pc-quota-attribution A1 的**赢家目标**（可缺）；同一 (key,nr) 会
--              因目标不同出现多行 ⇒ 解析侧按 (key,nr) **累加**，目标另存并行表。
--   diagdayname <YYYYMMDD> <key> <行序号> <minutes> [<target>]
--           —— 同上口径的历史日分钟（30 天窗口）。缺行同样是 `-`，不是 0。
-- S31：行类型 → handler 的**分派表**。以前这是一个 ~200 行、22 个分支的 if/elseif 链，
-- 新增一类行就得在链中插一段、并小心不漏掉 `k == "name" and f[2]` 这类前置条件；
-- 现在每类行是一个独立函数，parse 只做「切字段 → 查表 → 交给 handler」，未知行静默忽略
-- （与旧实现的 else 落空等价）。
local H = {}

H.meta = function(f, d)
	d.meta = {
		date = f[2], daytype = f[3], min_kb = num(f[4], 8),
		keep = num(f[5], 90), now = f[6] or "",
	}
end

H.entry = function(f, d)
	local e = {
		key = f[2], module = f[3], idx = f[4], name = f[5] or "", mac = f[6] or "",
		quota = num(f[7]), used = num(f[8]), pool = f[9] or "",
		live_kb = num(f[10]), unlimited = (f[11] == "1"),
	}
	d.entries[#d.entries + 1] = e
	if e.key then d.by_key[e.key] = e end
end

H.name = function(f, d)
	if not f[2] then return end
	-- A50/D34 权威名单行：state ∈ {on, off, gone}；label 可为空串
	-- （无备注且无 apps 名），下游回退链对空串再退「条目 #N」。
	d.names[f[2]] = { label = f[3] or "", state = f[4] or "" }
end

H.pool = function(f, d)
	-- 池额度空串 = 没填 = 不限（注意 entry 行不同：额度 0 是显式的“一分钟都不给”）
	d.pools[#d.pools + 1] = {
		name = f[2], quota = num(f[3]), used = num(f[4]), members = f[5] or "",
		unlimited = (f[3] == nil or f[3] == ""),
	}
end

H.hist = function(f, d)
	d.hist[f[2]] = num(f[3])
end

H.histkey = function(f, d)
	local dt = f[2]
	d.hist_key[dt] = d.hist_key[dt] or {}
	d.hist_key[dt][f[3]] = num(f[4])
end

H.unallocated = function(f, d)
	-- 独立来源：shell 只把「无明确映射」的旧索引/畸形键分钟写到这里，
	-- 绝不按同名猜归属；Lua 侧仍兼容仅有 hist−histkey 残差的老 fixture。
	if f[2] then d.unallocated[f[2]] = (d.unallocated[f[2]] or 0) + num(f[3]) end
end

H.incomplete = function(f, d)
	if f[2] then d.incomplete[#d.incomplete + 1] = { ts = f[2], reason = f[3] or "incomplete" } end
end

H.reset = function(f, d)
	d.resets[#d.resets + 1] = {
		date = f[2], time = f[3], key = f[4], before = num(f[5]),
	}
end

H.diag = function(f, d)
	-- 缺字段一律容错：数值缺省 0、文本缺省空串（老日志/截断行不得让整页崩）
	d.diag[#d.diag + 1] = {
		key = f[2] or "", name = f[3] or "", mac = f[4] or "",
		ip = f[5] or "", hostname = f[6] or "",
		online = (f[7] == "1"), minutes = num(f[8]),
		first = f[9] or "", last = f[10] or "",
	}
end

H.diagtgt = function(f, d)
	d.diag_tgt[#d.diag_tgt + 1] = {
		key = f[2] or "", target = f[3] or "", minutes = num(f[4]),
	}
end

H.diagday = function(f, d)
	local dt = f[2]
	if dt then
		d.diag_day[dt] = d.diag_day[dt] or {}
		d.diag_day[dt][(f[3] or "") .. "|" .. (f[4] or "")] = num(f[5])
	end
end

H.appname = function(f, d)
	local ky = f[2]
	if ky then
		d.app_names[ky] = d.app_names[ky] or {}
		d.app_names[ky][num(f[3])] = f[4] or ""
	end
end

H.diagntoday = function(f, d)
	local ky = f[2]
	if not ky then return end
	d.diag_n_today[ky] = d.diag_n_today[ky] or {}
	local nr = num(f[3])
	-- 5 列后同一 (key,nr) 会有多行（每目标一行）⇒ **累加**，语义仍是「该名称行今天总分钟」。
	d.diag_n_today[ky][nr] = (d.diag_n_today[ky][nr] or 0) + num(f[4])
	local tg = f[5]
	if tg and tg ~= "" then
		d.diag_n_tgt[ky] = d.diag_n_tgt[ky] or {}
		local bt = d.diag_n_tgt[ky][nr]
		if not bt then bt = {}; d.diag_n_tgt[ky][nr] = bt end
		bt[tg] = (bt[tg] or 0) + num(f[4])
	end
end

H.diagv = function(f, d)
	-- diagv <key> <nr> <minutes> <target>：实际命中证据。目标必须有（无目标的行
	-- 在 shell 导出侧就被跳过了）；缺列/空目标的畸形行整行忽略，不报错。
	local ky, nr, tg = f[2], num(f[3]), f[5]
	local v = num(f[4])
	if ky and tg and tg ~= "" and v > 0 then
		d.diag_v_tgt[ky] = d.diag_v_tgt[ky] or {}
		local bt = d.diag_v_tgt[ky][nr]
		if not bt then bt = {}; d.diag_v_tgt[ky][nr] = bt end
		bt[tg] = (bt[tg] or 0) + v
		d.diag_v_today[ky] = d.diag_v_today[ky] or {}
		d.diag_v_today[ky][nr] = (d.diag_v_today[ky][nr] or 0) + v
	end
end

H.diagdayname = function(f, d)
	local ky = f[3]
	local dt = f[2]
	if dt and ky then
		d.diag_day_name[dt] = d.diag_day_name[dt] or {}
		local per = d.diag_day_name[dt][ky]
		if not per then per = {}; d.diag_day_name[dt][ky] = per end
		local nr = num(f[4])
		per[nr] = (per[nr] or 0) + num(f[5])
		local tg = f[6]
		if tg and tg ~= "" then
			d.diag_day_ntgt[dt] = d.diag_day_ntgt[dt] or {}
			local bk = d.diag_day_ntgt[dt][ky]
			if not bk then bk = {}; d.diag_day_ntgt[dt][ky] = bk end
			local bt = bk[nr]
			if not bt then bt = {}; bk[nr] = bt end
			bt[tg] = (bt[tg] or 0) + num(f[5])
		end
	end
end

H.appmap = function(f, d)
	-- R74-C：<key> <行序号> <target> ⇒ d.app_map[key][target] = nr
	local ky = f[2]
	if ky and f[4] then
		d.app_map[ky] = d.app_map[ky] or {}
		d.app_map[ky][f[4]] = num(f[3])
	end
end

H.dnshint = function(f, d)
	-- round78：<key> <target> <names> ⇒ d.dns_hint[key][target] = "a;b"
	local ky = f[2]
	if ky and f[3] and (f[4] or "") ~= "" then
		d.dns_hint[ky] = d.dns_hint[ky] or {}
		d.dns_hint[ky][f[3]] = f[4]
	end
end

H.diagdaytgt = function(f, d)
	-- R74-C：<YYYYMMDD> <key> <target> <分钟> ⇒ d.diag_day_tgt[dt][key.."|"..target]
	local dt = f[2]
	if dt and f[3] and f[4] then
		d.diag_day_tgt[dt] = d.diag_day_tgt[dt] or {}
		d.diag_day_tgt[dt][f[3] .. "|" .. f[4]] = num(f[5])
	end
end

H.ptr = function(f, d)
	-- round79：<target> <名字|-> ⇒ d.ptr[target] = "<名字>"（`-` 照原样留着，
	-- 由消费方判定「没有名字」；不在这里编造任何主机名）
	if f[2] and f[3] and f[3] ~= "" then
		d.ptr[f[2]] = f[3]
	end
end

H.flowstate = function(f, d)
	-- M1d：只认 "off"（其余/缺行 = on），向后兼容老 shell
	if f[2] and f[2] ~= "" and f[2] == "off" then d.flow_state = "off" end
end

H.flow = function(f, d)
	-- <mac> <主机名|-> <目标> <下行> <上行> <已监控>
	-- 同一 (mac,target) 只出现一次（shell 侧已聚合），这里按出现顺序追加，
	-- 排序交给消费方（statsdata 按总字节降序）。
	if not (f[2] and f[2] ~= "" and f[4] and f[4] ~= "") then return end
	local fl = {
		mac = f[2], host = (f[3] ~= "-" and f[3] or ""), target = f[4],
		down = num(f[5]), up = num(f[6]), monitored = (f[7] == "1"),
	}
	d.flows[#d.flows + 1] = fl
	if fl.host ~= "" then d.flow_devs[fl.mac] = fl.host end
end

-- 解析结果的累加器（字段语义的文档只在这里写一处；parse 本体只做分派）。
local function new_state()
	return {
		meta = {}, entries = {}, by_key = {}, pools = {},
		hist = {}, hist_key = {}, unallocated = {}, resets = {}, incomplete = {},
		-- 第 8 轮（R13/D19）：诊断明细三行
		diag = {}, diag_tgt = {}, diag_day = {},
		-- P-C/D2：名称子行的文案（缺行 = 无名称维度，D7 完全回退）
		app_names = {},
		-- D9/D1-v2（第 2 轮）：名称维度的分钟（今天 / 历史日），采样侧写的 n 行
		diag_n_today = {}, diag_day_name = {},
		-- pc-quota-attribution A1：n 行第 5 列（赢家目标）的并行表
		--   diag_n_tgt[<key>][<nr>][<target>] = 今天分钟
		--   diag_day_ntgt[<YYYYMMDD>][<key>][<nr>][<target>] = 该日分钟
		diag_n_tgt = {}, diag_day_ntgt = {},
		-- 冻结规格 §1：v 行 = **同周期实际命中目标证据**（采样侧计数器过阈值才写）。
		--   diag_v_tgt[<key>][<nr>][<target>] = 今天分钟
		--   diag_v_today[<key>][<nr>] = 该行今天证据分钟合计（可 ≥ 父行额度分钟）
		-- 不是「推测/推断」：行只在真有计数器证据时存在；缺行就是缺记录。
		diag_v_tgt = {}, diag_v_today = {},
		-- 解析期内部桶：同一 (key,nr,target) 的重复行按增量累加（不是覆盖）。
		-- R74-C：目标 → 名称行号（0 = 未归类）与按天×目标的分钟（「（未归类）」明细用）
		app_map = {}, diag_day_tgt = {},
		-- round79：<target> → PTR 主机名（只有反解开关打开且该目标已扫过才有键；缺键 = 显示 `-`）
		ptr = {},
		-- round78：<key> → <target> → 反解线索串（"a;b"）。只在有线索时才有键。
		dns_hint = {},
		-- A50/D34：name 行的权威名单（key → { label, state }）。缺行（老 shell）时
		-- 保持空表 —— 下游回退「条目 #N」，永不裸 key，向后兼容。
		names = {},
		-- 全流量排行（flow 行）：mac → target → { mac, host, target, down, up, monitored }
		flows = {}, flow_devs = {},
		-- M1d："off" = 内核 acct 计数器不可用（降级）；nil = on（含老 shell 无该行）
		flow_state = nil,
	}
end

function M.parse(raw)
	local d = new_state()
	for _, line in ipairs(util.split(raw or "", "\n")) do
		if line ~= "" then
			local f = util.split(line, "\t")
			local h = H[f[1] or ""]
			if h then h(f, d) end
		end
	end
	return d
end

-- 跑 shell 并解析。brief=true 只取 meta+entry（列表页够用，跳过历史/池/计数器）。
function M.read(brief)
	local cmd = "/etc/init.d/parentcontrol stats_tsv"
		.. (brief and " brief" or "") .. " 2>/dev/null"
	return M.parse(sys.exec(cmd) or "")
end

return M
