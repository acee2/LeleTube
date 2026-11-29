import Foundation
import SwiftUI

enum DownloadDestination: String, CaseIterable, Identifiable {
    case ask, photos, files
    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .ask: return "Ask every time"
        case .photos: return "Photos"
        case .files: return "Files app"
        }
    }
}

/// User preferences (persisted with @AppStorage).
enum Prefs {
    static let defaultQualityKey = "pref.defaultQuality"      // 0 = auto, otherwise max height
    static let downloadDestinationKey = "pref.downloadDestination"
    static let autoplayKey = "pref.autoplay"
    static let backgroundPlayKey = "pref.backgroundPlay"
    static let playbackSpeedKey = "pref.playbackSpeed"
    static let autoStartKey = "pref.autoStart"
    static let audioLanguageKey = "pref.audioLanguage"     // "" = iPhone language
    static let subtitlesKey = "pref.subtitles"             // "" = off, otherwise language code
    static var autoStart: Bool { UserDefaults.standard.object(forKey: autoStartKey) as? Bool ?? true }

    static var defaultQuality: Int { UserDefaults.standard.integer(forKey: defaultQualityKey) }
    static var backgroundPlay: Bool { UserDefaults.standard.object(forKey: backgroundPlayKey) as? Bool ?? true }
    static var autoplay: Bool { UserDefaults.standard.object(forKey: autoplayKey) as? Bool ?? true }
    static var downloadDestination: DownloadDestination {
        DownloadDestination(rawValue: UserDefaults.standard.string(forKey: downloadDestinationKey) ?? "") ?? .ask
    }
}
