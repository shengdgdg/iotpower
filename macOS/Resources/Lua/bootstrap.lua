local sysPath, sourcePath, scriptDirectory, sharedModules, replayPath, chunkName, mode = table.unpack(arg)
local liveInstrument = mode == "instrument"
local monotonic, sleep = _iotMonotonic, _iotSleep
_iotMonotonic, _iotSleep = nil, nil
package.path = scriptDirectory .. "/?.lua;" .. scriptDirectory .. "/?/init.lua;"
    .. sharedModules .. "/?.lua;" .. sharedModules .. "/?/init.lua;" .. package.path

local requestPrefix = "\30IOTPower"
local function hex(text)
    return (tostring(text):gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function request(operation, ...)
    local fields = { requestPrefix, operation }
    for i = 1, select("#", ...) do
        local item = select(i, ...)
        fields[#fields + 1] = item == nil and "" or hex(item)
    end
    io.stdout:write(table.concat(fields, "\t"), "\n")
    io.stdout:flush()
    local reply = io.stdin:read("*l")
    if reply == nil or reply == "-" then return nil end
    return (reply:gsub("(%x%x)", function(pair) return string.char(tonumber(pair, 16)) end))
end

local function finite(value)
    return type(value) == "number" and value == value and math.abs(value) < math.huge
end

local timers = {}
local host = {}
_G["@this"] = host
function host:StartTimer(id, milliseconds)
    if not finite(milliseconds) or milliseconds < 0 then return 0 end
    timers[id] = monotonic() + milliseconds
    return 1
end
function host:StopTimer(id)
    timers[id] = nil
end

local loadScheduler = assert(loadfile(sysPath, "t"))
loadScheduler()
local task = sys

local started, lastChange
local limit, millivolts, enabled = 0, 0, false
local milliwattSeconds = 0
local replayFormat = "<dddd"
local replayRecordSize = string.packsize(replayFormat)
local replayFile, replayCount = nil, 0
local replayIndex, nextReplayTime = 0, -math.huge
local replayCurrent, replayVoltage, replayEnergy
if replayPath ~= "" then
    local file = assert(io.open(replayPath, "rb"))
    local length = assert(file:seek("end"))
    assert(length % replayRecordSize == 0, "invalid replay record length")
    replayCount = length // replayRecordSize
    if replayCount > 0 then
        replayFile = file
    else
        file:close()
    end
end

local function readReplay(index, length)
    assert(replayFile:seek("set", (index - 1) * replayRecordSize))
    local bytes = replayFile:read(length)
    assert(bytes and #bytes == length, "truncated replay record")
    return bytes
end

local function updateReplay(now)
    local relative = math.max(0, (now - started) / 1000)
    if not replayFile or relative < nextReplayTime then return end

    -- Look up the last block at or before this time, including coincident block timestamps.
    local lower, upper = math.max(1, replayIndex), replayCount + 1
    while upper - lower > 1 do
        local middle = lower + (upper - lower) // 2
        local time = string.unpack("<d", readReplay(middle, 8))
        if time <= relative then lower = middle else upper = middle end
    end
    local _, current, voltage, energy = string.unpack(replayFormat, readReplay(lower, replayRecordSize))
    replayIndex, replayCurrent, replayVoltage, replayEnergy = lower, current, voltage, energy
    if lower < replayCount then
        nextReplayTime = string.unpack("<d", readReplay(lower + 1, 8))
    else
        replayFile:close()
        replayFile = nil
    end
end

local function measured(now)
    if replayCount > 0 then
        updateReplay(now)
        return replayCurrent, replayVoltage
    end
    if not enabled then return 0, 0 end
    local voltage = millivolts / 1000
    return math.min(limit, voltage * 10), voltage
end

local function advanceEnergy(now)
    if replayCount > 0 then
        updateReplay(now)
        return replayEnergy
    end
    local current, volts = measured(lastChange)
    milliwattSeconds = milliwattSeconds + current * volts * (now - lastChange) / 1000
    lastChange = now
    return milliwattSeconds / 3600
end

function apiSetDevice(current, volts, on)
    if not finite(current) or not finite(volts) then return false end
    local reply = request("setDevice", ("%.17g"):format(current), ("%.17g"):format(volts), not not on)
    if not reply then return false end
    local amps, mv, power = reply:match("^(%d+),(%d+),([01])$")
    if not amps then return false end
    if not liveInstrument then
        advanceEnergy(monotonic())
        limit, millivolts, enabled = tonumber(amps) / 1000, tonumber(mv), power == "1"
    end
    return true
end

function apiGetDevice()
    if liveInstrument then
        local reply = request("getDevice")
        if not reply then return end
        local amps, mv, power = reply:match("^(%d+),(%d+),([01])$")
        if amps then return tonumber(amps) / 1000, tonumber(mv), power == "1" end
        return
    end
    return limit, millivolts, enabled
end

function apiGetCV()
    if liveInstrument then
        local reply = request("getCV")
        if not reply then return end
        local current, volts = reply:match("^([^,]+),([^,]+)$")
        if current then return tonumber(current), tonumber(volts) end
        return
    end
    return measured(monotonic())
end

function apiGetPower()
    if liveInstrument then return tonumber(request("getPower")) or 0 end
    return advanceEnergy(monotonic())
end

function apiGetHostMonitorData()
    local reply = request("getHostMonitorData")
    if not reply then return nil end
    local cpu, memory, gpu, year, month, day, hour, minute = reply:match("^(%d*),(%d*),(%d*),(%d+),(%d+),(%d+),(%d+),(%d+)$")
    if not year then return nil end
    return {cpu = tonumber(cpu), memory = tonumber(memory), gpu = tonumber(gpu), year = tonumber(year),
            month = tonumber(month), day = tonumber(day), hour = tonumber(hour), minute = tonumber(minute)}
end

function apiSendMonitorData(...)
    if not liveInstrument or select("#", ...) ~= 8 then return false end
    local fields = {...}
    for i = 1, 8 do
        local value = math.tointeger(fields[i])
        if not value or value < 0 or value > (i == 4 and 65535 or 255) then return false end
        fields[i] = value
    end
    if fields[1] == 255 then return false end
    return request("sendMonitorData", table.unpack(fields, 1, 8)) == "sent"
end

local function playBuzzer(data, first, count)
    if not liveInstrument or count < 1 or count > 56 then return false end
    local notes = {}
    for i = 1, count do
        local value = math.tointeger(data[first + i - 1])
        if not value or value < 8 or value > 255 or (value & 7) == 0 then return false end
        notes[i] = value
    end
    return request("playCCBuzzer", table.unpack(notes, 1, count)) == "sent"
end

function apiPlayCCBuzzer(notes)
    if type(notes) ~= "table" then return false end
    return playBuzzer(notes, 1, #notes)
end

local function legacyOther(data, length)
    if type(data) ~= "table" or data[1] ~= 0xff then return end
    local count = math.tointeger(length)
    if count and count >= 2 then playBuzzer(data, 2, count - 1) end
end

if liveInstrument then
    CS = { IOT_Power = {
        LuaApi = { Other = legacyOther },
        Models = { Uart = { iot_uart_send_monitor_data = apiSendMonitorData } }
    } }
end

function apiMessageBox(title, message, button)
    request("message", title, message, button)
end

function apiInputBox(title, message, value, ok, cancel)
    return request("input", title, message, value, ok, cancel)
end

function apiDialog(title, message, yes, no)
    return request("dialog", title, message, yes, no) == "yes"
end

function apiDialogCancel(title, message, yes, no, cancel)
    local value = request("dialogCancel", title, message, yes, no, cancel)
    if value ~= nil then return value == "yes" end
end

function apiGetSavePath(extension)
    return request("save", extension)
end

local function numericList(values)
    if type(values) ~= "table" or #values == 0 then return nil end
    local result = {}
    for i = 1, #values do
        if not finite(values[i]) then return nil end
        result[i] = ("%.17g"):format(values[i])
    end
    return table.concat(result, ",")
end

local function writePlotValues(stream, values, count, invalidMessage)
    local chunk = {}
    for first = 1, count, 2048 do
        local length = math.min(2048, count - first + 1)
        for index = 1, length do
            local value = values[first + index - 1]
            if not finite(value) then return nil, invalidMessage end
            chunk[index] = string.pack("<d", value)
        end
        local written, err = stream:write(table.concat(chunk, "", 1, length))
        if not written then return nil, err end
    end
    return true
end

function apiPlot(x, y, title, xLabel, yLabel, width, height, file, ymin, ymax)
    if type(y) ~= "table" or #y == 0 then return nil, "invalid y data" end
    local count = #y
    if x ~= nil and (type(x) ~= "table" or #x ~= count) then return nil, "invalid x data" end
    if type(file) ~= "string" or file == "" then return nil, "missing file" end
    local seriesPath = sourcePath .. ".plot"
    local stream, openError = io.open(seriesPath, "wb")
    if not stream then return nil, openError end
    local written, writeError = writePlotValues(stream, y, count, "invalid y data")
    if written and x ~= nil then
        written, writeError = writePlotValues(stream, x, count, "invalid x data")
    end
    local closed, closeError = stream:close()
    if not written or not closed then
        os.remove(seriesPath)
        return nil, writeError or closeError
    end
    local reply = request("plot", x ~= nil and "x" or "", count, title, xLabel, yLabel, width, height, file, ymin, ymax)
    os.remove(seriesPath)
    if reply == "" then return true end
    return nil, reply or "plot cancelled"
end

function apiPreviewCCCalibration(points, file)
    local values = numericList(points)
    if not values or #points ~= 16 or type(file) ~= "string" or file == "" then
        return nil, "expected four ranges with two readings and two references each"
    end
    local reply = request("ccCalibrationPreview", values, file)
    if not reply or reply:sub(1, 3) ~= "ok:" then return nil, reply or "preview cancelled" end
    local coefficients = {}
    for value in reply:sub(4):gmatch("[^,]+") do coefficients[#coefficients + 1] = tonumber(value) end
    return coefficients
end

function apiPreviewCCCalibrationFrame(coefficients)
    local values = numericList(coefficients)
    if not values or #coefficients ~= 8 then return nil, "expected four slope and offset pairs" end
    local reply = request("ccCalibrationFrame", values)
    if not reply or reply:sub(1, 3) ~= "ok:" then return nil, reply or "preview cancelled" end
    local hex, fallback = reply:match("^ok:([%da-f ]+)\n([%d,]*)$")
    if not hex then return nil, "invalid calibration frame preview" end
    local ranges = {}
    for index in fallback:gmatch("%d+") do ranges[#ranges + 1] = tonumber(index) end
    return hex, ranges
end

function apiSetError()
    return false
end

local source = assert(io.open(sourcePath, "r"))
local contents = source:read("*a"):gsub("^\239\187\191", "")
source:close()
arg = { [0] = chunkName }
local script = assert(load(contents, "@" .. chunkName, "t"))
local function run()
    started = monotonic()
    lastChange = started
    script()
    while next(timers) ~= nil do
        local nextID, due
        for id, timestamp in pairs(timers) do
            if due == nil or timestamp < due or (timestamp == due and id < nextID) then
                nextID, due = id, timestamp
            end
        end
        local delay = due - monotonic()
        if delay > 0 then
            sleep(math.min(1000, delay))
        else
            timers[nextID] = nil
            task.tiggerCB(nextID, "timer")
        end
    end
end

local ok, err = xpcall(run, debug.traceback)
if not ok then error(err, 0) end
