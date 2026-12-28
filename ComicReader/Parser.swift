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
        try await fetchHTMLWithFinalURL(url).html
    }

    /// Fetch a page and report where redirects actually landed. Relative
    /// image/chapter URLs must resolve against the final URL, not the
    /// requested one, or a redirect to another host/path breaks them all.
    static func fetchHTMLWithFinalURL(_ url: URL, referer: String? = nil)
        async throws -> (html: String, finalURL: URL) {
        var req = URLRequest(url: url)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                     forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        if let referer, !referer.isEmpty {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        req.timeoutInterval = 25
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "ComicReader", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "网页返回 HTTP \(http.statusCode)，可能需要登录或限制访问"])
        }
        let finalURL = resp.url ?? url
        let charset = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""
        if charset.lowercased().contains("gb") {
            let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            if let s = String(data: data, encoding: String.Encoding(rawValue: gb)) {
                return (s, finalURL)
            }
        }
        let html = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1) ?? ""
        return (html, finalURL)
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

    /// Author of a comic detail / chapter page, if the page states one:
    /// meta author tags first, then 「作者：XXX」style text. Nil if unknown.
    static func author(_ html: String) -> String? {
        for key in ["author", "article:author", "dc.creator", "og:author", "twitter:creator"] {
            let patterns = [
                "<meta[^>]+(?:property|name)=[\"']" + key + "[\"'][^>]+content=[\"']([^\"']+)[\"']",
                "<meta[^>]+content=[\"']([^\"']+)[\"'][^>]+(?:property|name)=[\"']" + key + "[\"']",
            ]
            for pat in patterns {
                if let m = regex(pat, in: html).first, let v = group(m, 1, in: html),
                   let a = cleanAuthor(decodeEntities(v)) { return a }
            }
        }
        let text = stripTags(html)
        let labels = ["漫画作者", "原作者", "作者", "原作", "作画", "Author", "author"]
        for label in labels {
            let pat = label + "\\s*[:：]\\s*([^\\s|/，,。;；、]{1,40})"
            if let m = regex(pat, in: text).first, let v = group(m, 1, in: text),
               let a = cleanAuthor(v) { return a }
        }
        return nil
    }
    static func cleanAuthor(_ raw: String) -> String? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Cut trailing page furniture that sometimes sticks to the name.
        for stop in ["更新", "状态", "类型", "分类", "简介", "最新章节", "连载", "完结", "人气", "收藏"] {
            if let r = t.range(of: stop) { t = String(t[..<r.lowerBound]) }
        }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n|/，,。;；、:：-—"))
        guard t.count >= 1, t.count <= 40 else { return nil }
        let generic = ["未知", "佚名", "无名", "管理员", "admin", "佚", "未知作者"]
        if generic.contains(t.lowercased()) { return nil }
        if t.contains("://") || t.contains("<") { return nil }
        return t
    }
    /// Parse 「[作者] 标题」「【作者】标题」「作者 - 标题」「作者《标题》」
    /// from a file / folder name. Returns the author and the cleaned title.
    static func authorFromName(_ raw: String) -> (author: String?, title: String) {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            "^\\[([^\\]]{1,30})\\]\\s*(.+)$",
            "^【([^】]{1,30})】\\s*(.+)$",
            "^\\(([^)]{1,30})\\)\\s*(.+)$",
            "^([^\\s《]{2,20})《(.+)》$",
            "^([^\\s\\-–—]{2,20})\\s+[-–—]\\s+(.+)$",
            "^([^\\s\\-–—]{2,20})\\s*—\\s*(.+)$",
        ]
        for pat in patterns {
            guard let m = regex(pat, in: t).first,
                  let aRaw = group(m, 1, in: t), let title = group(m, 2, in: t),
                  let a = cleanAuthor(aRaw) else { continue }
            // Don't mistake chapter/volume markers for an author.
            if a.range(of: "^第?[0-9一二三四五六七八九十百千]+[话話章回卷册集]?$",
                       options: .regularExpression) != nil { continue }
            let cleaned = title.trimmingCharacters(in: .whitespaces)
            if !cleaned.isEmpty { return (a, cleaned) }
        }
        return (nil, t)
    }

    static func metaImage(_ html: String, base: URL) -> String? {
        if let m = regex("<meta[^>]+property=[\"']og:image[\"'][^>]+content=[\"']([^\"']+)[\"']", in: html).first,
           let u = group(m, 1, in: html) { return URL(string: decodeEntities(u), relativeTo: base)?.absoluteString }
        return nil
    }

    // MARK: chapter page images

    /// Undo the escaping image URLs hide behind in scripts/JSON:
    /// `https:\/\/cdn…\/1.jpg`, `…\u0026sign=…`, `&amp;` etc.
    static func unescapeURLString(_ raw: String) -> String {
        var s = decodeEntities(raw)
        s = s.replacingOccurrences(of: "\\/", with: "/")
        // \uXXXX escapes (common for & and / in embedded JSON)
        if s.contains("\\u") {
            var out = ""
            var rest = Substring(s)
            while let r = rest.range(of: "\\\\u([0-9a-fA-F]{4})",
                                     options: .regularExpression) {
                out += rest[..<r.lowerBound]
                let hex = String(rest[r].dropFirst(2))
                if let code = UInt32(hex, radix: 16),
                   let scalar = UnicodeScalar(code) {
                    out.append(Character(scalar))
                }
                rest = rest[r.upperBound...]
            }
            out += rest
            s = out
        }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\"'"))
    }

    /// Resolve a possibly-relative / protocol-relative / unencoded image
    /// reference against the page URL. Returns nil for non-http(s) junk.
    static func resolveImageURL(_ raw: String, base: URL) -> URL? {
        var s = unescapeURLString(raw)
        if s.isEmpty || s.hasPrefix("data:") || s.hasPrefix("blob:")
            || s.hasPrefix("javascript:") { return nil }
        if s.hasPrefix("//") { s = (base.scheme ?? "https") + ":" + s }
        if let u = URL(string: s, relativeTo: base)?.absoluteURL,
           u.scheme == "http" || u.scheme == "https" { return u }
        // Spaces / non-ASCII in the path make URL(string:) fail; encode.
        let allowed = CharacterSet.urlFragmentAllowed
            .union(CharacterSet(charactersIn: ":/?#[]@!$&'()*+,;=%"))
        if let enc = s.addingPercentEncoding(withAllowedCharacters: allowed),
           let u = URL(string: enc, relativeTo: base)?.absoluteURL,
           u.scheme == "http" || u.scheme == "https" { return u }
        return nil
    }

    private static let imageExts = [".jpg", ".jpeg", ".png", ".webp", ".gif",
                                    ".avif", ".bmp", ".heic", ".heif"]
    private static func looksLikeImagePath(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        return imageExts.contains(where: { path.hasSuffix($0) })
    }
    private static func isFurniture(_ url: URL) -> Bool {
        // Site furniture, matched on path segments / file name so a legit
        // page under e.g. /iconic-comic/ is not thrown away.
        let path = url.path.lowercased()
        let file = url.lastPathComponent.lowercased()
        let badFiles = ["logo", "icon", "avatar", "banner", "qrcode", "qr-code",
                        "placeholder", "loading", "sprite", "favicon",
                        "blank", "spacer", "pixel", "thumb-default"]
        if badFiles.contains(where: { file.hasPrefix($0) }) { return true }
        let badDirs = ["/ads/", "/ad/", "/avatar/", "/avatars/", "/emoji/",
                       "/emoticon/", "/qrcode/"]
        return badDirs.contains(where: { path.contains($0) })
    }

    /// Largest candidate from a srcset value (`url 800w, url2 1600w` or
    /// `url 1x, url2 2x`). URLs containing commas survive: candidates are
    /// split on commas that are followed by a new URL-ish token.
    static func bestSrcsetCandidate(_ srcset: String) -> String? {
        var best: (url: String, score: Double)? = nil
        for part in srcset.components(separatedBy: ",") {
            let tokens = part.trimmingCharacters(in: .whitespaces)
                .split(separator: " ").map(String.init)
            guard let first = tokens.first, !first.isEmpty else { continue }
            var score = 1.0
            if tokens.count > 1 {
                let d = tokens[1].lowercased()
                if d.hasSuffix("w"), let v = Double(d.dropLast()) { score = v }
                else if d.hasSuffix("x"), let v = Double(d.dropLast()) { score = v * 1000 }
            }
            if best == nil || score > best!.score { best = (first, score) }
        }
        return best?.url
    }

    /// Attribute value from a tag, quoted or unquoted.
    private static func attrValue(_ attr: String, in tag: String) -> String? {
        let patterns = ["\\b" + attr + "\\s*=\\s*[\"']([^\"']+)[\"']",
                        "\\b" + attr + "\\s*=\\s*([^\\s>\"']+)"]
        for pat in patterns {
            if let m = regex(pat, in: tag).first,
               let v = group(m, 1, in: tag), !v.isEmpty { return v }
        }
        return nil
    }

    static func chapterImages(_ html: String, base: URL) -> [String] {
        // Collect into an ordered, de-duplicated list. De-dupe on the FULL
        // URL: some CDNs serve every page from one path differing only in
        // the query (?page=1, ?page=2…), so stripping the query would
        // collapse the whole chapter into a single image.
        func collector() -> (add: (String?, Bool) -> Void, urls: () -> [String]) {
            var urls: [String] = []
            var seen = Set<String>()
            let add: (String?, Bool) -> Void = { raw, requireExt in
                guard let raw,
                      let u = resolveImageURL(raw, base: base) else { return }
                if requireExt && !looksLikeImagePath(u) { return }
                if isFurniture(u) { return }
                guard !seen.contains(u.absoluteString) else { return }
                seen.insert(u.absoluteString)
                urls.append(u.absoluteString)
            }
            return (add, { urls })
        }

        // 1) <img> / <picture><source> tags, incl. lazy-load attributes,
        //    srcset (largest), and noscript fallbacks. Extensionless CDN
        //    URLs are accepted here: an <img> on a chapter page is a page.
        let imgBox = collector()
        func scanImgTags(_ text: String) {
            for m in regex("<img\\b[^>]*>", in: text) {
                guard let tag = group(m, 0, in: text) else { continue }
                // Skip 1x1 tracking pixels.
                if let w = attrValue("width", in: tag), let wn = Double(w), wn <= 2,
                   let h = attrValue("height", in: tag), let hn = Double(h), hn <= 2 {
                    continue
                }
                var picked: String? = nil
                for attr in ["data-original", "data-src", "data-lazy-src",
                             "data-lazy", "data-echo", "data-url", "data-image",
                             "data-pic", "data-full", "original-src"] {
                    if let v = attrValue(attr, in: tag),
                       !v.hasPrefix("data:"),
                       let u = resolveImageURL(v, base: base), !isFurniture(u) {
                        picked = v; break
                    }
                }
                if picked == nil {
                    for attr in ["data-srcset", "srcset"] {
                        if let v = attrValue(attr, in: tag),
                           let best = bestSrcsetCandidate(v) {
                            picked = best; break
                        }
                    }
                }
                if picked == nil, let v = attrValue("src", in: tag),
                   !v.hasPrefix("data:") { picked = v }
                imgBox.add(picked, false)
            }
            for m in regex("<source\\b[^>]*>", in: text) {
                guard let tag = group(m, 0, in: text) else { continue }
                for attr in ["data-srcset", "srcset", "src"] {
                    if let v = attrValue(attr, in: tag) {
                        imgBox.add(attr.hasSuffix("srcset")
                                   ? bestSrcsetCandidate(v) : v, false)
                        break
                    }
                }
            }
        }
        scanImgTags(html)
        // Some sites entity-escape the noscript fallback markup.
        if html.contains("&lt;img") || html.contains("&lt;source") {
            let unescaped = html
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
            scanImgTags(unescaped)
        }
        let imgURLs = imgBox.urls()

        // 2) Image lists embedded in scripts / JSON, e.g.
        //    var chapterImages = ["https://…/1.jpg", …],
        //    "urls": ["/uploads/…/1.jpg", …], escaped slashes included.
        //    Always scanned: a chapter page can easily carry 3+ furniture
        //    <img> tags (cover, recommendations) while the real pages live
        //    only in a script array.
        let scriptBox = collector()
        let quotedImage = "[\"']((?:https?:)?//[^\"'\\s<>]+|/[^\"'\\s<>]+|"
            + "[A-Za-z0-9_][^\"'\\s<>]*?\\.(?:jpg|jpeg|png|webp|gif|avif|bmp|heic|heif)"
            + "(?:\\?[^\"'\\s<>]*)?)[\"']"
        for m in regex("<script\\b[^>]*>(.*?)</script>", in: html) {
            guard let rawBody = group(m, 1, in: html) else { continue }
            // `https:\/\/cdn…` must be unescaped before it can match at all.
            let body = rawBody.replacingOccurrences(of: "\\/", with: "/")
            for im in regex(quotedImage, in: body) {
                scriptBox.add(group(im, 1, in: body), true)
            }
        }
        // JSON blobs outside <script> (application/json, data attributes…)
        // and inline style backgrounds, only as a further fallback source.
        let looseBox = collector()
        let unescapedHTML = html.replacingOccurrences(of: "\\/", with: "/")
        for m in regex(quotedImage, in: unescapedHTML) {
            looseBox.add(group(m, 1, in: unescapedHTML), true)
        }
        for m in regex("url\\(\\s*[\"']?([^\"')]+)[\"']?\\s*\\)", in: html) {
            looseBox.add(group(m, 1, in: html), true)
        }
        let scriptURLs = scriptBox.urls()
        let looseURLs = looseBox.urls()

        // A script array with several pages is the chapter list and beats
        // whatever <img> furniture the page carries; otherwise prefer the
        // visible <img> pages, then any loose URLs found.
        if scriptURLs.count >= 3 && scriptURLs.count >= imgURLs.count {
            return scriptURLs
        }
        if imgURLs.count >= 3 { return imgURLs }
        if scriptURLs.count > imgURLs.count { return scriptURLs }
        if !imgURLs.isEmpty { return imgURLs }
        return looseURLs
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
