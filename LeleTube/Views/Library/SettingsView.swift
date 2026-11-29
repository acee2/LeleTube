import SwiftUI

struct SettingsView: View {
    @AppStorage(Prefs.defaultQualityKey) private var defaultQuality = 0
    @AppStorage(Prefs.downloadDestinationKey) private var destination = DownloadDestination.ask.rawValue
    @AppStorage(Prefs.autoplayKey) private var autoplay = true
    @AppStorage(Prefs.backgroundPlayKey) private var backgroundPlay = true
    @AppStorage(Prefs.autoStartKey) private var autoStart = true
    @AppStorage(Prefs.audioLanguageKey) private var audioLanguage = ""
    @AppStorage(Prefs.subtitlesKey) private var subtitles = ""

    private let languages = ["it", "en", "es", "fr", "de", "pt", "ja", "ko", "hi", "ar", "ru", "zh"]
    private func name(_ code: String) -> String {
        (Locale.current.localizedString(forLanguageCode: code) ?? code).capitalized
    }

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
            Section {
                Picker("Audio language", selection: $audioLanguage) {
                    Text("iPhone language").tag("")
                    ForEach(languages, id: \.self) { Text(name($0)).tag($0) }
                }
                Picker("Subtitles", selection: $subtitles) {
                    Text("Off").tag("")
                    ForEach(languages, id: \.self) { Text(name($0)).tag($0) }
                }
            } header: {
                Text("Language")
            } footer: {
                Text("Dubbed videos (for example the big creators who publish in many languages) play in this language when available.")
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
