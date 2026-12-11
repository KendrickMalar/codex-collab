import SwiftUI

/// 窓の設定（UserDefaults）。
enum AppSettings {
    /// 「作業が始まったら前に出す」。既定は ON。
    static let bringToFrontKey = "bringToFront"

    static var bringToFront: Bool {
        UserDefaults.standard.object(forKey: bringToFrontKey) as? Bool ?? true
    }
}

/// 設定の窓（⌘,）。
struct SettingsView: View {
    @AppStorage(AppSettings.bringToFrontKey) private var bringToFront = true

    var body: some View {
        Form {
            Toggle("作業が始まったら前に出す", isOn: $bringToFront)
            Text("codex が作業を始めたとき、この窓をほかの窓より前に出します。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 360)
    }
}
