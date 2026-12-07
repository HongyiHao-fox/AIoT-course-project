import SwiftUI

struct ContentView: View {
    @State private var path: [Bridge.Mode] = Self.launchPath()

    var body: some View {
        NavigationStack(path: $path) {
            HomeView()
                .navigationDestination(for: Bridge.Mode.self) { mode in
                    switch mode {
                    case .real: RealModeView()
                    case .test: TestModeView()
                    }
                }
        }
    }

    // 模拟器测试用：启动参数 -startMode real 或 -startMode test 直接进入某个模式
    private static func launchPath() -> [Bridge.Mode] {
        guard let raw = UserDefaults.standard.string(forKey: "startMode"),
              let mode = Bridge.Mode(rawValue: raw) else { return [] }
        return [mode]
    }
}

private struct HomeView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                NavigationLink(value: Bridge.Mode.real) {
                    ModeCard(
                        title: "真实模式",
                        detail: "真正出门导航时用。只用真的 ESP32 和 iPhone 的真实 GPS，不能模拟。",
                        systemImage: "figure.walk",
                        tint: .green
                    )
                }
                NavigationLink(value: Bridge.Mode.test) {
                    ModeCard(
                        title: "测试模式",
                        detail: "开发和调试用。可以手动输入目的地、试听路线语音、用 iPhone 摄像头识别、使用 Xcode 的模拟位置，查看详细记录。",
                        systemImage: "wrench.and.screwdriver",
                        tint: .orange
                    )
                }
            }
            .buttonStyle(.plain)  // 不要把卡片里的文字染成链接的蓝色
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("NavAid")
    }
}

private struct ModeCard: View {
    let title: String
    let detail: String
    let systemImage: String
    let tint: Color

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: systemImage)
                .font(.system(size: 32, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 48)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.title2.bold())
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 20).fill(Color(.secondarySystemGroupedBackground)))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(tint.opacity(0.4), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    ContentView()
}
