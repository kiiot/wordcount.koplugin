--- rs_unit.lua
--- 「阅读足迹」四视图的统计单位：时长 / 字数。
---
--- 为什么需要它：KOReader 的统计库（statistics.sqlite3）只记「哪一页、停了多久」，
--- 从来没有「字」这一列。要把时长换成字数，只有两条路：
---   ① 时长 × 平均阅读速度 —— 同一本书读快读慢会得出不同字数，等于没算书；
---   ② 页数 × 每页字数     —— 与速度无关，本文采用。
---
--- ② 的推导：page_stat 的每一行代表「某本书的某一页被读过（或被展开成多页）」，
--- 所以对该行贡献「这本书的每页字数」即可：
---     字数 = Σ 每行 wpp(id_book)      其中 wpp = 全书字数 ÷ 全书页数
--- 这也是为什么改造成本这么低：所有原来的 sum(duration) 只要换成
--- sum(coalesce(w.wpp, 兜底)) 并 LEFT JOIN 一张临时表，语义就从「秒」变成「字」，
--- 视图层的排版、分组、排序全都不用动。
---
--- 每页字数从哪来：
---   · 字数：本插件（wordcount）的全书字数缓存，按**当前字数口径**取值
---     （只算文字 / 含标点 / 严格字符数，且跟随「按来源设定口径」的规则）
---   · 页数：统计库 book.pages（page_stat 的 page 就是这个尺度）
---   · 对应关系：书档 sidecar 里的 partial_md5_checksum ↔ book.md5
---   对不上的书（没统计过字数 / 没有 sidecar）退回全局加权平均，不显示 0。

local logger = require("logger")

local M = {}

-- 单位模式：time = 时长（默认，与原插件一致） / words = 字数
local MODE_KEY = "word_count_stats_unit"
-- 本插件的全书字数缓存（main.lua 写入，键 = 书籍路径）
local CACHE_KEY = "word_count_cache_v1"

local _mode
local _index          -- { by_book = { [id_book] = wpp }, avg = n, hits = n }
local _index_at = 0
local INDEX_TTL = 600 -- 秒；同一会话内不反复读几十个 sidecar（e-ink 上很贵）

local function settings()
    return G_reader_settings
end

-- ===================== 单位模式 =====================

function M.mode()
    if _mode == nil then
        local saved = settings() and settings():readSetting(MODE_KEY)
        _mode = (saved == "words") and "words" or "time"
    end
    return _mode
end

function M.isWords()
    return M.mode() == "words"
end

function M.setMode(value)
    _mode = (value == "words") and "words" or "time"
    if settings() then
        settings():saveSetting(MODE_KEY, _mode)
        settings():flush()
    end
    M.invalidate()
    return _mode
end

-- 重新统计了字数、改了口径、切了来源规则 —— 索引必须作废
function M.invalidate()
    _index = nil
    _index_at = 0
end

-- ===================== 口径与取值 =====================

--- 这本书按哪个口径取字数。
--- 与主插件保持一致：来源规则优先（开了才生效），否则全局「字数口径」。
local function modeFor(path)
    local ok, SourcePolicy = pcall(require, "source_policy")
    if ok and type(SourcePolicy) == "table" and type(SourcePolicy.modeFor) == "function" then
        local ok_call, m = pcall(SourcePolicy.modeFor, path)
        if ok_call and m then return m end
    end
    local g = settings() and settings():readSetting("word_count_count_mode")
    if g == "punct" or g == "chars" or g == "plain" then return g end
    return "plain"
end

local function fieldFor(mode)
    if mode == "chars" then return "count_char" end
    if mode == "punct" then return "count_punct" end
    return "count"
end

--- 从一条缓存里按口径取字数。该口径没有这个数时返回 nil（不拿别的口径冒充）。
local function countOf(entry, path)
    if type(entry) ~= "table" then return nil end
    local mode = modeFor(path)
    local v = tonumber(entry[fieldFor(mode)])
    if v and v > 0 then return v end
    -- 老缓存缺 chars / punct 时不让整本书掉出去：退到已有的更保守值，
    -- 但记住这是「近似」（不写回缓存，只影响展示）。
    if mode == "chars" then
        v = tonumber(entry.count_punct) or tonumber(entry.count)
        if v and v > 0 then return v end
    elseif mode == "punct" then
        v = tonumber(entry.count)
        if v and v > 0 then return v end
    end
    return nil
end

-- ===================== md5 与每页字数 =====================

local _md5_cache = {}

--- 书档里的 partial_md5_checksum —— 统计库 book.md5 存的就是它。
local function md5Of(path)
    if _md5_cache[path] ~= nil then
        return _md5_cache[path] or nil
    end
    _md5_cache[path] = false
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if not ok_ds or not DocSettings then return nil end
    local ok = pcall(function()
        if type(DocSettings.hasSidecarFile) == "function" then
            local has = DocSettings:hasSidecarFile(path)
            if not has then return end
        end
        local ds = DocSettings:open(path)
        if not ds then return end
        local md5 = ds:readSetting("partial_md5_checksum")
        if type(md5) == "string" and md5 ~= "" then
            _md5_cache[path] = md5
        end
    end)
    if not ok then _md5_cache[path] = false end
    return _md5_cache[path] or nil
end

--- md5 → 全书字数（只为统计库里有记录的书准备，避免全库现算 md5）
local function countsByMd5(needed)
    local cache = settings() and settings():readSetting(CACHE_KEY)
    local out = {}
    if type(cache) ~= "table" then return out end
    for path, entry in pairs(cache) do
        local md5 = md5Of(path)
        if md5 and (needed == nil or needed[md5]) then
            local n = countOf(entry, path)
            if n then
                -- 同一 md5 多条路径（换了文件名的副本）取最大的，避免 0 覆盖有效值
                if not out[md5] or n > out[md5] then out[md5] = n end
            end
        end
    end
    return out
end

--- 在连接上建好「id_book → 每页字数」临时表。
--- @param conn 已打开的统计库连接
--- @return boolean 是否成功（失败也不算错，视图会退回兜底值）
function M.prepare(conn)
    if not conn or not M.isWords() then return false end
    if _index and (os.time() - _index_at) < INDEX_TTL then
        return M._pushTemp(conn, _index)
    end

    -- 1) 先把统计库里出现的书列出来（只需要 md5 与页数）
    local rows = {}
    local ok = pcall(function()
        local res = conn:exec("SELECT id, md5, pages FROM book")
        if type(res) ~= "table" or type(res[1]) ~= "table" then return end
        for i = 1, #res[1] do
            rows[#rows + 1] = {
                id    = tonumber(res[1][i]),
                md5   = res[2] and res[2][i],
                pages = tonumber(res[3] and res[3][i]),
            }
        end
    end)
    if not ok then
        logger.warn("WordCount: rs_unit 读 book 表失败")
        return false
    end

    -- 2) 只对这些 md5 去取字数（避免为整个书库现读 sidecar）
    local needed = {}
    for _i, r in ipairs(rows) do
        if type(r.md5) == "string" and r.md5 ~= "" then needed[r.md5] = true end
    end
    local counts = countsByMd5(needed)

    -- 3) wpp = 字数 / 页数；同时累计加权平均作为兜底
    local by_book = {}
    local sum_words, sum_pages, hits = 0, 0, 0
    for _i, r in ipairs(rows) do
        if r.id and r.pages and r.pages > 0 then
            local words = r.md5 and counts[r.md5] or nil
            if words then
                by_book[r.id] = words / r.pages
                sum_words = sum_words + words
                sum_pages = sum_pages + r.pages
                hits = hits + 1
            end
        end
    end

    -- 兜底：没有任何一本对上时，按「一页 1000 字」估 —— 中文 6 寸屏的常见量级。
    -- 有数据时用加权平均，比 median 更稳（大书不会被小书拉偏）。
    local avg = 1000
    if sum_pages > 0 and sum_words > 0 then
        avg = sum_words / sum_pages
    end

    _index = { by_book = by_book, avg = avg, hits = hits, total = #rows }
    _index_at = os.time()
    logger.info("WordCount: rs_unit 每页字数索引 md5匹配=" .. hits .. "/" .. #rows
        .. " 平均wpp=" .. string.format("%.1f", avg))
    return M._pushTemp(conn, _index)
end

--- 把索引灌进 TEMP 表（同一连接内可反复调用，先清空）
function M._pushTemp(conn, index)
    if not conn or not index then return false end
    local ok = pcall(function()
        conn:exec("DROP TABLE IF EXISTS temp.wc_wpp")
        conn:exec("CREATE TEMP TABLE wc_wpp (id_book INTEGER PRIMARY KEY, wpp REAL)")
        local parts = {}
        for id, wpp in pairs(index.by_book) do
            parts[#parts + 1] = string.format("(%d,%.4f)", id, wpp)
        end
        -- 分批插入，避免单条 SQL 过长（书多时）
        local i = 1
        while i <= #parts do
            local chunk = {}
            for j = i, math.min(i + 199, #parts) do chunk[#chunk + 1] = parts[j] end
            conn:exec("INSERT INTO wc_wpp(id_book, wpp) VALUES " .. table.concat(chunk, ","))
            i = i + 200
        end
    end)
    if not ok then
        logger.warn("WordCount: rs_unit 写临时表失败")
        return false
    end
    return true
end

--- SQL 里「一行折算成多少字」的表达式（LEFT JOIN wc_wpp w ON w.id_book = ... 之后可用）
--- @param alias page_stat 在 SQL 里的写法，例如 "page_stat" 或 "ps"
function M.expr(alias)
    alias = alias or "page_stat"
    if not M.isWords() then
        return alias .. ".duration"
    end
    local avg = (_index and _index.avg) or 1000
    return string.format("coalesce(w.wpp,%.4f)", avg)
end

--- 需要拼进 FROM 的 JOIN 片段
function M.join(alias)
    alias = alias or "page_stat"
    if not M.isWords() then return "" end
    return " LEFT JOIN wc_wpp w ON w.id_book = " .. alias .. ".id_book"
end

-- ===================== 格式化 =====================

local function groupDigits(n)
    local s = tostring(math.floor(n))
    local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    out = out:gsub("^,", "")
    return out
end

--- 字数：跟随主插件的显示习惯 —— 1 万以上用「万」，1 亿以上用「亿」。
function M.fmtWords(v)
    v = tonumber(v) or 0
    if v <= 0 then return "0 字" end
    if v >= 100000000 then
        return string.format("%.2f 亿字", v / 100000000)
    end
    if v >= 10000 then
        local s = string.format("%.1f", v / 10000)
        s = s:gsub("%.0$", "")
        return s .. " 万字"
    end
    return groupDigits(v) .. " 字"
end

--- 时长：沿用原插件的「x小时y分钟」写法（全站统一）
function M.fmtTime(sec)
    sec = tonumber(sec) or 0
    if sec <= 0 then return "0分钟" end
    if sec < 60 then return "<1分钟" end
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    if h > 0 then
        if m > 0 then return h .. "小时" .. m .. "分钟" end
        return h .. "小时"
    end
    if m <= 0 then return "<1分钟" end
    return m .. "分钟"
end

--- 当前单位下的标准写法（视图里所有「数值 → 文字」都走这里）
function M.fmt(v)
    if M.isWords() then return M.fmtWords(v) end
    return M.fmtTime(v)
end

--- 紧凑写法（日历格子、柱状图刻度这种位置）
function M.fmtShort(v)
    v = tonumber(v) or 0
    if M.isWords() then
        if v <= 0 then return "0" end
        if v >= 10000 then
            local s = string.format("%.1f", v / 10000)
            return s:gsub("%.0$", "") .. "万"
        end
        return tostring(math.floor(v))
    end
    v = v or 0
    if v <= 0 then return "0" end
    if v < 60 then return "<1m" end
    local h = math.floor(v / 3600)
    local m = math.floor((v % 3600) / 60)
    if h > 0 then
        if m == 0 then return h .. "h" end
        return h .. "h" .. m .. "m"
    end
    return m .. "m"
end

--- 单位名（"时长" / "字数"）
function M.unitName()
    return M.isWords() and "字数" or "时长"
end

--- 把「分钟」阈值换算成当前单位的阈值（日历四档颜色等写死的刻度用）
function M.fromMinutes(min)
    min = tonumber(min) or 0
    if M.isWords() then
        -- 每分钟读多少字：由「全局平均每页字数 × 每分钟页数」推不出，
        -- 这里用一个不含依赖的近似 —— 中文小说 300 字/分钟是保守值。
        -- 注意：只影响颜色分级，不影响任何显示出来的数字。
        return min * 300
    end
    return min * 60
end

--- 调试用：当前索引匹配情况
function M.describeIndex()
    if not _index then return "未建立" end
    return string.format("匹配 %d/%d 本，平均 %.1f 字/页",
        _index.hits, _index.total, _index.avg)
end

-- ⚠ 必须自注册：main.lua 用 dofile 加载本模块（插件目录不一定在 package.path 里），
-- 而四个视图用 require("rs_unit") 取。若不注册，会各自拿到**两份实例**——
-- 菜单里切了单位，视图里的 _mode 还是旧的，表现为「切了没反应」。
package.loaded["rs_unit"] = M

return M
