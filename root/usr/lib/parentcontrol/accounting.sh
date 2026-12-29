#!/bin/sh
# 诊断 bump/容量助手（由 init.d source；init.d 行数受 PC_MAX_INITD=3600 硬门禁）。
# 依赖 init.d 提供的 USAGE_DIR/STATE_DIR/diag_file/entry_disp_name。

# 诊断/证据文件有界：超过 PC_DIAG_MAX_ROWS 后不再追加并在状态目录留 incomplete 标记。
_diag_full() {
	# locals-out: _DIAG_FULL
	# 输出契约（非豁免）：_DIAG_FULL 是「本 tick 已判溢出」的**置位**，必须落在调用方
	# （sample_diag_counters）的动态作用域里。在这里 local 掉会把置位吞在本函数内，
	# 热路径退回每 key 扫描全文件（N13 的性能契约）。仅此函数 + 此变量，非全局放开。
	[ "${_DIAG_FULL:-0}" = 1 ] && return 0  # N13: 置位后本 tick 不再扫全文件
	local _lf _ln
	_lf=$(diag_file)
	[ -f "$_lf" ] || return 1
	_ln=$(awk 'END{print NR+0}' "$_lf" 2>/dev/null)
	case "$_ln" in ''|*[!0-9]*) _ln=0 ;; esac
	if [ "$_ln" -ge "${PC_DIAG_MAX_ROWS:-20000}" ]; then
		mkdir -p "$STATE_DIR" "$USAGE_DIR/diag"
		grep -q 'diag-overflow' "$STATE_DIR/incomplete" 2>/dev/null || printf '%s diag-overflow\n' "$(date +%s)" >> "$STATE_DIR/incomplete"
		_DIAG_FULL=1
		return 0
	fi
	return 1
}

# 原子批写诊断文件（S26/N14）：t/n/v/c 四类 bump 合并为**一次** awk 重写 + 唯一临时文件
# + 单次 mv；失败时旧文件原样保留（无部分提交），调用方保留旧基线+fired 重试即可，
# 不会出现「前半已写、后半失败 → 下 tick 同一 delta 重加」的双计。把 c 放进同一批
# 是 N14 的关键：只批 t/n/v、c 逐条另写时，c 的中间失败会让 t/n/v 已落盘而行号基线
# 未推进，重试即重复计入。
# spec 每行：`t<TAB>key<TAB>target` / `n<TAB>key<TAB>nr[<TAB>tg]` /
# `v<TAB>key<TAB>nr<TAB>tg` / `c<TAB>key<TAB>mac<TAB>ip<TAB>hn<TAB>now<TAB>name`；
# 键/目标/地址/主机/展示名均为单行无 TAB（entry_disp_name 已 tr 掉 \t\r\n，
# _hosts 按空格切分，故 ip/hn 不含空白）。
diag_bump_batch() { # $1=spec 文件 [$2=提交 key $3=提交序号]
	# N14-tail（round41 收口）：可选提交标记。给了 $2/$3 时，本次原子重写会**同时**写入
	# 一行 `b<TAB>key<TAB>seq`（并丢掉该 key 旧的标记行），使「诊断行已提交」这个事实
	# 与提交内容落在同一个 rename 的同一文件里 —— 调用方据此判定 pending 日志是否已应用。
	# 没有这个标记，基线写失败/进程在诊断与基线之间退出就无法区分「已提交」与「未提交」：
	# 重放要么重复计入、要么永久丢掉待补证据。
	local _f _tmp _spec="$1" _ck="${2:-}" _cs="${3:-}"
	if _diag_full; then return 0; fi
	[ -s "$_spec" ] || return 0
	_f=$(diag_file) || return 1
	mkdir -p "$USAGE_DIR/diag" || return 1
	[ -f "$_f" ] || : > "$_f" || return 1
	# S20：临时名必须唯一不可预测（mktemp）；拿不到就中止，绝不退回 `<file>.$$`
	# 这种可预测名 —— 预置 symlink 就能把批写引到别处。
	_tmp=$(mktemp "${_f}.XXXXXX" 2>/dev/null) || return 1
	awk -F'\t' -v OFS='\t' -v opfile="$_spec" -v ckey="$_ck" -v cseq="$_cs" '
		function join(a, n,   s, i) { s = a[1]; for (i = 2; i <= n; i++) s = s OFS a[i]; return s }
		function apply_t(k, tg,   i, f, n) {
			for (i = 1; i <= nrows; i++) {
				n = split(rows[i], f, "\t")
				if (f[1] == "t" && f[2] == k && f[3] == tg) { f[4] = f[4] + 1; rows[i] = join(f, n); return }
			}
			rows[++nrows] = "t" OFS k OFS tg OFS 1
		}
		function apply_n(k, nr, tg,   i, f, n) {
			for (i = 1; i <= nrows; i++) {
				n = split(rows[i], f, "\t")
				if (f[1] == "n" && f[2] == k && f[3] == nr && ((n >= 5) ? f[5] : "") == tg) {
					f[4] = f[4] + 1; rows[i] = join(f, n); return
				}
			}
			if (tg == "") rows[++nrows] = "n" OFS k OFS nr OFS 1
			else rows[++nrows] = "n" OFS k OFS nr OFS 1 OFS tg
		}
		function apply_v(k, nr, tg,   i, f, n) {
			for (i = 1; i <= nrows; i++) {
				n = split(rows[i], f, "\t")
				if (f[1] == "v" && f[2] == k && f[3] == nr && ((n >= 5) ? f[5] : "") == tg) {
					f[4] = f[4] + 1; rows[i] = join(f, n); return
				}
			}
			rows[++nrows] = "v" OFS k OFS nr OFS 1 OFS tg
		}
		# c 行语义与旧 diag_bump_c 逐字节一致：minutes+1、ip/host 空位只填一次、
		# first 只写一次、last 每次刷新、展示名快照每次重写（A24/W101/D31/A44）。
		function apply_c(k, mc, ip, hn, now, nm,   i, f, n) {
			for (i = 1; i <= nrows; i++) {
				n = split(rows[i], f, "\t")
				if (f[1] == "c" && f[2] == k && f[3] == mc) {
					f[6] = f[6] + 1
					if (f[4] == "" || f[4] == "-") f[4] = ip
					if (f[5] == "" || f[5] == "-") f[5] = hn
					if (f[7] == "") f[7] = now
					f[8] = now
					f[9] = nm
					if (n < 9) n = 9
					rows[i] = join(f, n); return
				}
			}
			rows[++nrows] = "c" OFS k OFS mc OFS ip OFS hn OFS 1 OFS now OFS now OFS nm
		}
		{
			# 同一 key 的旧提交标记随本次重写一起被替换，保证标记行数有界（每 key 至多一行）。
			if (ckey != "" && $1 == "b" && $2 == ckey) next
			rows[++nrows] = $0
		}
		END {
			while ((getline op < opfile) > 0) {
				if (op == "") continue
				no = split(op, o, "\t")
				if (o[1] == "t") apply_t(o[2], o[3])
				else if (o[1] == "n") apply_n(o[2], o[3], (no >= 4) ? o[4] : "")
				else if (o[1] == "v") apply_v(o[2], o[3], (no >= 4) ? o[4] : "")
				else if (o[1] == "c") apply_c(o[2], o[3], o[4], o[5], o[6], o[7])
			}
			close(opfile)
			for (i = 1; i <= nrows; i++) print rows[i]
			if (ckey != "" && cseq != "") print "b" OFS ckey OFS cseq
		}' "$_f" > "$_tmp" && mv -f "$_tmp" "$_f" || { rm -f "$_tmp"; return 1; }
	return 0
}

# fired.<key> = 本 key 尚待落 n 的额度分钟数（第 1 行）。历史文件是空 boolean（乃至
# 任意非数字内容），一律按 1 个待补分钟兼容；这样 N14 的旧/新周期不会互相吞并。
# 第 2 行是可选的「最后已消费的 pending 身份（seq）」：消费凭身份幂等，同一 seq 重试
# 不再扣计数（旧周期也就吃不到后续周期新加的分钟）。只读第 1 行取计数，故历史 boolean
# 与按整行解析的旧证据脚本都不受影响。
fired_count() { # $1=key -> stdout count
	local _f _n
	_f="$STATE_DIR/fired.$1"
	[ -f "$_f" ] || { echo 0; return 0; }
	_n=; IFS= read -r _n < "$_f" 2>/dev/null
	case "$_n" in ''|*[!0-9]*) _n=1 ;; esac
	[ "$_n" -gt 0 ] || _n=0
	echo "$_n"
}

# 最后已消费的 pending 身份（无记录 ⇒ 空串）。计数扣到 0 时记录被改名成 fired0.<key>
# （离开 fired.* 命名空间，保持「零即无文件」的旧契约），身份仍能从那里读回。
fired_seq() { # $1=key -> stdout seq
	local _f _n _s _v
	for _f in "$STATE_DIR/fired.$1" "$STATE_DIR/fired0.$1"; do
		[ -f "$_f" ] || continue
		_n=; _s=; { IFS= read -r _n; IFS= read -r _s; } < "$_f" 2>/dev/null
		_v="$_s"
		case "$_v" in ''|*[!0-9A-Za-z-]*) _v= ;; esac
		[ -n "$_v" ] && { printf '%s' "$_v"; return 0; }
	done
	return 0
}

# 计数状态写入：唯一临时名 + 单次 mv（原子替换）。写失败 ⇒ 旧有效值原样保留；绝不先
# 截断目标文件再写 —— 否则失败后留下空文件，会被当成「旧 boolean = 1」吞掉已有待补分钟。
_fired_store() { # $1=key $2=count $3=seq（可空） -> 0 ok / 1 写失败
	local _f _tmp _bad _rc
	_f="$STATE_DIR/fired.$1"
	_tmp=$(mktemp "${_f}.XXXXXX" 2>/dev/null) || return 1
	# 每条必需写单独检查：分组的退出状态只取最后一条命令，旧写法最后一条是 `if seq`，
	# seq 为空时 `if` 恒 0，首个 count printf 失败就被吞掉，随后 mv 空的 tmp 覆盖旧有效计数。
	# 组末显式 `[ "$_bad" = 0 ]` 同时覆盖「重定向失败 ⇒ 整组未执行」：那种情形 _bad 仍是 0，
	# 但组状态非 0，照样拒绝替换。
	_bad=0
	{
		printf '%s\n' "$2" || _bad=1
		if [ -n "${3:-}" ]; then printf '%s\n' "$3" || _bad=1; fi
		[ "$_bad" = 0 ]
	} > "$_tmp" 2>/dev/null
	_rc=$?
	if [ "$_bad" != 0 ] || [ "$_rc" != 0 ]; then rm -f "$_tmp"; return 1; fi
	mv -f "$_tmp" "$_f" 2>/dev/null || { rm -f "$_tmp"; return 1; }
	return 0
}

fired_add() { # $1=key：额度 +1 分钟（保留已消费身份，新分钟不被旧周期吃掉）
	local _n _s
	_n=$(fired_count "$1"); _n=$((_n + 1))
	_s=$(fired_seq "$1")
	_fired_store "$1" "$_n" "$_s" || return 1
	rm -f "$STATE_DIR/fired0.$1" 2>/dev/null
	return 0
}

# 按消费身份幂等消费：$1=key $2=消费身份（seq） $3=分钟数（缺省 1）。
# 同一身份重试不再扣计数；扣到 0 时改名 fired0.<key>（内容已由原子替换落地，改名只是
# 回到「零即无文件」契约）。写失败返回 1 且旧值不变 —— 调用方必须保留恢复凭据。
fired_consume() {
	local _c _s _n
	_c=$(fired_count "$1"); _s=$(fired_seq "$1")
	[ -n "${2:-}" ] && [ "$_s" = "$2" ] && return 0
	_n=$((_c - ${3:-1}))
	[ "$_n" -gt 0 ] || _n=0
	_fired_store "$1" "$_n" "${2:-$_s}" || return 1
	if [ "$_n" -le 0 ]; then
		[ -f "$STATE_DIR/fired.$1" ] && mv -f "$STATE_DIR/fired.$1" "$STATE_DIR/fired0.$1" 2>/dev/null
	fi
	return 0
}

# pending 的稳定消费身份 `<pid>-<seq>`：seq 取状态目录里的单调计数器，使同一进程在同一
# 秒内连续两次采样也拿到不同身份（身份重用会让新周期的分钟被旧周期当成已消费而吃掉）。
# 格式保持 `<digits>-<digits>`，与公开兼容过滤器对 `b` 标记的既有契约一致。
diag_next_seq() {
	local _f _c _tmp
	_f="$STATE_DIR/pcseq"; _c=0
	[ -f "$_f" ] && { IFS= read -r _c < "$_f" 2>/dev/null; }
	case "$_c" in ''|*[!0-9]*) _c=0 ;; esac
	_c=$((_c + 1))
	# 序号状态先落盘，成功才发布身份：写失败返回非 0 且不输出任何可当有效 seq 的串，
	# 否则同进程下一次会再算出同一个身份（上一批已消费 ⇒ fired_consume 跳过本次扣减，
	# 之后 pending 反复补 n）。用临时文件 + 单次 mv 原子替换而不是直写 pcseq：直写若
	# 半截失败会留下空/半值，计数器回到 0 后迟早重发已用过的 `<pid>-<n>`。
	_tmp=$(mktemp "${_f}.XXXXXX" 2>/dev/null) || return 1
	printf '%s\n' "$_c" > "$_tmp" 2>/dev/null || { rm -f "$_tmp"; return 1; }
	mv -f "$_tmp" "$_f" 2>/dev/null || { rm -f "$_tmp"; return 1; }
	printf '%s-%s\n' "$$" "$_c"
}

# N14-tail（round41 收口）：pending 日志恢复（每个 key 采样开始处调用）。
# pending = `<STATE_DIR>/diag.pend.<key>`：首行 `#seq <seq>`，其后是基线候选
# （`/<path><TAB><value>`）与 t/n/v/c ops。批写与 `b<TAB>key<TAB>seq` 提交标记同一次
# rename 落地，所以两种中间态可判：
#   - 标记在 ⇒ 批已提交，只需补推进基线（绝对计数器，重放幂等），不重写任何行；
#   - 标记不在 ⇒ 先重放 ops（补写待补证据），成功才推进基线并删 pending。
# 返回 0 = 本 tick 可继续写；1 = pending 仍待处理（调用方必须跳过本 key：不能覆盖，
# 也不能提前推进基线，否则待补证据永久丢失或重复计入）。
diag_pend_recover() { # $1=key
	local _pend _seq _own _pbf _pv _t _has_ops _bad _l
	_pend="$STATE_DIR/diag.pend.$1"
	[ -f "$_pend" ] || return 0
	_seq=; _own=
	while IFS= read -r _l; do
		case "$_l" in
		'#seq '*) [ -n "$_seq" ] || _seq=${_l#'#seq '} ;;
		'#own '*) [ -n "$_own" ] || _own=${_l#'#own '} ;;
		'#'*) ;;
		*) break ;;
		esac
	done < "$_pend"
	# 无 #seq 的旧 pending 用固定 legacy：同一份 pending 跨进程重放仍幂等（不再带 $$）。
	[ -n "$_seq" ] || _seq="legacy"
	# 本 pending 明确拥有的额度分钟数（`#own N`）：只有真记了额度分钟的批才有权消费
	# fired。<key>。旧格式（无 #own）按 n/v 行判定 —— 旧实现只在 fired 存在时才写 n/v，
	# 只带 t/c 的旧批不拥有名称分钟，不得吃掉当前周期新加的分钟。零 ops 拥有 0。
	if [ -n "$_own" ]; then
		case "$_own" in *[!0-9]*) _own=0 ;; esac
	else
		_own=0
		grep -qE '^[nv]	' "$_pend" && _own=1
	fi
	# 零 ops（纯基线候选）不得重写诊断文件 —— 否则 diag_bump_batch 会凭空创建当日
	# diag（W101/W151 zero）。只有真有 t/n/v/c 公开行时才需要批写与提交标记。
	_has_ops=0
	grep -qE '^[tnvc]	' "$_pend" && _has_ops=1
	if [ "$_has_ops" = 1 ]; then
		# 标记必须精确匹配 `b<TAB>key<TAB>seq`（NF==3）；否则旧文件里的近似行会让恢复误判已提交。
		if ! awk -F'\t' -v k="$1" -v s="$_seq" \
			'$1 == "b" && NF == 3 && $2 == k && $3 == s { f = 1 } END { exit(f ? 0 : 1) }' "$(diag_file)" 2>/dev/null; then
			diag_bump_batch "$_pend" "$1" "$_seq" >/dev/null 2>&1 || return 1
		fi
	fi
	# 局部 IFS：不依赖调用方是否定义了 $TAB（独立单测可能只 source 本文件）。
	_t=$(printf '\t')
	# 基线写入失败不得删 pending：部分基线已推进是允许的（绝对计数器重写幂等），
	# 但必须保留剩余候选等待下次重试，且绝不提前删掉证据来源。
	_bad=0
	while IFS="$_t" read -r _pbf _pv; do
		case "$_pbf" in /*) [ -n "$_pv" ] && { printf '%s\n' "$_pv" > "$_pbf" || _bad=1; } ;; esac
	done < "$_pend"
	[ "$_bad" = 1 ] && return 1
	# 先消费计数、成功后才删 pending（事务尾）：消费按本 pending 的稳定身份 + 拥有
	# 分钟数幂等，且写失败非 0 返回并原样保留旧计数 ⇒ pending 留作恢复凭据可重试，
	# 不会出现「pending 删了、计数没减，下次又补一次 n」；旧周期的身份也吃不到新周期
	# 新加的分钟。零 ops 拥有 0，不消费也不误删 fired。
	if [ "$_own" -gt 0 ]; then
		fired_consume "$1" "$_seq" "$_own" || return 1
	fi
	rm -f "$_pend"
	return 0
}

# 单条 t/n/v/c bump：生成单行 spec 走同一原子批写路径（保留旧函数名给调用方/自测）。
_diag_bump_one() { # $1=spec 单行
	local _op
	# S20：同上，不可预测名；mktemp 失败即中止（调用方按「没 bump」处理）。
	_op=$(mktemp "${TMPDIR:-/tmp}/pc-dbgop.XXXXXX" 2>/dev/null) || return 1
	printf '%s\n' "$1" > "$_op" || return 1
	diag_bump_batch "$_op"
	local _r=$?
	rm -f "$_op"
	return $_r
}

# t <entry_key> <target> <minutes>
diag_bump_t() { # $1=key $2=target
	_diag_bump_one "$(printf 't\t%s\t%s' "$1" "$2")"
}

# c <entry_key> <mac> <ip> <hostname> <minutes> <first> <last> <name>；minutes+1、first 只写一次、
# last 每次刷新（A24/W101）。$4–$8 位置/语义不变；$9=展示名快照（D31/A44，每次 bump 重写）。
# nm/hn 是字符串类传参，改走环境：awk -v 会解释反斜杠转义（a\tb→真 TAB、
# a\\b 丢反斜杠、\061→1），ENVIRON 原样透传（A47/review10 Low-1）。
diag_bump_c() { # $1=key $2=mac $3=ip $4=hostname
	local _now _nm
	if _diag_full; then return 0; fi
	_now=$(date +%H:%M:%S)
	_nm=$(entry_disp_name "$1")
	# c 与 t/n/v 走同一原子批写（N14）：单独 rewrite 会让 c 失败时 t/n/v 已提交、
	# 基线未推进，重试就重复计入。这里只是单条特例，批量路径见调用方 _ops。
	_diag_bump_one "$(printf 'c\t%s\t%s\t%s\t%s\t%s\t%s' "$1" "$2" "$3" "$4" "$_now" "$_nm")"
}

# n <entry_key> <名称行号> <minutes> [<目标>]（行号 0 = 未归类）—— 本设备额度按封锁名称的分类：
# 仅在 sample_counters 已为该 key 记了 1 分钟额度（fired.<key>）时由 sample_diag_counters
# （或无诊断链时的兜底）调用一次；同一额度分钟只归一个名称。第 5 列是该分钟的**赢家目标**
# （pc-quota-attribution A1），可空 —— 空时行为与旧 4 列逐字节等价。
diag_bump_n() { # $1=key $2=名称行号 $3=赢家目标（可空）
	if [ -n "${3:-}" ]; then _diag_bump_one "$(printf 'n\t%s\t%s\t%s' "$1" "$2" "$3")"
	else _diag_bump_one "$(printf 'n\t%s\t%s' "$1" "$2")"; fi
}

# 一次批写补 N 个同名 n 分钟（fallback 失败期间可能累积多个 fired 分钟）。
# N14-tail：走与 sample_diag_counters 同一份 pending 事务（`#seq`/`#own N` + N 个 n 行
# 落 pending → 提交标记与 ops 同一次 rename 落地 → diag_pend_recover 同一尾：基线、按
# 身份/拥有分钟数消费 fired、删 pending）。任何一步中断都可重放：已落 n 不会再被补一
# 次，计数不会漏减/重减。失败时整批不落盘，调用方保留完整计数重试。
diag_bump_n_minutes() { # $1=key $2=名称行号 $3=minutes
	local _i=0 _seq _pend _bp
	case "${3:-0}" in ''|*[!0-9]*) return 1 ;; esac
	[ "$3" -gt 0 ] || return 0
	_seq=$(diag_next_seq) || return 1
	_pend="$STATE_DIR/diag.pend.$1"
	# 已有未收尾的 pending 必须先由调用方恢复，不能覆盖（重建会把已落盘的 n 重放成重复行）。
	[ -f "$_pend" ] && return 1
	_bp=$(mktemp "${_pend}.XXXXXX" 2>/dev/null) || return 1
	if ! printf '#seq %s\n#own %s\n' "$_seq" "$3" > "$_bp" 2>/dev/null; then rm -f "$_bp"; return 1; fi
	while [ "$_i" -lt "$3" ]; do
		printf 'n\t%s\t%s\n' "$1" "$2" >> "$_bp" 2>/dev/null || { rm -f "$_bp"; return 1; }
		_i=$((_i + 1))
	done
	mv -f "$_bp" "$_pend" 2>/dev/null || { rm -f "$_bp"; return 1; }
	# 批写本身失败 ⇒ 诊断未动（原子 rename 未发生），pending 不携带已提交内容；清掉它，
	# fired 计数仍是完整凭据（重试重建同一个批，不丢不重）。提交成功后 pending 必须保留，
	# 直到消费与清理完成（失败的消费/退出由下次 recover 幂等重放）。
	diag_bump_batch "$_pend" "$1" "$_seq" >/dev/null 2>&1 || { rm -f "$_pend"; return 1; }
	diag_pend_recover "$1" >/dev/null 2>&1 || return 1
	return 0
}

# v <entry_key> <名称行号> <minutes> <目标> —— 本 tick 实际命中证据（冻结规格 §1）：该 tick 记了
# 额度分钟且该目标过阈值才 +1（同 (key,nr,target) 累加）。无证据不写行，绝不猜目标（W365.5）。
diag_bump_v() { # $1=key $2=名称行号 $3=目标
	_diag_bump_one "$(printf 'v\t%s\t%s\t%s' "$1" "$2" "$3")"
}

# 取值助手（A83-2）：$1=表内容（`k|v|…` 以 `|` 串联）$2=键 ⇒ 结果放全局 _MV（有意不加 local）。
diag_map_get() { _MV=${1#*"|$2|"}; [ "$_MV" = "$1" ] && { _MV=0; return 0; }; _MV=${_MV%%|*}; }

# task57：pending 临时文件发布前的落盘完整性回读。纯 shell，不新增 fork。
# 只认本 key 自己会产生的行：两行精确头、基线候选（/path<TAB>数字）、本 key 的 t/n/v/c ops；
# 行数必须与构造时登记的期望值一致 —— 部分写/漏写/多写一律拒绝发布。
_diag_pend_verify() { # $1=file $2=pseq $3=own $4=expected_lines $5=key
	local _f _seq _own _exp _key _n _l _o _r _k2 _val
	_f=$1 _seq=$2 _own=$3 _exp=$4 _key=$5 _n=0
	[ -r "$_f" ] || return 1
	while IFS= read -r _l; do
		_n=$((_n + 1))
		case "$_n" in
		1) [ "$_l" = "#seq $_seq" ] || return 1; continue ;;
		2) [ "$_l" = "#own $_own" ] || return 1; continue ;;
		esac
		_o=${_l%%"$TAB"*}
		case "$_o" in
		/*)
			_val=${_l#*"$TAB"}
			[ "$_val" != "$_l" ] || return 1
			case "$_val" in ''|*[!0-9]*) return 1 ;; esac
			;;
		t|n|v|c)
			_r=${_l#*"$TAB"}; _k2=${_r%%"$TAB"*}
			[ "$_k2" = "$_key" ] || return 1
			;;
		*) return 1 ;;
		esac
	done < "$_f"
	[ "$_n" = "$_exp" ] || return 1
	return 0
}

# ============================================================================
# 诊断采样（原 init.d sample_diag_counters；init.d 行数受 PC_MAX_INITD=3600 门禁）
# ============================================================================
sample_diag_counters() { # $1=阈值（字节）
	# Part B（pc-dns-cpu）：热路径不再把 diag.map 拼进 _map_c/_map_t/_map_u 大串、也不再循环内
	# diag_map_get 全串扫描；改为把 c|/t|/u| 写成 `_dc_/_dt_/_du_` 赋值文件后 `.` 载入，
	# 循环内 eval 取变量 = $O(1)$。diag_map_get 函数体保留（W149）；awk 汇总格式不变（W148）。
	# 键名来自 iptables 链名（产品侧为 [A-Za-z0-9_]；`.` 赋值不能含 `-`），值为 awk 数字。
	# R1-M1：变量名带 PC_DIAG_GEN 世代前缀，同进程缩表重入时「未命中」不吃上一轮陈旧非零。
	local _thr _key _m _i _n _v _bf _d _mac _tg _dump _tf _hosts _ip _hn _k _map _ln _b _r _NL _pak _dead _req _nr _rest _ex _exb _buf _d_unc _d_all _fired _win_nr _win_d _win_tg _dns_tg _dns_d _dns_st _a _vn _sum_all _dfail _DIAG_FULL _evbuf _evcbuf _bp _ops _pbf _pv _akeys _now _nm _pend _pseq _pf _has_ops _explines _ran _erest _eline _vrest _vline
	# 本 tick 是否留下了未落盘证据（供 sample_counters 兜底路径判断，避免重复写 n）。
	PC_DIAG_PENDING_FAIL=0
	[ -n "$ipt" ] || return 0
	# 没装诊断链（未启用 / 无未覆盖客户端）就不采样
	$ipt -t mangle -n -L "$TAGD" >/dev/null 2>&1 || return 0
	_thr=$1; mkdir -p "$STATE_DIR" "$USAGE_DIR/diag"
	_dump="$STATE_DIR/diag.dump.$$"; _tf="$STATE_DIR/diag.tg.$$"; _map="$STATE_DIR/diag.map.$$"
	PC_DIAG_GEN=$(( ${PC_DIAG_GEN:-0} + 1 ))
	{ $ipt -t mangle -nvx -L 2>/dev/null; $ipt6 -t mangle -nvx -L 2>/dev/null; } > "$_dump"
	# A83-1：单遍化的唯一一次 awk（默认 FS，容忍行首空格计数列）。c|<链>|<目标>|<和> 按 (链,目标)
	# 累加；t|<目标>|<和> 按目标跨全部链累加（不得加 ^PC 过滤，否则非 PC* 链跳向 PCDC_* 时与旧算法分叉）。
	# u|<PCDT 链>|<和>（round73）：PCDT_<key>_<n> 链内**只匹配 -m mac 规则**的字节和 = 未覆盖设备的流量。
	# 必须按 mac 匹配过滤（R73-L1）：不过滤就把链内未来的任何非 mac 规则（-j RETURN、兜底、
	# 调试规则）也当成「未覆盖流量」减掉 ⇒ 名称分钟静默偏小。两种列印形态都认：`-nvx -L` 把 mac
	# 匹配印成末列 `MAC aa:bb:…`（真机实测，当前 dump 命令就是它）；`-S` 印 `--mac-source aa:bb:…`
	# （当前是**死分支**，仅作兼容保留）。
	# 注意：换 dump 命令不会「静默」失效 —— 改用 `-S` 时 c|/t|/u| 三张表会一起空，W259.1 当场打红。
	# W259.6 另钉「PCDT_ 链规则数 == 未覆盖客户端数」这条不变式。
	# 恒等式（名称分钟口径的唯一依据，与规则无关、不改规则文本）：
	#     PCAD_<key> 中指向 PCDT_<key>_<n> 的跳转计数
	#   == 本条目设备名单（clients）内设备的流量 + 未覆盖设备的流量（即本表 u|）
	# 所以名称分钟取「跳转计数增量 − u| 增量」，**规则一条都不用改**（A8 逐字节不变）。
	# v4/v6 同名 PCDT 链在此自然累加 —— 要的正是两族之和（与 c|/t| 同口径）。
	awk '
		/^Chain / { ch = $2; next }
		$1 ~ /^[0-9]+$/ { s[ch "|" $3] += $2; t[$3] += $2; if (ch ~ /^PCDT_/ && ($0 ~ /--mac-source/ || $0 ~ / MAC /)) u[ch] += $2 }
		END { for (k in s) print "c|" k "|" s[k]; for (k in t) print "t|" k "|" t[k]; for (k in u) print "u|" k "|" u[k] }' "$_dump" > "$_map"
	# Part B：一次 read 写成可 `.` 的赋值文件（整段 while 单次重定向，避免逐行 open）。
	# 零大串拼接、零循环内 ${1#*…} 扫描；`.` / eval 为 ash 内建，不增稳态 fork。
	while IFS= read -r _ln; do
		case "$_ln" in
		c\|*)
			_rest=${_ln#c|}; _a=${_rest%%|*}; _rest=${_rest#*|}
			_tg=${_rest%%|*}; _v=${_rest#*|}
			printf '_dc_%s_%s_%s=%s\n' "$PC_DIAG_GEN" "$_a" "$_tg" "$_v"
			;;
		t\|*)
			_rest=${_ln#t|}; _a=${_rest%%|*}; _v=${_rest#*|}
			printf '_dt_%s_%s=%s\n' "$PC_DIAG_GEN" "$_a" "$_v"
			;;
		u\|*)
			_rest=${_ln#u|}; _a=${_rest%%|*}; _v=${_rest#*|}
			printf '_du_%s_%s=%s\n' "$PC_DIAG_GEN" "$_a" "$_v"
			;;
		esac
	done < "$_map" > "$_map.vars"
	# 空 map 时仍允许 `.`（空文件）
	. "$_map.vars"
	_NL='
'
	# 名称分钟（用户原需求）：挂在「已记录设备」下、按你指定的封锁名称分类的**额度分钟**。
	# 只在本 tick 该条目额度已经 +1 时落账（$STATE_DIR/fired.<key>，由 sample_counters 写下），
	# 同一 tick 只归到流量最大的一个名称（或未归类 0）—— 与额度同一概念，加总不超过额度。
	# 未覆盖设备的流量仍只走 t/c 诊断；没有 fired 就不记名称分钟。
	_hosts="$_NL$(hosts_tsv 2>/dev/null)"
	# M10/S27：探测每 tick 一次且在循环外（旧实现放循环里并每次重置 _DIAG_FULL ⇒ O(keys×file)）。
	# N13：用 if，不用 `fn && VAR=1`（ash 下函数进子 shell，赋值丢失）。
	_DIAG_FULL=0
	if _diag_full; then _DIAG_FULL=1; fi
	_akeys=$(pc_active_keys)
	for _key in $_akeys; do _m=${_key%%_*}; _i=${_key#*_}
		[ "$_m" = "weburl" ] || continue; $ipt -t mangle -n -L "PCAD_$_key" >/dev/null 2>&1 || continue
		# N14：旧 pending 的恢复会消费 fired；必须在恢复之后读当前 tick 是否还有新额度，
		# 否则会把「旧 pending 补写完成」误当成「本 tick 也 fired」，凭空多写 n。
		_fired=0
		_dfail=0
		# N14-tail（round41）：先解决上一 tick 的 pending 日志（见 diag_pend_recover）。
		# 批已提交 ⇒ 只补推进基线；未提交 ⇒ 先重放 ops（补写证据）；重放再失败 ⇒
		# 保留 pending 并跳过本 key（不覆盖、不丢证据、不重复计入）。
		if ! diag_pend_recover "$_key"; then
			PC_DIAG_PENDING_FAIL=1
			printf '%s diag-write-fail\n' "$(date +%s)" >> "$STATE_DIR/incomplete"
			continue
		fi
		[ "$(fired_count "$_key")" -gt 0 ] && _fired=1
		_pend="$STATE_DIR/diag.pend.$_key"
		# 身份分配失败（pcseq 未能落盘）⇒ 本 tick 不建 pending、不写诊断、不消费 fired：
		# 空/旧身份会让新批与上一已消费 seq 相同而被 fired_consume 跳过扣减。
		# 失败可见（incomplete）+ PC_DIAG_PENDING_FAIL 阻止兜底路径重试同一失败，
		# fired 计数原样留作下一 tick 的凭据。
		if ! _pseq=$(diag_next_seq); then
			PC_DIAG_PENDING_FAIL=1
			printf '%s diag-write-fail\n' "$(date +%s)" >> "$STATE_DIR/incomplete"
			continue
		fi
		_bp=$(mktemp "${STATE_DIR}/diag.new.$$.$_i.XXXXXX" 2>/dev/null) || _bp=
		if [ -z "$_bp" ]; then
			PC_DIAG_PENDING_FAIL=1
			printf '%s diag-write-fail\n' "$(date +%s)" >> "$STATE_DIR/incomplete"
			continue
		fi
		_ops="$_bp"; _dfail=0; _explines=2; _ran=0
		{
		_ran=1
		printf '#seq %s\n#own %s\n' "$_pseq" "$_fired" >&3 2>/dev/null || _dfail=1
		_win_nr=0; _win_d=0; _win_tg=; _dns_tg=; _dns_d=0; _sum_all=0
		_evbuf=; _evcbuf=; _has_ops=0
		_n=0; diag_targets "$_m" "$_i" > "$_tf"
		# D1-v2：.map 每 key 只读一次（不进 per-target 循环），拼成 `|target<TAB>nr|…` 供查。
		# 缺 .map（老 shell / 没跑过 refresh_ips）⇒ 空串 ⇒ 所有目标归 nr=0（未归类，D7 回退）。
		_req="|"
		# R70-L1（round71）：.map 是本地文件、可能由旧版本 shell 写出，第一列带 `|` 的行
		# 会污染 `_req` 分隔（`|q|x.com\t1` 使查询 `x.com` 命中 `|x.com\t1|`）⇒ 读入时丢掉。
		[ -f "$IPDIR/weburl_$_i.map" ] && while IFS= read -r _ln; do
			case "${_ln%%"$TAB"*}" in *"|"*) continue ;; esac
			_req="$_req$_ln|"
		done < "$IPDIR/weburl_$_i.map"
		while read -r _tg; do [ -n "$_tg" ] || continue
			_n=$((_n + 1))
			# R70-L1（round71）：纵深防御 —— 目标串若含 `|` 或 TAB，拼进 _req 会伪造表项，
			# 直接不记账。放在 _n 自增之后：链序号必须与 _diag_emit_rules 的枚举顺序对齐。
			case "$_tg" in *"|"*|*"$TAB"*) continue ;; esac
			# 目标侧查 `c|` 表（键带链名，A83-1b）；变量表 $O(1)$，未命中按 0。
			_vn="_dc_${PC_DIAG_GEN}_PCAD_${_key}_PCDT_${_key}_$_n"
			eval "_v=\${$_vn-}"; case "$_v" in ''|*[!0-9]*) _v=0 ;; esac
			_bf="$STATE_DIR/dbase.${_key}.t$_n"
			# A83-3：基线纯 shell（取代 $(diag_delta …)）；缺失/非法按 0；回零按 _v 计；无论是否命中都写回。
			_b=0; [ -f "$_bf" ] && IFS= read -r _b < "$_bf" 2>/dev/null; case "$_b" in ''|*[!0-9]*) _b=0 ;; esac
			if [ "$_v" -ge "$_b" ]; then _d=$((_v - _b)); else _d=$_v; fi
			# R73-M3：留一份**扣减前**的原始增量（整条目命中该目标）。`t` 行（诊断面板「命中过的
			# 目标」）必须继续按它记，否则 t 行语义会变成「仅覆盖设备命中」——未覆盖设备独占流量时
			# 该列印 `-` 而同行「今日分钟」有值，与面板脚注自相矛盾。名称分钟（n 行）才用扣减后的 _d。
			_d_all=$_d
			# round73（口径变更）：名称分钟**只算本条目设备名单内的设备**。
			# 上面 _d_all 是「全部设备」的增量，这里减掉未覆盖设备的增量（u| 表：PCDT_ 链内
			# -m mac 规则的字节和）。未覆盖设备的命中只留在「N 台未覆盖设备命中」
			# 提醒（d 行）里，不再串进名称分钟。
			# 条目设备名单为空、或名单已覆盖全部在线设备 ⇒ diag_clients 返空 ⇒ 该条目不装
			# 诊断链（PCAD_/PCDT_ 一条都没有）⇒ 本循环不会跑到；即名称分钟只在该条目存在
			# 「未覆盖设备」时才产生，空名单条目名称分钟恒 0（页面显示「-」）。
			_vn="_du_${PC_DIAG_GEN}_PCDT_${_key}_$_n"
			eval "_ex=\${$_vn-}"; case "$_ex" in ''|*[!0-9]*) _ex=0 ;; esac
			_buf="$STATE_DIR/dbase.${_key}.u$_n"
			if [ -f "$_buf" ]; then
				_exb=0; IFS= read -r _exb < "$_buf" 2>/dev/null
				case "$_exb" in ''|*[!0-9]*) _exb=0 ;; esac
				# 计数器回绕/重建（_ex < 基线）时按 _ex 全量计，不臆造负数。
				if [ "$_ex" -ge "$_exb" ]; then _d_unc=$((_ex - _exb)); else _d_unc=$_ex; fi
			else
				# 升级后第一次：只建基线、本 tick 不扣 —— 宁可贵一分钟，也不倒扣出负数。
				_d_unc=0
			fi
			if printf '%s\t%s\n%s\t%s\n' "$_bf" "$_v" "$_buf" "$_ex" >&3 2>/dev/null; then _explines=$((_explines + 2)); else _dfail=1; fi
			_d=$((_d - _d_unc)); [ "$_d" -lt 0 ] && _d=0
			# B2/GV01：目标证据集合只用同一次采样的直接命中量（_d_all），不设逐目标硬闸；
			# 条目级 fired 或合计达到阈值时，集合内全部正命中目标都记 t（诊断面板「命中过的目标」）。
			# N5：v（名称目标证据）必须与名称分钟同口径 —— 只认扣掉未覆盖设备后的覆盖流量
			# （_d>0）；否则未覆盖设备独占的目标也会产出 v 行，违反「名称分钟只算名单内设备」。
			_sum_all=$((_sum_all + _d_all))
			_nr=0; _rest=${_req#*"|$_tg$TAB"}; [ "$_rest" = "$_req" ] || _nr=${_rest%%"|"*}
			case "$_nr" in ''|*[!0-9]*) _nr=0 ;; esac
			[ "$_d_all" -gt 0 ] && _evbuf="$_evbuf$_nr$TAB$_tg$_NL"
			[ "$_fired" = 1 ] && [ "$_d" -gt 0 ] && _evcbuf="$_evcbuf$_nr$TAB$_tg$_NL"
			if [ "$_fired" = 1 ] && [ "$_d" -gt 0 ]; then
				[ "$_d" -gt "$_win_d" ] && { _win_d=$_d; _win_nr=$_nr; _win_tg=$_tg; }
				# DNS 归属只认 IP/CIDR 目标（明文串不是应答 IP）；覆盖设备流量最大者供 dns_unique_nr。
				case "$_tg" in
				[0-9]*.[0-9]*.[0-9]*.[0-9]*/*|[0-9]*.[0-9]*.[0-9]*.[0-9]*|*:*/*|*:*)
					[ "$_d" -gt "$_dns_d" ] && { _dns_d=$_d; _dns_tg=$_tg; }
					;;
				esac
			fi
		done < "$_tf"
		# 旧诊断契约：无 fired 时合计过阈仍记 t（诊断面板口径）；有 fired 时 t/v 共用完整命中集合。
		# N14/S26：t/n/v 全部追加进同一份 ops，再交 diag_bump_batch 一次原子重写（唯一临时名 +
		# 单次 mv）。任一步失败整批回滚 ⇒ 保留旧基线+fired，下一 tick 重试同 delta 不会双计；
		# 客户端的 c 行各自原子写并按项推进自己的基线，与 t/n/v 批次互不牵连。
		if [ "$_fired" = 1 ] || [ "$_sum_all" -ge "$_thr" ]; then
			[ -n "$_evbuf" ] && _has_ops=1
			_erest="$_evbuf"
			while [ -n "$_erest" ]; do
				case "$_erest" in
				*"$_NL"*) _eline=${_erest%%"$_NL"*}; _erest=${_erest#*"$_NL"} ;;
				*) _eline=$_erest; _erest= ;;
				esac
				[ -n "$_eline" ] || continue
				_tg=${_eline#*"$TAB"}
				printf 't\t%s\t%s\n' "$_key" "$_tg" >> "$_ops" 2>/dev/null || _dfail=1
				_explines=$((_explines + 1))
			done
		fi
		# 额度本 tick 已记 1 分钟 ⇒ 归到赢家名称。ADR-1（已修订）：DNS 唯一归属优先；
		# **冲突回退结构性映射（.map 赢家）**，不再强制 nr=0；无 DNS 证据同样回退 .map 赢家。
		# 只有 .map 也没有归属（赢家 nr=0）时才计未归类。
		if [ "$_fired" = 1 ]; then
			_has_ops=1
			_dns_st=
			[ -n "$_dns_tg" ] && _dns_st=$(dns_attr_nr "$_key" "$_dns_tg")
			case "$_dns_st" in
			unique:*) _win_nr=${_dns_st#unique:}; _win_tg=$_dns_tg ;;
			*) ;;
			esac
			if [ -n "$_win_tg" ]; then
				printf 'n\t%s\t%s\t%s\n' "$_key" "$_win_nr" "$_win_tg" >> "$_ops" 2>/dev/null || _dfail=1
			else
				printf 'n\t%s\t%s\n' "$_key" "$_win_nr" >> "$_ops" 2>/dev/null || _dfail=1
			fi
			_explines=$((_explines + 1))
			# M11：赢家目标的 v 行与 n 行用同一名称行号（DNS 唯一归属覆盖时也不分裂）；
			# B2：其余每个实际正命中目标各带自己的 .map 行号作为证据（无逐目标硬闸）。
			_vrest="$_evcbuf"
			while [ -n "$_vrest" ]; do
				case "$_vrest" in
				*"$_NL"*) _vline=${_vrest%%"$_NL"*}; _vrest=${_vrest#*"$_NL"} ;;
				*) _vline=$_vrest; _vrest= ;;
				esac
				[ -n "$_vline" ] || continue
				_vn=${_vline%%"$TAB"*}; _tg=${_vline#*"$TAB"}
				[ "$_tg" = "$_win_tg" ] && _vn="$_win_nr"
				printf 'v\t%s\t%s\t%s\n' "$_key" "$_vn" "$_tg" >> "$_ops" 2>/dev/null || _dfail=1
				_explines=$((_explines + 1))
			done
		fi
		_n=0; _now=; _nm=; for _mac in $(diag_clients "$_m" "$_i"); do _n=$((_n + 1))
			_vn="_dt_${PC_DIAG_GEN}_PCDC_${_key}_$_n"
			eval "_v=\${$_vn-}"; case "$_v" in ''|*[!0-9]*) _v=0 ;; esac
			_bf="$STATE_DIR/dbase.${_key}.c$_n"
			_b=0; [ -f "$_bf" ] && IFS= read -r _b < "$_bf" 2>/dev/null; case "$_b" in ''|*[!0-9]*) _b=0 ;; esac
			if [ "$_v" -ge "$_b" ]; then _d=$((_v - _b)); else _d=$_v; fi
			if [ "$_d" -gt 0 ] && [ "$_d" -ge "$_thr" ]; then
				# A83-4：客户端 _ip/_hn 由同一份 _hosts 纯 shell 查（取代每客户端 2 次 printf|awk）。
				_r=${_hosts#*"$_NL""host $_mac "}; [ "$_r" = "$_hosts" ] && _r=""; _r=${_r%%"$_NL"*}; _ip=${_r%% *}; _hn=${_r#* }; _hn=${_hn%% *}
				# N14：c 行并入同一批原子重写；now/展示名每个 key 只取一次，写入失败⇒整批失败、基线不推进。
				[ -n "$_now" ] || _now=$(date +%H:%M:%S); [ -n "$_nm" ] || _nm=$(entry_disp_name "$_key")
				if printf 'c\t%s\t%s\t%s\t%s\t%s\t%s\n' "$_key" "$_mac" "$_ip" "$_hn" "$_now" "$_nm" >> "$_ops" 2>/dev/null; then
					_has_ops=1
					if printf '%s\t%s\n' "$_bf" "$_v" >&3 2>/dev/null; then _explines=$((_explines + 2)); else _dfail=1; fi
				else
					_dfail=1
				fi
			else
				if printf '%s\t%s\n' "$_bf" "$_v" >&3 2>/dev/null; then _explines=$((_explines + 1)); else _dfail=1; fi
			fi
		done
		} 3>> "$_bp" 2>/dev/null
		[ "$_ran" = 1 ] || _dfail=1
		# N14：t/n/v/c 全部收集完；pending 日志（seq + 基线候选 + ops）先原子落盘，
		# 再交 diag_bump_batch 一次原子重写，并在同一批里写入提交标记 `b key seq`。
		if [ "$_dfail" = 0 ] && _diag_pend_verify "$_bp" "$_pseq" "$_fired" "$_explines" "$_key" && [ ! -e "$_pend" ] && mv -f "$_bp" "$_pend" 2>/dev/null; then
			if [ "$_has_ops" = 1 ]; then
				if diag_bump_batch "$_pend" "$_key" "$_pseq"; then
					# 标记已在 ⇒ 同一个恢复路径收尾：推进基线 + 删 pending + 消费 fired。
					diag_pend_recover "$_key" >/dev/null 2>&1 || { PC_DIAG_PENDING_FAIL=1; printf '%s diag-write-fail\n' "$(date +%s)" >> "$STATE_DIR/incomplete"; }
				else
					PC_DIAG_PENDING_FAIL=1
					printf '%s diag-write-fail\n' "$(date +%s)" >> "$STATE_DIR/incomplete"
				fi
			else
				# 零 ops tick：只推进基线，绝不创建当日 diag（W101/W151 zero）。
				diag_pend_recover "$_key" >/dev/null 2>&1 || { PC_DIAG_PENDING_FAIL=1; printf '%s diag-write-fail\n' "$(date +%s)" >> "$STATE_DIR/incomplete"; }
			fi
		else
			PC_DIAG_PENDING_FAIL=1
			printf '%s diag-write-fail\n' "$(date +%s)" >> "$STATE_DIR/incomplete"
		fi
		rm -f "$_bp" "$_ops"
	done
	# Part B：清理 dump / 目标表 / map / 变量赋值文件
	rm -f "$_dump" "$_tf" "$_map" "$_map.vars"
	# 条目被删/禁用后清掉它的诊断基线（与 base.* 同思路）
	# A110（design §11.25.2 / F-1）：`pc_active_keys` 提到循环外 —— 原先每个 dbase.* 各起
	# 1 个 `pc_active_keys` 子 shell + 1 个 `grep -qx` ⇒ N 个文件 = 2N fork。真机 49 个文件
	# 实测 ~3160ms（test-report §15）；提出去 + 纯 shell 整行匹配后 ≈ 240ms，且整循环只
	# 剩 1 次 fork（pc_active_keys 本身）≤ 2。用 $_NL 包边做整行匹配（非子串），避免
	# `weburl_1` 误命中 `weburl_10`。
	_pak="$_NL$_akeys$_NL"
	_dead=
	for _bf in "$STATE_DIR"/dbase.*; do
		[ -e "$_bf" ] || continue
		_k=${_bf##*/dbase.}
		_k=${_k%%.*}
		case "$_pak" in *"$_NL$_k$_NL"*) ;; *) _dead="$_dead ${_bf##*/}" ;; esac
	done
	# 一次性删（子 shell 里 cd 到 $STATE_DIR 用相对名）：`rm` 逐文件也是 fork，不清账的话
	# 「整循环 ≤2 fork」就不成立 —— 100 个残留会变成 100 次 rm（实测 90 个差值 ≈154ms）。
	# dbase.<键> 的名字由 pc_active_keys 的 `模块_下标` 构成，不含空格，故可直接展开。
	# 同样清掉已删/禁用 key 的 pending 日志（同一个 rm 批，不多 fork）。
	for _pf in "$STATE_DIR"/diag.pend.*; do
		[ -e "$_pf" ] || continue
		_k=${_pf##*/diag.pend.}
		case "$_pak" in *"$_NL$_k$_NL"*) ;; *) _dead="$_dead ${_pf##*/}" ;; esac
	done
	[ -n "$_dead" ] && ( cd "$STATE_DIR" && rm -f $_dead )
	return 0
}
