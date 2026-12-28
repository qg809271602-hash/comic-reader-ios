import Foundation

enum Fetcher {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    static func normalize(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if !s.contains("://") { s = "https://" + s }
        return URL(string: s)
    }

    static func fetchHTML(_ url: URL) async throws -> String {
        var req = URLRequest(url: url)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 25
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "ComicReader", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "网页返回 HTTP \(http.statusCode)，可能需要登录或限制访问"])
        }
        let charset = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""
        if charset.lowercased().contains("gb") {
            let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            if let s = String(data: data, encoding: String.Encoding(rawValue: gb)) { return s }
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1) ?? ""
    }
}

struct FoundLink {
    var url: URL
    var text: String
    var cover: String?
}

enum LinkKind { case comic, chapter, listing, skip }

enum Parser {
    static func regex(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }
    static func group(_ m: NSTextCheckingResult, _ i: Int, in text: String) -> String? {
        guard i < m.numberOfRanges, let r = Range(m.range(at: i), in: text) else { return nil }
        return String(text[r])
    }
    static func decodeEntities(_ s: String) -> String {
        var out = s
        let map = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&nbsp;": " "]
        for (k, v) in map { out = out.replacingOccurrences(of: k, with: v) }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func stripTags(_ s: String) -> String {
        let noTags = s.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        return decodeEntities(noTags).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func pageTitle(_ html: String) -> String {
        if let m = regex("<meta[^>]+property=[\"']og:title[\"'][^>]+content=[\"']([^\"']+)[\"']", in: html).first,
           let t = group(m, 1, in: html), !t.isEmpty { return cleanTitle(decodeEntities(t)) }
        if let m = regex("<h1[^>]*>(.*?)</h1>", in: html).first,
           let t = group(m, 1, in: html) { let c = cleanTitle(stripTags(t)); if !c.isEmpty { return c } }
        if let m = regex("<title[^>]*>(.*?)</title>", in: html).first,
           let t = group(m, 1, in: html) { return cleanTitle(stripTags(t)) }
        return "未命名漫画"
    }
    static func cleanTitle(_ raw: String) -> String {
        var t = raw
        for sep in [" - ", " | ", " _ ", "—", "–"] {
            if let r = t.range(of: sep) { t = String(t[..<r.lowerBound]) }
        }
        t = t.replacingOccurrences(of: "(免费|在线|漫画|阅读|最新章节|全集|完结)$", with: "", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespaces)
    }
    /// The site's own name (og:site_name / application-name / <title>),
    /// so crawled sites show e.g. 「包子漫画」instead of just the domain.
    static func siteName(_ html: String, host: String?, allowTitleFallback: Bool = true) -> String? {
        func meta(_ key: String) -> String? {
            let patterns = [
                "<meta[^>]+(?:property|name)=[\"']" + key + "[\"'][^>]+content=[\"']([^\"']+)[\"']",
                "<meta[^>]+content=[\"']([^\"']+)[\"'][^>]+(?:property|name)=[\"']" + key + "[\"']",
            ]
            for pat in patterns {
                if let m = regex(pat, in: html).first, let v = group(m, 1, in: html) {
                    let name = cleanSiteName(decodeEntities(v))
                    if let name, name != host { return name }
                }
            }
            return nil
        }
        if let n = meta("og:site_name") { return n }
        if let n = meta("application-name") { return n }
        // <title> fallback only on the start/home page, otherwise a comic
        // detail page title would be mistaken for the site name.
        guard allowTitleFallback, let m = regex("<title[^>]*>(.*?)</title>", in: html).first,
              let t = group(m, 1, in: html) else { return nil }
        // Titles look like 「站名 - 免费在线漫画」or「首页 | 站名」: split and
        // drop generic slogan segments, prefer one that sounds like a site.
        let generic = ["首页", "主页", "免费漫画", "在线漫画", "漫画阅读", "在线阅读",
                       "最新章节", "漫画全集", "免费在线阅读", "手机版", "官网"]
        var segments: [String] = []
        for part in stripTags(t).components(separatedBy: CharacterSet(charactersIn: "-|_—–·")) {
            if let name = cleanSiteName(part), name != host,
               !generic.contains(name) { segments.append(name) }
        }
        if let hit = segments.first(where: {
            $0.contains("漫画") || $0.contains("漫畫") || $0.lowercased().contains("comic")
                || $0.lowercased().contains("manga")
        }) { return hit }
        return segments.first
    }
    static func cleanSiteName(_ raw: String) -> String? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        // Strip trailing slogan words but keep 漫画 itself (often part of the name).
        t = t.replacingOccurrences(of: "(免费|在线阅读|最新章节|全集|完结|手机版|官网)+$",
                                   with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard t.count >= 2, t.count <= 30 else { return nil }
        // Reject things that are really just a domain / URL.
        if t.contains("://") || t.range(of: "^[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$",
                                         options: .regularExpression) != nil { return nil }
        return t
    }

    static func metaImage(_ html: String, base: URL) -> String? {
        if let m = regex("<meta[^>]+property=[\"']og:image[\"'][^>]+content=[\"']([^\"']+)[\"']", in: html).first,
           let u = group(m, 1, in: html) { return URL(string: decodeEntities(u), relativeTo: base)?.absoluteString }
        return nil
    }

    // MARK: chapter page images
    static func chapterImages(_ html: String, base: URL) -> [String] {
        var urls: [String] = []
        var seen = Set<String>()
        func add(_ raw: String?) {
            guard var s = raw else { return }
            s = decodeEntities(s)
            if s.hasPrefix("//") { s = (base.scheme ?? "https") + ":" + s }
            guard let u = URL(string: s, relativeTo: base)?.absoluteURL else { return }
            let lower = u.absoluteString.lowercased()
            let exts = [".jpg", ".jpeg", ".png", ".webp", ".gif", ".avif"]
            guard exts.contains(where: { lower.contains($0) }) else { return }
            let bad = ["logo", "icon", "avatar", "banner", "qrcode", "qr-code", "ads/", "/ad/", "placeholder", "loading", "sprite", "favicon"]
            guard !bad.contains(where: { lower.contains($0) }) else { return }
            let key = u.absoluteString.components(separatedBy: "?").first ?? u.absoluteString
            guard !seen.contains(key) else { return }
            seen.insert(key); urls.append(u.absoluteString)
        }
        for m in regex("<img[^>]+>", in: html) {
            guard let tag = group(m, 0, in: html) else { continue }
            var picked: String? = nil
            for attr in ["data-original", "data-src", "data-lazy-src", "data-echo", "src"] {
                if let am = regex("\(attr)=[\"']([^\"']+)[\"']", in: tag).first,
                   let v = group(am, 1, in: tag), !v.hasPrefix("data:") { picked = v; break }
            }
            if picked == nil, let sm = regex("srcset=[\"']([^\"']+)[\"']", in: tag).first,
               let v = group(sm, 1, in: tag) {
                picked = v.split(separator: ",").last?.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init)
            }
            add(picked)
        }
        if urls.count < 3 {   // images hidden in scripts
            for m in regex("[\"'](https?://[^\"' ]+\\.(?:jpg|jpeg|png|webp|gif|avif)[^\"' ]*)[\"']", in: html) {
                add(group(m, 1, in: html))
            }
        }
        return urls
    }

    // MARK: links
    static func links(_ html: String, base: URL) -> [FoundLink] {
        var out: [FoundLink] = []
        for m in regex("<a[^>]+href=[\"']([^\"'#]+)[\"'][^>]*>(.*?)</a>", in: html) {
            guard let href = group(m, 1, in: html), let inner = group(m, 2, in: html) else { continue }
            let h = decodeEntities(href)
            if h.hasPrefix("javascript:") || h.hasPrefix("mailto:") || h.hasPrefix("tel:") { continue }
            guard let u = URL(string: h, relativeTo: base)?.absoluteURL,
                  u.scheme == "http" || u.scheme == "https" else { continue }
            var cover: String? = nil
            if let im = regex("<img[^>]+(?:data-original|data-src|src)=[\"']([^\"']+)[\"']", in: inner).first,
               let v = group(im, 1, in: inner), !v.hasPrefix("data:") {
                cover = URL(string: decodeEntities(v), relativeTo: base)?.absoluteString
            }
            var text = stripTags(inner)
            if text.isEmpty, let tm = regex("title=[\"']([^\"']+)[\"']", in: group(m, 0, in: html) ?? "").first {
                text = decodeEntities(group(tm, 1, in: group(m, 0, in: html) ?? "") ?? "")
            }
            if text.isEmpty, let am = regex("alt=[\"']([^\"']+)[\"']", in: inner).first {
                text = decodeEntities(group(am, 1, in: inner) ?? "")
            }
            out.append(FoundLink(url: u, text: text, cover: cover))
        }
        return out
    }

    static func classify(_ link: FoundLink) -> LinkKind {
        let path = link.url.path.lowercased()
        let text = link.text
        let skipWords = ["login", "register", "signup", "search", "tag/", "author/", "user/", "member", "feedback", "about", "contact", "privacy", "rank", "history", "bookmark", "favorite", "collect"]
        if skipWords.contains(where: { path.contains($0) }) { return .skip }
        if link.url.query?.contains("s=") == true { return .skip }
        let chapterText = text.range(of: "第\\s*[0-9一二三四五六七八九十百千]+\\s*[话話章回节節]", options: .regularExpression) != nil
        let chapterPath = ["/chapter", "/episode", "-chapter-", "_chapter", "/read/", "/reading"].contains(where: { path.contains($0) })
        if chapterText || chapterPath { return .chapter }
        let comicSegs = ["comic", "manga", "manhua", "book", "series", "detail", "info", "cartoon", "novel", "work"]
        let segs = path.split(separator: "/").map(String.init)
        if segs.contains(where: { comicSegs.contains($0) }) && segs.count >= 2 { return .comic }
        if ["list", "category", "categories", "index", "page", "genre", "sort", "update", "library", "catalog"].contains(where: { segs.contains($0) }) { return .listing }
        if link.cover != nil && text.count >= 2 && text.count <= 60 && segs.count >= 1 { return .comic }
        if segs.count <= 2 { return .listing }
        return .skip
    }

    static func chapterNumber(_ title: String, url: String) -> Double? {
        if let m = regex("第\\s*([0-9]+(?:\\.[0-9]+)?)\\s*[话話章回节節]", in: title).first,
           let s = group(m, 1, in: title) { return Double(s) }
        if let m = regex("(?:chapter|episode|ch)[^0-9]*([0-9]+(?:\\.[0-9]+)?)", in: url.lowercased()).first,
           let s = group(m, 1, in: url.lowercased()) { return Double(s) }
        return nil
    }

    static func sortChapters(_ chapters: [Chapter]) -> [Chapter] {
        chapters.sorted {
            switch ($0.number, $1.number) {
            case let (a?, b?): return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return $0.title < $1.title
            }
        }
    }
}
