-- ELRS CRSF device info and settings reader – chunk module (class)
-- Usage: local ElrsSettings = loadScript(...); local inst = ElrsSettings(log); inst.poll(); inst.getModuleInfo()
-- v=3

local m_log = ...
local M = {}

-- ============================================================================
-- CRSF constants
-- ============================================================================
local CRSF_PING        = 0x28
local CRSF_DEV_INFO    = 0x29
local CRSF_PARAM_ENTRY = 0x2B
local CRSF_PARAM_READ  = 0x2C
local CRSF_PARAM_WRITE = 0x2D
local CRSF_ELRS_STATUS = 0x2E

local ADDR_BROADCAST = 0x00
local ADDR_RADIO_TX  = 0xEA
local ADDR_CRSF_TX   = 0xEE
local ADDR_ELRS_LUA  = 0xEF
local ELRS_SERIAL_ID = 0x454C5253

-- Field types
local TYPE_UINT8    = 0
local TYPE_INT8     = 1
local TYPE_UINT16   = 2
local TYPE_INT16    = 3
local TYPE_FLOAT    = 8
local TYPE_TEXT_SEL = 9
local TYPE_STRING   = 10
local TYPE_FOLDER   = 11
local TYPE_INFO     = 12
local TYPE_COMMAND  = 13

-- ============================================================================
-- State
-- ============================================================================
local deviceId     = ADDR_CRSF_TX
local handsetId    = ADDR_ELRS_LUA
local fieldCount   = 0
local curField     = 1
local curChunk     = 0
local accumulated  = nil
local pingTimeout  = 0
local fieldTimeout = 0
local linkTimeout  = 0
local state        = "PING"
local uiDirty      = false

-- Collected display data
local deviceName = "pinging..."
local fields     = {}   -- array of { name=str, value=str }
local lostPkt    = nil
local rcvdPkt    = nil
local elrsFlags  = 0
local flagsInfo  = ""

-- Module version info (populated on first CRSF_DEV_INFO with ELRS serial)
local vMaj = nil
local vMin = nil
local vRev = nil
local vStr = "pinging..."

-- ============================================================================
-- Parsing helpers (private)
-- ============================================================================
local function readStr(data, off)
    local parts = {}
    while data[off] and data[off] ~= 0 do
        parts[#parts + 1] = string.char(data[off])
        off = off + 1
    end
    return table.concat(parts), off + 1
end

local function readU16be(data, off)
    return (data[off] or 0) * 256 + (data[off + 1] or 0)
end

local function readI32be(data, off)
    local v = ((data[off]   or 0) * 16777216) +
                ((data[off+1] or 0) * 65536)    +
                ((data[off+2] or 0) * 256)      +
                (data[off+3] or 0)
    return v >= 2147483648 and (v - 4294967296) or v
end

-- Parse one field record starting at byte `off` in `data`.
-- Layout: [parent:1][type|hidden:1][name\0][...type-specific data...]
-- Returns: name (string), valueStr (string|nil), ftype (number)
local function parseField(data, off)
    local ftype = bit32.band(data[off + 1], 0x7f)
    local name, noff = readStr(data, off + 2)
    local valueStr

    if ftype == TYPE_TEXT_SEL then
        local optStr, voff = readStr(data, noff)
        local idx = data[voff] or 0
        local i = 0
        for part in string.gmatch(optStr .. ";", "([^;]*);") do
            if i == idx then valueStr = part; break end
            i = i + 1
        end

    elseif ftype == TYPE_STRING or ftype == TYPE_INFO then
        valueStr = (readStr(data, noff))

    elseif ftype == TYPE_UINT8 then
        valueStr = tostring(data[noff] or 0)

    elseif ftype == TYPE_INT8 then
        local v = data[noff] or 0
        valueStr = tostring(v > 127 and (v - 256) or v)

    elseif ftype == TYPE_UINT16 then
        valueStr = tostring(readU16be(data, noff))

    elseif ftype == TYPE_INT16 then
        local v = readU16be(data, noff)
        valueStr = tostring(v > 32767 and (v - 65536) or v)

    elseif ftype == TYPE_FLOAT then
        -- value: 4-byte signed big-endian at noff
        -- prec:  1 byte at noff+16 (decimal places, 0-3)
        local v    = readI32be(data, noff)
        local prec = math.min(data[noff + 16] or 0, 3)
        valueStr   = string.format("%." .. prec .. "f", v / (10 ^ prec))

    elseif ftype == TYPE_COMMAND then
        -- status(1), timeout(1), info-string\0
        local info = (readStr(data, noff + 2))
        valueStr = "[cmd]" .. (info ~= "" and (" " .. info) or "")

    elseif ftype == TYPE_FOLDER then
        valueStr = "[folder]"
    end

    return name, valueStr, ftype
end

-- ============================================================================
-- CRSF communication (private)
-- ============================================================================
local function pollCrsf()
    local now = getTime()
    local cmd, data

    repeat
        cmd, data = crossfireTelemetryPop()

        if cmd == CRSF_DEV_INFO then
            if data[2] == deviceId then
                local dname, off = readStr(data, 3)
                local serial = 0
                for i = 0, 3 do serial = serial * 256 + (data[off + i] or 0) end
                if serial == ELRS_SERIAL_ID then
                    deviceName = dname
                    -- Packet layout after name\0:
                    --   serial[4]  hw_ver[4]  sw_ver[4]  param_count[1]  param_ver[1]
                    -- sw_ver bytes: [off+8]=ignored  [off+9]=major  [off+10]=minor  [off+11]=rev
                    vMaj = data[off + 9]
                    vMin = data[off + 10]
                    vRev = data[off + 11]
                    vStr = string.format("%s (%d.%d.%d)", deviceName, vMaj, vMin, vRev)
                    fieldCount   = data[off + 12] or 0
                    fields       = {}
                    curField, curChunk, accumulated = 1, 0, nil
                    fieldTimeout = 0
                    state   = "READ"
                    uiDirty = true
                    if m_log then m_log.info("elrs_settings: device=%s ver=%s", deviceName, vStr) end
                end
            end

        elseif cmd == CRSF_PARAM_ENTRY and state == "READ" then
            if data[2] == deviceId and data[3] == curField then
                local chunksRemain = data[4]
                if chunksRemain > 0 or curChunk > 0 then
                    accumulated = accumulated or {}
                    for i = 5, #data do accumulated[#accumulated + 1] = data[i] end
                end
                if chunksRemain > 0 then
                    curChunk     = curChunk + 1
                    fieldTimeout = 0
                else
                    local src  = (curChunk > 0) and accumulated or data
                    local base = (curChunk > 0) and 1 or 5
                    local name, val = parseField(src, base)
                    fields[#fields + 1] = { name = name, value = val }
                    curField = curField + 1
                    curChunk, accumulated = 0, nil
                    fieldTimeout = 0
                    if curField > fieldCount then
                        state   = "DONE"
                        uiDirty = true
                    end
                end
            end

        elseif cmd == CRSF_ELRS_STATUS then
            if data[2] == deviceId then
                lostPkt   = data[3] or 0
                rcvdPkt   = (data[4] or 0) * 256 + (data[5] or 0)
                elrsFlags = data[6] or 0
                flagsInfo = (readStr(data, 7))
            end
        end
    until cmd == nil

    -- Ping broadcast until a device responds
    if state == "PING" and now > pingTimeout then
        crossfireTelemetryPush(CRSF_PING, { ADDR_BROADCAST, ADDR_RADIO_TX })
        pingTimeout = now + 100  -- retry every 1 s
    end

    -- Request the next field chunk
    if state == "READ" and now > fieldTimeout then
        crossfireTelemetryPush(CRSF_PARAM_READ, { deviceId, handsetId, curField, curChunk })
        fieldTimeout = now + 50  -- 0.5 s response timeout for TX module
    end

    -- Null-write to ELRS TX to trigger ELRS_STATUS (0x2E) responses
    if (state == "READ" or state == "DONE") and now > linkTimeout then
        crossfireTelemetryPush(CRSF_PARAM_WRITE, { deviceId, handsetId, 0x0, 0x0 })
        linkTimeout = now + 100  -- every 1 s
    end
end

-- ============================================================================
-- Public API
-- ============================================================================

-- Drive CRSF communication; call once per refresh/background cycle
function M.poll()
    pollCrsf()
end

-- "PING" | "READ" | "DONE"
function M.getState()
    return state
end

-- Returns { is_filled, name, vMaj, vMin, vRev, vStr }
-- is_filled = true once the ELRS device info packet was received and parsed
function M.getModuleInfo()
    return {
        is_filled = (vMaj ~= nil),
        name      = deviceName,
        vMaj      = vMaj,
        vMin      = vMin,
        vRev      = vRev,
        vStr      = vStr,
    }
end

function M.getDeviceName()
    return deviceName
end

-- Array of { name=str, value=str } parameter entries (available after state=="DONE")
function M.getFields()
    return fields
end

function M.getFieldCount()
    return fieldCount
end

-- Returns { lostPkt, rcvdPkt, elrsFlags, flagsInfo }
function M.getLinkStatus()
    return { lostPkt = lostPkt, rcvdPkt = rcvdPkt, elrsFlags = elrsFlags, flagsInfo = flagsInfo }
end

-- Human-readable link status line (suitable as an lvgl label text closure)
function M.getLinkStatusText()
    if lostPkt == nil then return "Link: no data" end
    local s = string.format("Rx: %d  Lost: %d", rcvdPkt, lostPkt)
    if bit32.btest(elrsFlags, 0x01) then s = s .. "  CONN" end
    if bit32.btest(elrsFlags, 0x04) then s = s .. "  MISM" end
    if elrsFlags > 0x1F then s = s .. "  ERR" end
    return s
end

function M.isDirty()    return uiDirty  end
function M.clearDirty() uiDirty = false  end

-- Build lvgl UI rows for the full settings viewer (useLvgl=true consumers)
function M.buildUI()
    local rows = {}
    rows[#rows + 1] = { type = "label", text = "ELRS: " .. deviceName,                    x = 5, y = 5,  color = BLACK }
    rows[#rows + 1] = { type = "label", text = function() return M.getLinkStatusText() end, x = 5, y = 22, color = BLACK }
    rows[#rows + 1] = { type = "label", text = function() return flagsInfo end,            x = 5, y = 38, color = BLACK }

    local yBase = 54

    if state == "PING" then
        rows[#rows + 1] = { type = "label", text = "Pinging...", x = 5, y = yBase, color = BLACK }

    elseif state == "READ" then
        rows[#rows + 1] = {
            type  = "label",
            text  = function() return string.format("Reading fields: %d / %d", #fields, fieldCount) end,
            x = 5, y = yBase, color = BLACK
        }

    else -- DONE: render all fields
        for i, f in ipairs(fields) do
            local label = f.value ~= nil and (f.name .. ": " .. f.value) or f.name
            rows[#rows + 1] = {
                type  = "label",
                text  = label,
                x     = 5,
                y     = yBase + (i - 1) * 16,
                color = BLACK,
            }
        end
    end

    lvgl.clear()
    lvgl.build(rows)
end

return M
