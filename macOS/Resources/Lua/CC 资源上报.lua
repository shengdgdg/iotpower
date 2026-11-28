-- 在「当前仪表」模式运行一次，适用于 CC 固件 1.0.8 及以上。
local sample = apiGetHostMonitorData()
if not sample then
    print("无法读取 Mac 资源。")
    return
end

local function percent(value)
    return value == nil and "未读到" or string.format("%d%%", value)
end

print(string.format("CPU %s · 内存 %s · GPU %s", percent(sample.cpu), percent(sample.memory), percent(sample.gpu)))
if sample.cpu == nil or sample.memory == nil or sample.gpu == nil then
    print("读数不完整，跳过本次上报。")
    return
end

if apiSendMonitorData(sample.cpu, sample.memory, sample.gpu, sample.year, sample.month, sample.day, sample.hour, sample.minute) then
    print("资源数据已通过 USB 发送。")
else
    print("发送失败。请确认使用当前仪表模式并已读取 CC 固件版本。")
end
