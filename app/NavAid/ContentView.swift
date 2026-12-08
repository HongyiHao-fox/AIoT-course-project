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

    // For simulator testing, launch with -startMode real or -startMode test to open a mode directly.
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
                        title: "Real Mode",
                        detail: "For actual navigation outdoors. Uses only the real ESP32 and the iPhone's real GPS; no simulation.",
                        systemImage: "figure.walk",
                        tint: .green
                    )
                }
                NavigationLink(value: Bridge.Mode.test) {
                    ModeCard(
                        title: "Test Mode",
                        detail: "For development and debugging. Enter a destination manually, preview route speech, detect obstacles with the iPhone camera, use Xcode's simulated location, and view detailed logs.",
                        systemImage: "wrench.and.screwdriver",
                        tint: .orange
                    )
                }
            }
            .buttonStyle(.plain)              // Keep card text from being styled as a blue link.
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
