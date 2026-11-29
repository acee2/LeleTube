import Foundation

/// The same transcript youtube.com shows with "Show transcript":
/// /next gives the transcript panel's params, /get_transcript returns the timed lines
/// plus the list of available languages.
enum TranscriptService {
    struct Language: Hashable, Identifiable {
        let title: String
        let params: String
        let selected: Bool
        var id: String { params }
    }

    struct Result {
        let cues: [CaptionCue]
        let languages: [Language]
    }

    private static let clientVersion = "2.20251120.01.00"

    private static func context() -> [String: Any] {
        ["client": [
            "clientName": "WEB",
            "clientVersion": clientVersion,
            "hl": Locale.current.language.languageCode?.identifier ?? "en",
            "gl": Locale.current.region?.identifier ?? "US"
        ]]
    }

    private static func post(_ endpoint: String, body: [String: Any]) async throws -> Any {
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "X-YouTube-Client-Name")
        req.setValue(clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        req.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: req)
        return try JSONSerialization.jsonObject(with: data)
    }

    /// Transcript in the default language, or in the language whose `params` you pass.
    static func fetch(videoId: String, params: String? = nil) async throws -> Result {
        var p = params
        if p == nil {
            let next = try await post("next", body: ["context": context(), "videoId": videoId])
            p = findValue(forKey: "getTranscriptEndpoint", in: next)
                .flatMap { ($0 as? [String: Any])?["params"] as? String }
        }
        guard let p else { throw TranscriptError.notAvailable }
        let json = try await post("get_transcript", body: ["context": context(), "params": p])

        var cues: [CaptionCue] = []
        for seg in findAll(forKey: "transcriptSegmentRenderer", in: json) {
            guard let d = seg as? [String: Any] else { continue }
            let start = Double(d["startMs"] as? String ?? "") ?? 0
            let end = Double(d["endMs"] as? String ?? "") ?? start + 2000
            let runs = ((d["snippet"] as? [String: Any])?["runs"] as? [[String: Any]]) ?? []
            var text = runs.compactMap { $0["text"] as? String }.joined()
            if text.isEmpty, let simple = (d["snippet"] as? [String: Any])?["simpleText"] as? String { text = simple }
            text = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            cues.append(CaptionCue(start: start / 1000, end: max(end, start + 300) / 1000, text: text))
        }

        var langs: [Language] = []
        if let menu = findValue(forKey: "sortFilterSubMenuRenderer", in: json) as? [String: Any],
           let items = menu["subMenuItems"] as? [[String: Any]] {
            for item in items {
                guard let title = item["title"] as? String,
                      let cont = findValue(forKey: "continuation", in: item["continuation"] ?? [:]) as? String
                        ?? ((item["continuation"] as? [String: Any])?["reloadContinuationData"] as? [String: Any])?["continuation"] as? String
                else { continue }
                langs.append(Language(title: title, params: cont, selected: item["selected"] as? Bool ?? false))
            }
        }
        guard !cues.isEmpty else { throw TranscriptError.notAvailable }
        return Result(cues: cues.sorted { $0.start < $1.start }, languages: langs)
    }

    // MARK: JSON helpers (the response is deeply nested and changes shape often)

    static func findValue(forKey key: String, in obj: Any) -> Any? {
        if let d = obj as? [String: Any] {
            if let v = d[key] { return v }
            for v in d.values { if let f = findValue(forKey: key, in: v) { return f } }
        } else if let a = obj as? [Any] {
            for v in a { if let f = findValue(forKey: key, in: v) { return f } }
        }
        return nil
    }

    static func findAll(forKey key: String, in obj: Any) -> [Any] {
        var out: [Any] = []
        func walk(_ o: Any) {
            if let d = o as? [String: Any] {
                if let v = d[key] { out.append(v) }
                for (k, v) in d where k != key { walk(v) }
            } else if let a = o as? [Any] {
                a.forEach(walk)
            }
        }
        walk(obj)
        return out
    }
}

enum TranscriptError: LocalizedError {
    case notAvailable
    var errorDescription: String? { String(localized: "This video has no transcript.") }
}
