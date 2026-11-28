-- 下列数值用于演示。每行依次填入第一次 CC 读数、对应参考值、第二次读数、对应参考值。
-- 电压使用 V，三个电流档分别使用 µA、mA 和 A。
local points = {
    1.98, 2.00, 19.8, 20.0,
    9.5, 10.0, 447.0, 450.0,
    0.98, 1.00, 44.8, 45.0,
    0.098, 0.100, 4.48, 4.50,
}

local path = apiGetSavePath("png")
if not path or path == "" then return end
local coefficients, reason = apiPreviewCCCalibration(points, path)
if not coefficients then
    print(reason)
    return
end
local ranges = {"电压", "500 µA", "50 mA", "5 A"}
for index, name in ipairs(ranges) do
    local unit = index == 1 and "V" or "µA"
    print(string.format("%s  斜率 %.9g  偏移 %.9g %s", name, coefficients[index * 2 - 1], coefficients[index * 2], unit))
end
print("已保存预览", path)

local frame, fallback = apiPreviewCCCalibrationFrame(coefficients)
if not frame then
    print(fallback)
    return
end
print("校准帧预览（64 字节）", frame)
if #fallback > 0 then
    local names = {}
    for _, index in ipairs(fallback) do names[#names + 1] = ranges[index] end
    print("按 CC 1.3.2 固件判定，以下档位会恢复默认系数", table.concat(names, "、"))
end
