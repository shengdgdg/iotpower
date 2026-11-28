import Foundation

@main
struct AllTests {
    @MainActor
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        if CommandLine.arguments.count > 3 {
            let scenario = CommandLine.arguments[3]
            if scenario == "windows-blocks" {
                try RecordingTests.stressWindowsBlocks(root)
            } else {
                try await CaptureStressTests.run(root, simplify: scenario == "simple")
            }
            return
        }
        try AnalysisTests.run(root)
        try LocalizationTests.run(app: URL(fileURLWithPath: CommandLine.arguments[2]))
        DiagnosticsTests.run()
        try JournalTests.run(root)
        try await CaptureTests.run(root)
        ProtocolTest.run()
        try BatteryCurveTests.run()
        try FirmwareTests.run(root)
        try await USBDFUUpgradeTests.run(root)
        try await V1FirmwareUpgradeTests.run()
        SerialTests.run()
        try OutputCommandTests.run()
        try RecordingTests.run(root)
        try await TCPTests.run(root)
        try await ReportTests.run(root)
        try await CloudScreenshotTests.run(root)
        try await LuaTests.run(root, app: URL(fileURLWithPath: CommandLine.arguments[2]))
        try await HostMonitorTests.run(root, app: URL(fileURLWithPath: CommandLine.arguments[2]))
    }
}
