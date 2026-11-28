import AppKit
import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct LuaTests {
    @MainActor
    static func run(_ root: URL, app: URL) async throws {
        guard let bundle = Bundle(url: app) else { preconditionFailure("application bundle missing") }
        let resources = try LuaResources.bundled(bundle)
        let folder = root.appendingPathComponent("脚本 文件", isDirectory: true)
        let modules = folder.appendingPathComponent("require", isDirectory: true)
        try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
        try "return { number = 42 }".write(to: modules.appendingPathComponent("example.lua"), atomically: true, encoding: .utf8)
        try "return 5".write(to: folder.appendingPathComponent("sibling.lua"), atomically: true, encoding: .utf8)
        let file = folder.appendingPathComponent("测试.lua")
        let image = folder.appendingPathComponent("脚本图像.png")
        try await windowsScriptEncodings(folder: folder, resources: resources, modules: modules)
        let script = """
        assert(_VERSION == "Lua 5.3")
        assert(CS == nil and not apiSendMonitorData(10, 20, 30, 2023, 11, 4, 5, 14) and not apiPlayCCBuzzer({0x65}))
        assert(require("example").number == 42)
        assert(require("sibling") == 5)
        assert(not apiSetDevice(-1, 5, true))
        assert(apiSetDevice(20, 3.3, true))
        local i, v, on = apiGetDevice()
        assert(i == 20 and v == 3300 and on)
        local measured, voltage = apiGetCV()
        assert(measured == 20 and voltage == 3.3)
        local input = apiInputBox("中文", "第一行\\n第二行", "abc")
        assert(input == "中文\\t输入")
        assert(not apiDialog("title", "message"))
        assert(apiDialogCancel("title", "message") == nil)
        local fn = apiGetSavePath("png")
        assert(apiPlot(nil, {2, 3, 1}, "测试", "x", "y", 450, 320, fn))
        sys.taskInit(function()
            local ok, payload = sys.waitUntil("done", 500)
            assert(ok and payload == "payload")
            assert(apiGetPower() > 0)
            print("timer event")
        end)
        local calls = 0
        local loop
        loop = sys.timerLoopStart(function()
            calls = calls + 1
            if calls == 2 then
                sys.timerStop(loop)
                sys.publish("done", "payload")
            end
        end, 10)
        """
        var log = ""
        var operations: [String] = []
        let result = await LuaRunner().run(script: "\u{feff}" + script, file: file, resources: resources, modules: modules) {
            log += $0
        } onRequest: { request in
            operations.append(request.operation)
            switch request.operation {
            case "input":
                precondition(request[0] == "中文" && request[1] == "第一行\n第二行")
                return "中文\t输入"
            case "dialog": return "no"
            case "dialogCancel": return nil
            case "save":
                precondition(request[0] == "png")
                return image.path
            case "plot": return await ScriptRequests.handle(request, directory: folder)
            default: preconditionFailure("unexpected request")
            }
        }
        precondition(result == .finished, "\(result) \(log)")
        precondition(log.contains("timer event"))
        precondition(operations == ["input", "dialog", "dialogCancel", "save", "plot"])
        let bitmap = NSBitmapImageRep(data: try Data(contentsOf: image))
        precondition(bitmap?.pixelsWide == 450 && bitmap?.pixelsHigh == 320)
        try await plotFormats(file: file, resources: resources, modules: modules)

        let fixture = Recording(name: "Replay", readings: [
            Reading(time: 2, voltage: 5, current: 60), Reading(time: 2.0001, voltage: 5, current: 40),
            Reading(time: 2.1, voltage: 4, current: 50)
        ])
        let replay = await LuaRunner().run(
            script: "local i,v=apiGetCV(); assert(i==50 and v==5); sys.timerStart(function() local i2,v2=apiGetCV(); assert(i2==50 and v2==4) end, 140)",
            file: file, resources: resources, modules: modules, replay: fixture
        ) { log += $0 } onRequest: { _ in nil }
        precondition(replay == .finished, "\(replay) \(log)")
        try await replayBlocks(file: file, resources: resources, modules: modules)
        try await indexedReplay(file: file, resources: resources, modules: modules)

        let cc = await LuaRunner().run(script: """
            assert(apiSetDevice(1049.9, 4.567, true))
            assert(not apiSetDevice(20, 1, true))
            local c,v,on = apiGetDevice()
            assert(c == 1000 and v == 4560 and on)
            assert(apiSetDevice(0, 0, false))
            local c2,v2,on2 = apiGetDevice()
            assert(c2 == c and v2 == v and not on2)
            """, file: file, resources: resources, modules: modules, outputModel: .cc) { log += $0 } onRequest: { _ in nil }
        precondition(cc == .finished, "\(cc) \(log)")
        try await liveInstrument(file: file, resources: resources, modules: modules)
        try await monitorReports(file: file, resources: resources, modules: modules)
        try await buzzerCommands(file: file, resources: resources, modules: modules, root: root)
        try await calibrationPreview(file: file, resources: resources, modules: modules)
        let failed = await LuaRunner().run(script: "error('intentional')", file: file, resources: resources,
                                          modules: modules) { log += $0 } onRequest: { _ in nil }
        precondition(failed == .failed("Lua 退出码 1") && log.contains("intentional"))

        let runner = LuaRunner()
        let stopped = await runner.run(script: "print('ready'); while true do end", file: file, resources: resources,
                                       modules: modules) {
            if $0.contains("ready") { runner.stop() }
        } onRequest: { _ in nil }
        precondition(stopped == .stopped)
        print("PASS: bundled Lua, local requires, LuaTask, simulated set/read, replay, dialogs, PNG, failure and stop")
    }

    @MainActor
    private static func indexedReplay(file: URL, resources: LuaResources, modules: URL) async throws {
        let scripts = file.deletingLastPathComponent().appendingPathComponent("replay-clock", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let scheduler = "sys.lua"
        try FileManager.default.copyItem(at: resources.scripts.appendingPathComponent(scheduler),
                                         to: scripts.appendingPathComponent(scheduler))
        let bootstrap = "bootstrap.lua"
        let original = try String(contentsOf: resources.scripts.appendingPathComponent(bootstrap), encoding: .utf8)
        let clock = "_iotMonotonic = function() return replayClock or 0 end\n"
        try (clock + original).write(to: scripts.appendingPathComponent(bootstrap), atomically: true, encoding: .utf8)
        let timed = LuaResources(executable: resources.executable, scripts: scripts)
        let recording = Recording(name: "Indexed replay", readings: [
            Reading(time: 2, voltage: 4, current: 2), Reading(time: 2, voltage: 5, current: 3),
            Reading(time: 2.125, voltage: 6, current: 5), Reading(time: 62, voltage: 7, current: 11),
            Reading(time: 62, voltage: 8, current: 12), Reading(time: 62.125, voltage: 9, current: 13)
        ], detail: .blockValues)
        let script = """
        local function check(ms, amps, volts, energy)
            replayClock = ms
            assert(math.abs(apiGetPower() - energy) < 1e-12)
            local i, v = apiGetCV()
            assert(i == amps and v == volts)
        end
        check(0, 3, 5, 0)
        check(124, 3, 5, 0)
        local first = 30 * 0.125
        check(125, 5, 6, first / 3600)
        check(59999, 5, 6, first / 3600)
        local gap = first + 77 * 59.875
        check(60000, 12, 8, gap / 3600)
        local total = (gap + 117 * 0.125) / 3600
        check(60125, 13, 9, total)
        check(90000, 13, 9, total)
        """
        var log = ""
        let result = await LuaRunner().run(script: script, file: file, resources: timed, modules: modules,
                                           replay: recording) { log += $0 } onRequest: { _ in nil }
        precondition(result == .finished, "\(result) \(log)")
        print("PASS: indexed Lua replay preserves coincident blocks, gap timing, exact transitions and final energy")
    }

    @MainActor
    private static func replayBlocks(file: URL, resources: LuaResources, modules: URL) async throws {
        let csv = file.deletingLastPathComponent().appendingPathComponent("windows-blocks.csv")
        let data = "time,Voltage(V),Current(mA),raw voltage data(V),raw current data(mA)\r\n"
            + "2024-11-28T12:00:00.0000000,4,10,3;3,1;3\r\n"
            + "2024-11-28T12:00:00.0080000,5,15,9;9,6;8\r\n"
            + "2024-11-28T12:00:00.1000000,6,20,,\r\n"
        try data.write(to: csv, atomically: true, encoding: .utf8)
        let windows = try Recording.load(csv)
        let raw = Recording(name: "Raw gap", readings: [
            Reading(time: 0, voltage: 4, current: 1), Reading(time: 0.0001, voltage: 4, current: 3),
            Reading(time: 0.001, voltage: 4, current: 6), Reading(time: 0.0011, voltage: 4, current: 8),
            Reading(time: 0.02, voltage: 5, current: 2),
        ])
        let simplified = Recording(name: "Block values", readings: [
            Reading(time: 0, voltage: 4, current: 2), Reading(time: 0.02, voltage: 7, current: 5),
        ], detail: .blockValues)
        let cases: [(Recording, Int, Int, Double)] = [
            (windows, 20, 6, (75.0 * 0.008 + 120.0 * 0.092) / 3600),
            (raw, 2, 5, (28.0 * 0.001 + 10.0 * 0.019) / 3600),
            (simplified, 5, 7, 35.0 * 0.02 / 3600),
        ]
        for (recording, lastCurrent, lastVoltage, expectedEnergy) in cases {
            var blocks: [Reading] = []
            recording.forEachSampleBlock { blocks.append($0) }
            if recording.name == raw.name {
                precondition(blocks.map(\.current) == [2, 7, 2] && blocks.map(\.time) == [0, 0.001, 0.02])
            }
            let energy = RecordingSummary(recording).totals.energy
            precondition(abs(expectedEnergy - energy) < 1e-15)
            let firstReading = recording.name == windows.name
                ? "local i, v = apiGetCV(); assert((i == 10 and v == 4) or (i == 15 and v == 5))"
                : ""
            let script = """
            \(firstReading)
            sys.timerStart(function()
                local i, v = apiGetCV()
                assert(i == \(lastCurrent) and v == \(lastVoltage))
                local finalEnergy = apiGetPower()
                assert(math.abs(finalEnergy - \(energy)) < 1e-14)
                assert(apiGetPower() == finalEnergy)
            end, 190)
            """
            var log = ""
            let result = await LuaRunner().run(script: script, file: file, resources: resources, modules: modules,
                                               replay: recording) { log += $0 } onRequest: { _ in nil }
            precondition(result == .finished, "\(recording.name) \(result) \(log)")
        }
        print("PASS: Lua replay preserves Windows block means and matches recording energy across gaps")
    }

    @MainActor
    private static func windowsScriptEncodings(folder: URL, resources: LuaResources, modules: URL) async throws {
        let variants: [([UInt8], String.Encoding)] = [
            ([], .utf8), ([0xef, 0xbb, 0xbf], .utf8),
            ([0xff, 0xfe], .utf16LittleEndian), ([0xfe, 0xff], .utf16BigEndian),
            ([0xff, 0xfe, 0x00, 0x00], .utf32LittleEndian), ([0x00, 0x00, 0xfe, 0xff], .utf32BigEndian),
        ]
        let text = "-- 两行 Windows 文本\r\nprint('中文图表')\r\n"
        for (index, variant) in variants.enumerated() {
            let file = folder.appendingPathComponent("导入脚本 \(index).lua")
            let original = Data(variant.0) + text.data(using: variant.1)!
            try original.write(to: file)
            let source = try LuaScriptFile(contentsOf: file)
            precondition(source.text == text && source.bytes == original)
            var log = ""
            let run = await LuaRunner().run(script: source.text, file: file, resources: resources, modules: modules) {
                log += $0
            } onRequest: { _ in
                preconditionFailure("unexpected script request")
            }
            precondition(run == .finished && log == "中文图表\n", "\(run) \(log)")

            let edited = LuaScriptFile(text: source.text + "-- 已修改\n")
            try edited.bytes.write(to: file, options: .atomic)
            let reopened = try LuaScriptFile(contentsOf: file)
            precondition(reopened.text == edited.text && reopened.bytes == Data(edited.text.utf8))
        }
        let truncated = folder.appendingPathComponent("截断脚本.lua")
        try Data([0xff, 0xfe, 0x70]).write(to: truncated)
        do {
            _ = try LuaScriptFile(contentsOf: truncated)
            preconditionFailure("truncated UTF-16 script was accepted")
        } catch let error as CocoaError {
            precondition(error.code == .fileReadInapplicableStringEncoding)
        }
        print("PASS: Windows Unicode Lua scripts, six encodings, UTF-8 save and truncated input rejection")
    }

    @MainActor
    private static func plotFormats(file: URL, resources: LuaResources, modules: URL) async throws {
        let folder = file.deletingLastPathComponent()
        let samples = [1.0, 3.0, 2.0]
        let defaults = ScriptPlot.verticalBounds(samples, minimum: nil, maximum: nil)
        precondition(defaults?.lowerBound == 1 && abs((defaults?.upperBound ?? 0) - 3.24) < 1e-12)
        precondition(ScriptPlot.verticalBounds(samples, minimum: 0, maximum: 2.5) == 0...2.5)
        precondition(ScriptPlot.verticalBounds(samples, minimum: 4, maximum: 2) == nil)
        precondition(ScriptPlot.verticalBounds([-2, -1, -3], minimum: nil, maximum: nil)?.contains(-1) == true)
        precondition(ScriptPlot.verticalBounds([0], minimum: nil, maximum: nil)?.contains(0) == true)

        var log = ""
        let result = await LuaRunner().run(script: """
            for _, ext in ipairs({'png', 'JPG', 'jpeg', 'tif', 'TIFF', 'bmp'}) do
                assert(apiPlot({0, 1, 2}, {1, 3, 2}, 'Voltage sweep', 'Time (s)', 'Current (mA)', 500, 500, '电流.' .. ext))
            end
            assert(apiPlot(nil, {1, 3, 2}, 'Small plot', 'Time (s)', 'Current (mA)', 250, 220, 'plain.png', 0, 4))
            for _, size in ipairs({
                {1.0, 1.0, 'pixel.bmp'}, {0, 80, 'zero.jpg'}, {100, -60, 'negative.tiff'},
                {100, 80, 'compact.png'}, {32767, 120, 'wide.png'}, {120, 32767, 'tall.png'}
            }) do
                assert(apiPlot(nil, {1, 3, 2}, 'Sized plot', 'Time (s)', 'Current (mA)', size[1], size[2], size[3]))
            end
            local previous = assert(io.open('电流.png', 'rb'))
            local expected = previous:read('*a')
            previous:close()
            assert(not apiPlot(nil, {1, 3, 2}, '', '', '', 500, 500, '电流.png', 5, 2))
            assert(not apiPlot(nil, {1, 3, 2}, '', '', '', 32768, 120, '电流.png'))
            assert(not apiPlot(nil, {1, 3, 2}, '', '', '', 120, 32768, '电流.png'))
            assert(not apiPlot(nil, {1, 3, 2}, '', '', '', 17001, 17000, '电流.png'))
            assert(not apiPlot(nil, {1, 3, 2}, '', '', '', 99.5, 80, '电流.png'))
            assert(not apiPlot(nil, {1, 3, 2}, '', '', '', 500, 500, 'unsupported.gif'))
            assert(not apiPlot(nil, {1, 0/0, 2}, '', '', '', 500, 500, '电流.png'))
            assert(not apiPlot({1, math.huge, 3}, {1, 3, 2}, '', '', '', 500, 500, '电流.png'))
            local retained = assert(io.open('电流.png', 'rb'))
            assert(retained:read('*a') == expected)
            retained:close()

            local x, y = {}, {}
            for i = 1, 500000 do
                x[i] = i / 9973
                y[i] = 1 + (i % 7) / 173
            end
            y[250010], y[250030] = 7, -4
            assert(apiPlot(x, y, 'Long trace', 'Time (s)', 'Current (mA)', 1200, 480, 'dense.png', -5, 8))
            """, file: file, resources: resources, modules: modules) { log += $0 } onRequest: { request in
            precondition(request.operation == "plot")
            let style = WaveformStyle(line: .red, fill: request[7] == "plain.png" ? nil : .green)
            return await ScriptRequests.handle(request, directory: folder, plotStyle: style)
        }
        precondition(result == .finished, "\(result) \(log)")
        precondition(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("unsupported.gif").path))
        let formats: [(String, UTType)] = [("png", .png), ("JPG", .jpeg), ("jpeg", .jpeg), ("tif", .tiff), ("TIFF", .tiff), ("bmp", .bmp)]
        for (fileExtension, expected) in formats {
            let url = folder.appendingPathComponent("电流.\(fileExtension)")
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { preconditionFailure("missing \(fileExtension) plot") }
            precondition(CGImageSourceGetType(source) as String? == expected.identifier)
            precondition(image.width == 500 && image.height == 500)
        }
        let plotSizes: [(String, UTType, Int, Int)] = [
            ("pixel.bmp", .bmp, 1, 1), ("zero.jpg", .jpeg, 1, 80), ("negative.tiff", .tiff, 100, 1),
            ("compact.png", .png, 100, 80), ("wide.png", .png, 32_767, 120), ("tall.png", .png, 120, 32_767)
        ]
        for (name, type, width, height) in plotSizes {
            let url = folder.appendingPathComponent(name)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                preconditionFailure("missing sized plot \(name)")
            }
            precondition(CGImageSourceGetType(source) as String? == type.identifier)
            precondition(image.width == width && image.height == height, "\(name): \(image.width) x \(image.height)")
        }

        for (name, hasFill) in [("电流.png", true), ("plain.png", false)] {
            let data = try Data(contentsOf: folder.appendingPathComponent(name))
            guard let bitmap = NSBitmapImageRep(data: data) else { preconditionFailure("missing styled plot") }
            if !hasFill { precondition(bitmap.pixelsWide == 250 && bitmap.pixelsHigh == 220) }
            var red = false
            var green = false
            for x in 0..<bitmap.pixelsWide {
                for y in stride(from: 0, to: bitmap.pixelsHigh, by: 3) {
                    guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    red = red || pixel.redComponent > pixel.greenComponent + 0.25
                    green = green || pixel.greenComponent > pixel.redComponent + 0.07 && pixel.greenComponent > pixel.blueComponent + 0.07
                    if red && green { break }
                }
                if red && green { break }
            }
            precondition(red && green == hasFill)
        }
        let denseData = try Data(contentsOf: folder.appendingPathComponent("dense.png"))
        guard let dense = NSBitmapImageRep(data: denseData) else { preconditionFailure("missing long plot") }
        precondition(dense.pixelsWide == 1200 && dense.pixelsHigh == 480)
        func redRows(in columns: Range<Int>) -> [Int] {
            (0..<dense.pixelsHigh).filter { row in
                columns.contains { column in
                    guard let pixel = dense.colorAt(x: column, y: row)?.usingColorSpace(.sRGB) else { return false }
                    return pixel.redComponent > pixel.greenComponent + 0.25
                }
            }
        }
        let backgroundTrace = redRows(in: 300..<330)
        let spikes = redRows(in: 608..<635)
        guard let baseline = backgroundTrace.first, let peak = spikes.first, let dip = spikes.last else {
            preconditionFailure("missing trace or spikes")
        }
        precondition(backgroundTrace.count < 10 && baseline - peak > 80 && dip - baseline > 80)
        print("PASS: Lua plot axis limits, PNG/JPEG/TIFF/BMP dimensions up to 32767 pixels, waveform style and failed-save preservation")
        print("PASS: Lua plotting accepts 500,000 explicit XY pairs and retains individual positive and negative spikes")
    }

    @MainActor
    private static func calibrationPreview(file: URL, resources: LuaResources, modules: URL) async throws {
        let folder = file.deletingLastPathComponent()
        let sample = resources.scripts.appendingPathComponent("CC 校准预览.lua")
        let script = try String(contentsOf: sample, encoding: .utf8)
        let preview = folder.appendingPathComponent("CC 校准预览.png")
        var log = ""
        let demo = await LuaRunner().run(script: script, file: file, resources: resources, modules: modules) {
            log += $0
        } onRequest: { request in
            switch request.operation {
            case "save":
                precondition(request[0] == "png")
                return preview.path
            case "ccCalibrationPreview", "ccCalibrationFrame":
                return await ScriptRequests.handle(request, directory: folder)
            default: preconditionFailure("unexpected calibration preview request")
            }
        }
        precondition(demo == .finished && log.contains("已保存预览") && log.contains("校准帧预览（64 字节）"), "\(demo) \(log)")
        let image = NSBitmapImageRep(data: try Data(contentsOf: preview))
        precondition(image?.pixelsWide == 840 && image?.pixelsHigh == 650)

        let fit = await LuaRunner().run(script: """
            local points = {1,1.5,2,3.5, 8,10,18,20, .5,1,44.5,45, .05,.1,4.45,4.5}
            local path = "verified calibration.png"
            local c = assert(apiPreviewCCCalibration(points, path))
            assert(#c == 8 and c[1] == 2 and c[2] == -.5)
            assert(c[3] == 1 and c[4] == 2)
            assert(c[5] == 1 and c[6] == 500)
            assert(math.abs(c[7] - 1) < 1e-12 and math.abs(c[8] - 50000) < 1e-6)
            local file = assert(io.open(path, "rb"))
            local previous = file:read("*a")
            file:close()
            points[3] = points[1]
            assert(not apiPreviewCCCalibration(points, path))
            assert(not apiPreviewCCCalibration({}, path))
            file = assert(io.open(path, "rb"))
            assert(file:read("*a") == previous)
            file:close()
            assert(not apiSetError(1, 0, 1, 0, 1, 0, 1, 0))
            """, file: file, resources: resources, modules: modules) { log += $0 } onRequest: { request in
                precondition(request.operation == "ccCalibrationPreview")
                return await ScriptRequests.handle(request, directory: folder)
            }
        precondition(fit == .finished, "\(fit) \(log)")
        print("PASS: bundled CC calibration preview, V and µA offsets, invalid readings and preserved preview file")

        var frameRequests = 0
        let frames = await LuaRunner().run(script: """
            local tail = string.rep(" 00", 26) .. " 0a 0d"
            local reset, fallback = apiPreviewCCCalibrationFrame({1,0,1,0,1,0,1,0})
            assert(reset == "55 aa 40 09 01 08 80 38 00 00 00 00 e8 80 9e 3a 00 00 00 00 b1 af f7 3d 00 00 00 00 a2 70 43 41 00 00 00 00" .. tail)
            assert(#fallback == 0)
            local asymmetric, ranges = apiPreviewCCCalibrationFrame({1.5,-.125,2,1.25,.5,-2,0,-0.0})
            assert(asymmetric == "55 aa 40 09 01 0c c0 38 00 00 00 be e8 80 1e 3b 00 00 a0 3f b1 af 77 3d 00 00 00 c0 00 00 00 00 00 00 00 80" .. tail)
            assert(table.concat(ranges, ",") == "1,2,3,4")
            local zero, zeroRanges = apiPreviewCCCalibrationFrame({0,0,1,0,1,0,1,0})
            assert(zero and #zeroRanges == 1 and zeroRanges[1] == 1)
            for _, bad in ipairs({
                {1,0,1,0,1,0,1}, {1,0,1,0,1,0,1,0,1},
                {math.huge,0,1,0,1,0,1,0}, {1,0,1,0/0,1,0,1,0},
                {1e100,0,1,0,1,0,1,0}, {1,0,1,1e100,1,0,1,0},
            }) do
                local packet, reason = apiPreviewCCCalibrationFrame(bad)
                assert(packet == nil and type(reason) == "string")
            end
            assert(not apiSetError(1, 0, 1, 0, 1, 0, 1, 0))
            """, file: file, resources: resources, modules: modules) { log += $0 } onRequest: { request in
                precondition(request.operation == "ccCalibrationFrame")
                frameRequests += 1
                return await ScriptRequests.handle(request, directory: folder)
            }
        precondition(frames == .finished && frameRequests == 5, "\(frames) \(log)")
        print("PASS: Lua CC calibration wire preview, exact Float32 bytes, firmware fallback ranges and invalid coefficients")
    }

    @MainActor
    private static func liveInstrument(file: URL, resources: LuaResources, modules: URL) async throws {
        let control = CaptureControl()
        let live = LuaInstrumentSession(model: .pro, capture: control)
        let options = CaptureOptions(segmentDuration: 30, cache: .memory)
        let collector = try CaptureCollector(name: "Lua live fixture", model: .pro, options: options, control: control)
        func block(at start: Double, current: Double) -> [Reading] {
            (0..<80).map { Reading(time: start + Double($0) * 0.0001, voltage: 4, current: current) }
        }
        try await collector.append(block(at: 0, current: 5) + block(at: 0.008, current: 10), dropped: 0) { _ in }
        let enabled = try OutputCommand(model: .pro, current: 22.5, voltage: 3.3, enabled: true, pps: nil)
        var writeCount = 0
        var status = InstrumentOutputStatus(state: OutputState(microamps: 12_000, millivolts: 4200, enabled: false))
        var measurementDue: ContinuousClock.Instant?
        let transport = Task { @MainActor in
            var requested: UInt64 = 0
            var replied: UInt64 = 0
            func publish() {
                replied += 1
                control.publishOutputStatus(status, revision: replied)
            }
            while control.isActive, !Task.isCancelled {
                if control.outputStatusRequest != requested {
                    requested = control.outputStatusRequest
                    publish()
                }
                if let operation = control.nextOutputAction(model: .pro, now: ProcessInfo.processInfo.systemUptime) {
                    switch operation.action {
                    case .query: publish()
                    case .write(let bytes):
                        precondition(bytes == enabled.bytes)
                        writeCount += 1
                        status = InstrumentOutputStatus(state: enabled.expected)
                    }
                }
                if let due = measurementDue, ContinuousClock.now >= due {
                    measurementDue = nil
                    try await collector.append(block(at: 0.016, current: 22.5), dropped: 0) { _ in }
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { transport.cancel() }
        var log = ""
        let run = await LuaRunner().run(script: """
            local i,v,on = apiGetDevice()
            assert(i == 12 and v == 4200 and on == false)
            assert(not apiSendMonitorData(10, 20, 30, 2023, 11, 4, 5, 14))
            assert(not apiSetDevice(5000, 3.3, true))
            assert(apiSetDevice(22.5, 3.3, true))
            local i2,v2,on2 = apiGetDevice()
            assert(i2 == 22.5 and v2 == 3300 and on2 == true)
            apiMessageBox('test', 'sample')
            local cv, volts = apiGetCV()
            assert(math.abs(cv - 22.5) < 1e-10 and math.abs(volts - 4) < 1e-10)
            local energy = apiGetPower()
            assert(math.abs(energy - (10 * 4 + 22.5 * 4) * 0.008 / 3600) < 1e-10)
            apiMessageBox('test', 'disconnect')
            assert(apiGetDevice() == nil and apiGetCV() == nil and not apiSetDevice(0, 0, false))
            assert(apiGetPower() == energy)
            """, file: file, resources: resources, modules: modules, instrument: live) { log += $0 } onRequest: { request in
                precondition(request.operation == "message")
                if request[1] == "sample" { measurementDue = ContinuousClock.now + .milliseconds(100) }
                if request[1] == "disconnect" { _ = control.finishCapture() }
                return nil
            }
        precondition(run == .finished && writeCount == 1, "\(run) \(log)")

        let interrupted = CaptureControl()
        let runner = LuaRunner()
        let cancel = Task { @MainActor in
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                if let request = interrupted.nextOutputAction(model: .pro, now: ProcessInfo.processInfo.systemUptime) {
                    guard case .query = request.action else { preconditionFailure("expected preflight") }
                    interrupted.publishOutputStatus(status, revision: 1)
                    runner.stop()
                    precondition(interrupted.nextOutputAction(model: .pro, now: ProcessInfo.processInfo.systemUptime) == nil)
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            runner.stop()
            preconditionFailure("did not receive script operation")
        }
        let stopped = await runner.run(script: "apiSetDevice(10, 3.3, true)", file: file, resources: resources, modules: modules,
                                       instrument: LuaInstrumentSession(model: .pro, capture: interrupted)) { log += $0 } onRequest: { _ in nil }
        try await cancel.value
        precondition(stopped == .stopped)
        print("PASS: Lua live requests, fresh device readback and sample, energy, invalid write, disconnect and cancellation before send")
    }

    @MainActor
    private static func monitorReports(file: URL, resources: LuaResources, modules: URL) async throws {
        let control = CaptureControl()
        let expected: [UInt8] = [0x55, 0xaa, 0x40, 0xf0, 10, 20, 30, 0xe7, 0x07, 11, 4, 5, 14]
            + Array(repeating: 0, count: 49) + [0x0a, 0x0d]
        var version = "1.0.8"
        var failWrite = false
        var writes: [[UInt8]] = []
        let transport = Task { @MainActor in
            while control.isActive, !Task.isCancelled {
                control.sendCCCommand(firmwareVersion: nil) { _ in preconditionFailure("unknown firmware") }
                control.sendCCCommand(firmwareVersion: version) { bytes in
                    writes.append(bytes)
                    if failWrite { throw USBError.library(-7) }
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { transport.cancel() }
        var log = ""
        let run = await LuaRunner().run(script: """
            local send = CS.IOT_Power.Models.Uart.iot_uart_send_monitor_data
            assert(not send(10, 20, 30, 2023, 11, 4, 5))
            assert(not send(256, 20, 30, 2023, 11, 4, 5, 14))
            assert(not send(255, 20, 30, 2023, 11, 4, 5, 14))
            assert(not send(10, 20, 30, 65536, 11, 4, 5, 14))
            assert(not send(10, 20, 30, 2023, 11, 4, 5, 14.5))
            assert(send(10.0, 20, 30, 2023, 11, 4, 5, 14))
            apiMessageBox('test', 'write failure')
            assert(not apiSendMonitorData(10, 20, 30, 2023, 11, 4, 5, 14))
            apiMessageBox('test', 'old firmware')
            assert(not send(10, 20, 30, 2023, 11, 4, 5, 14))
            apiMessageBox('test', 'disconnect')
            assert(not send(10, 20, 30, 2023, 11, 4, 5, 14))
            """, file: file, resources: resources, modules: modules,
            instrument: LuaInstrumentSession(model: .cc, capture: control)) { log += $0 } onRequest: { request in
                precondition(request.operation == "message")
                switch request[1] {
                case "write failure": failWrite = true; version = "1.3.2"
                case "old firmware": version = "1.0.7"
                case "disconnect": _ = control.finishCapture()
                default: preconditionFailure("unexpected script request")
                }
                return nil
            }
        precondition(run == .finished && writes == [expected, expected], "\(run) \(log)")

        let pending = CaptureControl()
        let deadline = ContinuousClock.now + .seconds(3)
        var cancelled = false
        let id = pending.queueCCCommand(expected, minimumFirmware: "1.0.8", deadline: deadline, isCancelled: { cancelled })!
        precondition(pending.queueCCCommand(expected, minimumFirmware: "1.0.8", deadline: deadline, isCancelled: { false }) == nil)
        cancelled = true
        pending.sendCCCommand(firmwareVersion: "1.3.2") { _ in preconditionFailure("cancelled report") }
        precondition(pending.ccCommandResult(id) == false)
        pending.clearCCCommand(id)
        let expired = pending.queueCCCommand(expected, minimumFirmware: "1.0.8", deadline: ContinuousClock.now - .seconds(1), isCancelled: { false })!
        pending.sendCCCommand(firmwareVersion: "1.3.2") { _ in preconditionFailure("expired report") }
        precondition(pending.ccCommandResult(expired) == false)
        print("PASS: CC monitor report Lua bridge, exact Windows frame, firmware gate, transport failure, disconnect and cancellation")
    }

    @MainActor
    private static func buzzerCommands(file: URL, resources: LuaResources, modules: URL, root: URL) async throws {
        let control = CaptureControl()
        let reference = root.appendingPathComponent("cc_others.lua")
        var originalCode = ""
        if FileManager.default.fileExists(atPath: reference.path) {
            let source = try String(contentsOf: reference, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
            guard let start = source.range(of: "\n--[[\n"),
                  let end = source[start.upperBound...].range(of: "\n--]]") else { preconditionFailure("missing Windows buzzer example") }
            originalCode = String(source[start.upperBound..<end.lowerBound])
        }

        var version = "1.1.0"
        var writes: [[UInt8]] = []
        let transport = Task { @MainActor in
            while control.isActive, !Task.isCancelled {
                control.sendCCCommand(firmwareVersion: version) { writes.append($0) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { transport.cancel() }
        var log = ""
        let run = await LuaRunner().run(script: """
            local other = CS.IOT_Power.LuaApi.Other
            assert(not apiPlayCCBuzzer({0x09}))
            apiMessageBox('test', 'ready')
            assert(not apiPlayCCBuzzer({}))
            assert(not apiPlayCCBuzzer({0x08}))
            assert(not apiPlayCCBuzzer({0x09, -1}))
            assert(not apiPlayCCBuzzer({0x09, 256}))
            local notes = {}
            for i = 1, 57 do notes[i] = 0x09 end
            assert(not apiPlayCCBuzzer(notes))
            notes[57] = nil
            assert(apiPlayCCBuzzer(notes))
            assert(other({0x01, 0x09}, 2) == nil)
            assert(other({0xff, 0x09}, 3) == nil)
            assert(other({0xff, 0xaf, 0xb1}, 3) == nil)
            \(originalCode)
            apiMessageBox('test', 'disconnect')
            assert(not apiPlayCCBuzzer({0x09}))
            """, file: file, resources: resources, modules: modules,
            instrument: LuaInstrumentSession(model: .cc, capture: control)) { log += $0 } onRequest: { request in
                precondition(request.operation == "message")
                switch request[1] {
                case "ready": version = "1.1.1"
                case "disconnect": _ = control.finishCapture()
                default: preconditionFailure("unexpected script request")
                }
                return nil
            }
        let header: [UInt8] = [0x55, 0xaa, 0x40, 0xf0, 0xff]
        let footer: [UInt8] = [0x0a, 0x0d]
        precondition(run == .finished && writes.count == (originalCode.isEmpty ? 2 : 3), "\(run) \(log)")
        precondition(writes[0] == header + [UInt8](repeating: 0x09, count: 56) + [0] + footer)
        precondition(writes[1] == header + [0xaf, 0xb1] + [UInt8](repeating: 0, count: 55) + footer)
        if !originalCode.isEmpty {
            let hash = SHA256.hash(data: Data(writes[2])).map { String(format: "%02x", $0) }.joined()
            precondition(hash == "00fee58830a9cba60f380e574ea6f0cfbda245142aee2bb181dba59fab69f107")
        }
        let pro = await LuaRunner().run(script: "assert(not apiPlayCCBuzzer({0x09}))", file: file, resources: resources,
                                        modules: modules, instrument: LuaInstrumentSession(model: .pro, capture: CaptureControl())) {
            log += $0
        } onRequest: { _ in preconditionFailure("unexpected external script request") }
        precondition(pro == .finished, "\(pro) \(log)")
        print("PASS: CC buzzer Lua bridge, minimum firmware, validated notes, zero terminator and disconnect")
    }
}
