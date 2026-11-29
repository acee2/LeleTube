import Foundation

struct CaptionCue: Hashable {
    let start: Double
    let end: Double
    let text: String
}

/// Reads YouTube's timed text in its native "json3" format (what youtube.com uses),
/// so timings and auto-generated captions come out right.
enum CaptionLoader {
    static func translatedURL(_ url: URL, to lang: String) -> URL? {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        c.queryItems = (c.queryItems ?? []).filter { $0.name != "tlang" } + [URLQueryItem(name: "tlang", value: lang)]
        return c.url
    }

    static func json3URL(_ url: URL) -> URL {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        c.queryItems = (c.queryItems ?? []).filter { $0.name != "fmt" } + [URLQueryItem(name: "fmt", value: "json3")]
        return c.url ?? url
    }

    static func load(_ url: URL) async throws -> [CaptionCue] {
        var req = URLRequest(url: json3URL(url))
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: req)
        return parse(data)
    }

    static func parse(_ data: Data) -> [CaptionCue] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let events = json["events"] as? [[String: Any]] else { return [] }
        var raw: [(start: Double, end: Double, text: String)] = []
        for e in events {
            guard let segs = e["segs"] as? [[String: Any]] else { continue }
            if (e["aAppend"] as? Int) == 1 { continue }     // auto-captions' rolling "append" duplicates
            let text = segs.compactMap { $0["utf8"] as? String }.joined()
                .replacingOccurrences(of: "\u{200B}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let start = Double(e["tStartMs"] as? Int ?? 0) / 1000
            let dur = Double(e["dDurationMs"] as? Int ?? 2000) / 1000
            raw.append((start, start + max(dur, 0.3), text))
        }
        raw.sort { $0.start < $1.start }
        // Auto-generated captions overlap (two rolling lines): end each cue when the next begins.
        var cues: [CaptionCue] = []
        for (i, r) in raw.enumerated() {
            var end = r.end
            if i + 1 < raw.count { end = min(end, raw[i + 1].start) }
            if end <= r.start { end = r.start + 0.3 }
            cues.append(CaptionCue(start: r.start, end: end, text: r.text))
        }
        return cues
    }

    /// Binary search for the cue showing at time t.
    static func cue(in cues: [CaptionCue], at t: Double) -> String? {
        var lo = 0, hi = cues.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].start <= t { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard found >= 0, t < cues[found].end else { return nil }
        return cues[found].text
    }
}
