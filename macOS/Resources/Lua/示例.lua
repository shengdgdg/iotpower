-- 脚本在本机模拟器中运行。电流限制以 mA 传入，电压以 V 传入。
assert(apiSetDevice(20, 3.3, true))
sys.taskInit(function()
    for _ = 1, 3 do
        local current, voltage = apiGetCV()
        print(string.format("%.3f mA  %.3f V", current, voltage))
        sys.wait(400)
    end
    local energy = apiGetPower()
    print(string.format("消耗能量 %.6f mWh", energy))
    apiSetDevice(0, 0, false)
end)
