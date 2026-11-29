import Foundation
import CryptoKit
import YouTubeKit

/// One of the signed-in user's own uploads, including private and unlisted ones.
struct CreatorVideo: Identifiable, Hashable {
    enum Privacy: String {
        case `public`, unlisted, `private`, scheduled, unknown
    }
    let id: String
    let title: String
    let thumbnail: URL?
    let lengthSeconds: Int?
    let privacy: Privacy
    let published: Date?
    let views: String?

    @MainActor var asYTVideo: YTVideo {
        YTVideo(videoId: id,
                title: title,
                channel: AppState.shared.accountChannelId.map {
                    YTLittleChannelInfos(channelId: $0, name: AppState.shared.accountName,
                                         thumbnails: AppState.shared.accountAvatar.map { [YTThumbnail(url: $0)] } ?? [])
                },
                viewCount: views,
                timeLength: lengthSeconds.map { CleanPlayerView.format(Double($0)) },
                thumbnails: thumbnail.map { [YTThumbnail(url: $0)] } ?? [])
    }
}

enum CreatorError: LocalizedError {
    case notSignedIn, noChannel, http(Int), api(String)
    var errorDescription: String? {
        switch self {
        case .notSignedIn: return String(localized: "Sign in to see your videos.")
        case .noChannel: return String(localized: "Couldn't find your channel.")
        case .http(let c): return String(localized: "YouTube Studio answered with an error (\(c)).")
        case .api(let m): return m
        }
    }
}

/// Talks to the same API YouTube Studio uses, with the user's session cookies.
@MainActor
enum CreatorService {
    private static let origin = "https://studio.youtube.com"

    static func listVideos(pageToken: String? = nil) async throws -> (videos: [CreatorVideo], next: String?) {
        let app = AppState.shared
        guard app.isLoggedIn else { throw CreatorError.notSignedIn }
        if app.accountChannelId == nil { await app.refreshAccount() }
        guard let channelId = app.accountChannelId else { throw CreatorError.noChannel }
        let cookies = app.model.cookies

        var body: [String: Any] = [
            "filter": ["and": ["operands": [
                ["channelIdIs": ["value": channelId]],
                ["videoOriginIs": ["value": "VIDEO_ORIGIN_UPLOAD"]]
            ]]],
            "order": "VIDEO_ORDER_DISPLAY_TIME_DESC",
            "pageSize": 30,
            "mask": [
                "channelId": true, "videoId": true, "lengthSeconds": true, "title": true,
                "thumbnailDetails": ["all": true], "privacy": true, "status": true,
                "timePublishedSeconds": true, "timeCreatedSeconds": true,
                "metrics": ["all": true]
            ],
            "context": [
                "client": [
                    "clientName": 62,
                    "clientVersion": "1.20251119.02.00",
                    "hl": Locale.current.language.languageCode?.identifier ?? "en",
                    "gl": Locale.current.region?.identifier ?? "US"
                ],
                "request": ["returnLogEntry": true, "internalExperimentFlags": []],
                "user": [
                    "delegationContext": [
                        "externalChannelId": channelId,
                        "roleType": ["channelRoleType": "CREATOR_CHANNEL_ROLE_TYPE_OWNER"]
                    ]
                ]
            ]
        ]
        if let pageToken { body["pageToken"] = pageToken }

        var req = URLRequest(url: URL(string: "\(origin)/youtubei/v1/creator/list_creator_videos?alt=json&prettyPrint=false")!)
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(cookies, forHTTPHeaderField: "Cookie")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        req.setValue(origin, forHTTPHeaderField: "X-Origin")
        req.setValue(origin + "/", forHTTPHeaderField: "Referer")
        req.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        req.setValue("62", forHTTPHeaderField: "X-YouTube-Client-Name")
        req.setValue("1.20251119.02.00", forHTTPHeaderField: "X-YouTube-Client-Version")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        if let auth = authorization(cookies: cookies) { req.setValue(auth, forHTTPHeaderField: "Authorization") }

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200...299).contains(code) else {
            if let err = json["error"] as? [String: Any], let msg = err["message"] as? String { throw CreatorError.api(msg) }
            throw CreatorError.http(code)
        }
        let list = (json["videos"] as? [[String: Any]] ?? []).compactMap(parse)
        return (list, json["nextPageToken"] as? String)
    }

    private static func parse(_ v: [String: Any]) -> CreatorVideo? {
        guard let id = v["videoId"] as? String else { return nil }
        let thumbs = ((v["thumbnailDetails"] as? [String: Any])?["thumbnails"] as? [[String: Any]]) ?? []
        let thumbURL = (thumbs.last?["url"] as? String).flatMap(URL.init(string:))
            ?? URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")
        let privacyRaw = (v["privacy"] as? String ?? "").uppercased()
        let statusRaw = (v["status"] as? String ?? "").uppercased()
        let privacy: CreatorVideo.Privacy
        if statusRaw.contains("SCHEDULED") { privacy = .scheduled }
        else if privacyRaw.contains("PRIVATE") { privacy = .private }
        else if privacyRaw.contains("UNLISTED") { privacy = .unlisted }
        else if privacyRaw.contains("PUBLIC") { privacy = .public }
        else { privacy = .unknown }
        let ts = (v["timePublishedSeconds"] as? String).flatMap(Double.init)
            ?? (v["timeCreatedSeconds"] as? String).flatMap(Double.init)
        let views = ((v["metrics"] as? [String: Any])?["viewCount"] as? String).map { "\($0) " + String(localized: "views") }
        return CreatorVideo(id: id,
                            title: v["title"] as? String ?? "",
                            thumbnail: thumbURL,
                            lengthSeconds: (v["lengthSeconds"] as? String).flatMap(Int.init),
                            privacy: privacy,
                            published: ts.map { Date(timeIntervalSince1970: $0) },
                            views: views)
    }

    private static func authorization(cookies: String) -> String? {
        var jar: [String: String] = [:]
        for part in cookies.split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if kv.count == 2 { jar[String(kv[0])] = String(kv[1]) }
        }
        guard let sapisid = jar["SAPISID"] ?? jar["__Secure-3PAPISID"] else { return nil }
        let ts = Int(Date().timeIntervalSince1970)
        func h(_ key: String) -> String {
            Insecure.SHA1.hash(data: Data("\(ts) \(key) \(origin)".utf8)).map { String(format: "%02x", $0) }.joined()
        }
        var out = "SAPISIDHASH \(ts)_\(h(sapisid))"
        if let p1 = jar["__Secure-1PAPISID"] { out += " SAPISID1PHASH \(ts)_\(h(p1))" }
        if let p3 = jar["__Secure-3PAPISID"] { out += " SAPISID3PHASH \(ts)_\(h(p3))" }
        return out
    }
}
