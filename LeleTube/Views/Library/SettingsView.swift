import SwiftUI

struct SettingsView: View {
    @AppStorage(Prefs.defaultQualityKey) private var defaultQuality = 0
    @AppStorage(Prefs.downloadDestinationKey) private var destination = DownloadDestination.ask.rawValue
    @AppStorage(Prefs.autoplayKey) private var autoplay = true
    @AppStorage(Prefs.backgroundPlayKey) private var backgroundPlay = true
    @AppStorage(Prefs.autoStartKey) private var autoStart = true

    var body: some View {
        Form {
            Section("Playback") {
                Picker("Default quality", selection: $defaultQuality) {
                    Text("Auto (best)").tag(0)
                    Text("1080p").tag(1080)
                    Text("720p").tag(720)
                    Text("480p").tag(480)
                    Text("360p").tag(360)
                }
                Toggle("Start videos automatically", isOn: $autoStart)
                Toggle("Autoplay next video", isOn: $autoplay)
                Toggle("Background play", isOn: $backgroundPlay)
            }
            Section("Downloads") {
                Picker("Save downloads to", selection: $destination) {
                    ForEach(DownloadDestination.allCases) { d in
                        Text(d.label).tag(d.rawValue)
                    }
                }
            }
            Section {
                LabeledContent("Ads", value: String(localized: "None, ever"))
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
            } footer: {
                Text("LeleTube is an unofficial client and is not affiliated with YouTube or Google.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(LeleBackground())
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}
