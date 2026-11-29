import Foundation
import YouTubeKit

/// Remembers where you stopped each video (last 500 videos).
enum ResumeStore {
    private static let key = "resume.positions"
    private struct Entry: Codable { var t: Double; var d: Double; var at: Date }

    private static var all: [String: Entry] {
        get {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let dict = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [:] }
            return dict
        }
        set {
            var dict = newValue
            if dict.count > 500 {
                for k in dict.sorted(by: { $0.value.at < $1.value.at }).prefix(dict.count - 500).map(\.key) { dict[k] = nil }
            }
            if let data = try? JSONEncoder().encode(dict) { UserDefaults.standard.set(data, forKey: key) }
        }
    }

    static func save(videoId: String, time: Double, duration: Double) {
        guard time.isFinite, duration.isFinite, duration > 0 else { return }
        var dict = all
        if time < 5 || time > duration - 15 {
            dict[videoId] = nil          // barely started or finished: start over next time
        } else {
            dict[videoId] = Entry(t: time, d: duration, at: Date())
        }
        all = dict
    }

    static func position(videoId: String) -> Double? { all[videoId]?.t }

    /// 0…1 watched fraction, for the red bar under thumbnails.
    static func progress(videoId: String) -> Double? {
        guard let e = all[videoId], e.d > 0 else { return nil }
        return min(1, e.t / e.d)
    }

    static func clear(videoId: String) {
        var dict = all
        dict[videoId] = nil
        all = dict
    }
}

/// Local "play next" queue, kept across launches.
@MainActor
final class QueueStore: ObservableObject {
    static let shared = QueueStore()
    private static let key = "queue.videos"

    @Published private(set) var videos: [YTVideo] = [] {
        didSet {
            if let data = try? JSONEncoder().encode(videos) { UserDefaults.standard.set(data, forKey: Self.key) }
        }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let list = try? JSONDecoder().decode([YTVideo].self, from: data) {
            videos = list
        }
    }

    func contains(_ v: YTVideo) -> Bool { videos.contains { $0.videoId == v.videoId } }

    func add(_ v: YTVideo) {
        guard !contains(v) else { return }
        videos.append(v)
        Haptics.success()
    }

    func addNext(_ v: YTVideo) {
        videos.removeAll { $0.videoId == v.videoId }
        videos.insert(v, at: 0)
        Haptics.success()
    }

    func remove(_ v: YTVideo) { videos.removeAll { $0.videoId == v.videoId } }
    func remove(atOffsets o: IndexSet) { videos.remove(atOffsets: o) }
    func move(fromOffsets s: IndexSet, toOffset d: Int) { videos.move(fromOffsets: s, toOffset: d) }
    func clear() { videos = [] }

    func popFirst() -> YTVideo? {
        guard !videos.isEmpty else { return nil }
        return videos.removeFirst()
    }
}

/// Dislike counts from the community Return YouTube Dislike API (YouTube hides them).
enum DislikeService {
    struct Votes: Decodable { let likes: Int?; let dislikes: Int? }

    static func votes(videoId: String) async -> Votes? {
        guard let url = URL(string: "https://returnyoutubedislikeapi.com/votes?videoId=\(videoId)") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return nil }
        return try? JSONDecoder().decode(Votes.self, from: data)
    }

    static func short(_ n: Int) -> String {
        n.formatted(.number.notation(.compactName))
    }
}
