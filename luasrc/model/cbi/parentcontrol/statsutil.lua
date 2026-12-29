-- statsdata.lua 的内部辅助拆分（N17）：日期/服务名纯函数，独立可测。
local M = {}

function M.prev_day(ymd)
	local y, m, d = ymd:match("^(%d%d%d%d)(%d%d)(%d%d)$")
	if not y then return nil end
	local t = os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 12 })
	if not t then return nil end
	return os.date("%Y%m%d", t - 86400)
end

function M.weekday_cn(ymd)
	local y, m, d = ymd:match("^(%d%d%d%d)(%d%d)(%d%d)$")
	if not y then return "" end
	local t = os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 12 })
	local w = tonumber(os.date("%w", t))
	local cn = { "周日", "周一", "周二", "周三", "周四", "周五", "周六" }
	return cn[w + 1] or ""
end

function M.date_iso(ymd)
	if not ymd then return "" end
	return (ymd:gsub("^(%d%d%d%d)(%d%d)(%d%d)$", "%1-%2-%3"))
end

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
	-- `-` 是 ptrmap「阴性/没查到」占位，不是域名。
	if p ~= "" and p ~= "-" then
		local lab = {}
		for seg in p:gmatch("[^.]+") do lab[#lab + 1] = seg end
		local n = #lab
		if n >= 3 then
			local two = lab[n - 1] .. "." .. lab[n]
			if SLD2[two] then return lab[n - 2] .. "." .. two end
			return two
		end
		return p
	end
	return nil
end

return M
