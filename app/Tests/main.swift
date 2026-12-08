import Foundation

// Usage: NavAidTests <walk.json> [trace output directory]
let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    print("用法：NavAidTests <walk.json> [轨迹输出目录]")
    exit(2)
}
let fixture = try WalkFixture(url: URL(fileURLWithPath: arguments[1]))
let traces = arguments.count > 2 ? URL(fileURLWithPath: arguments[2]) : nil

try await navigationTests(fixture: fixture, traces: traces)
try await recordingTests(fixture)
announcerTests()
alerterTests()
speechTests(traces: traces)
await languageTests(fixture: fixture, spoken: spokenTexts)

print("\n通过 \(passed) 项，失败 \(failures.count) 项")
if !failures.isEmpty {
    for failure in failures { print("  ✗ \(failure)") }
    exit(1)
}
