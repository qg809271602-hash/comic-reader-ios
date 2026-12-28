import Foundation
import SwiftUI
import Compression
import PDFKit
import Network

@MainActor
final class LibraryStore: ObservableObject {
    @Published var comics: [Comic] = []
    @Published var sites: [SiteCatalog] = []
    @Published var crawlStatus: String = ""
    @Published var isCrawling = false
    @Published var crawlProgress: Double = 0
    /// Unfinished crawl saved on disk (survives app kill); shown in SiteCrawlView.
    @Published var pendingCrawl: CrawlCheckpoint? = nil
    /// True while the running crawl is auto-paused waiting for the network.
    @Published var crawlWaitingNetwork = false
    /// True while the running crawl is paused by the user (never auto-resumes).
    @Published var crawlManuallyPaused = false

    // Web-import settings (edited in the 设置 sheet on the 网页导入 tab).
    static let crawlMaxPagesKey = "crawlMaxPages"
    static let crawlAutoResumeKey = "crawlAutoResumeAfterNetwork"
    var crawlMaxPagesSetting: Int {
        let v = UserDefaults.standard.integer(forKey: Self.crawlMaxPagesKey)
        return v > 0 ? v : 2000
    }
    var crawlAutoResumeSetting: Bool {
        UserDefaults.standard.object(forKey: Self.crawlAutoResumeKey) as? Bool ?? true
    }

    private var crawlCancelled = false
    private var networkAvailable = true
    private var networkRecoveredAt: Date? = nil
    private var pathMonitor: NWPathMonitor? = nil
    /// Set by the running crawl loop; snapshots its live state to disk.
    private var saveCheckpointNow: (() -> Void)? = nil

    private var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("library.json")
    }
    nonisolated static var localRoot: URL {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("local", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private var checkpointURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("crawl-checkpoint.json")
    }

    init() {
        load()
        pendingCrawl = loadCheckpoint()
        if let cp = pendingCrawl {
            crawlStatus = "有未完成的网页导入：\(cp.displayName)，已处理 \(cp.visited.count) 页，整理出 \(cp.catalog.count) 本目录，可继续或放弃"
        }
        startNetworkMonitor()
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                if ok && !self.networkAvailable { self.networkRecoveredAt = Date() }
                self.networkAvailable = ok
            }
        }
        monitor.start(queue: DispatchQueue(label: "comicreader.pathmonitor"))
        pathMonitor = monitor
    }

    private func loadCheckpoint() -> CrawlCheckpoint? {
        guard let data = try? Data(contentsOf: checkpointURL) else { return nil }
        return try? JSONDecoder().decode(CrawlCheckpoint.self, from: data)
    }
    private func writeCheckpoint(_ cp: CrawlCheckpoint) {
        pendingCrawl = cp
        if let data = try? JSONEncoder().encode(cp) {
            try? data.write(to: checkpointURL, options: .atomic)
        }
    }
    private func clearCheckpoint() {
        pendingCrawl = nil
        try? FileManager.default.removeItem(at: checkpointURL)
    }
    /// User abandons the saved unfinished crawl.
    func abandonPendingCrawl() {
        guard !isCrawling else { return }
        clearCheckpoint()
        crawlStatus = "已放弃未完成的网页导入"
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(LibraryData.self, from: data) else { return }
        comics = decoded.comics
        sites = decoded.sites
    }
    func save() {
        let data = try? JSONEncoder().encode(LibraryData(comics: comics, sites: sites))
        if let data { try? data.write(to: fileURL, options: .atomic) }
    }

    // MARK: shelf
    func addToShelf(_ catalog: CatalogComic) {
        if let i = comics.firstIndex(where: { $0.sourceURL == catalog.url }) {
            // Chapter ids are regenerated on re-crawl; carry progress over by URL.
            let oldByURL = Dictionary(comics[i].chapters.map { ($0.url, $0.id.uuidString) },
                                      uniquingKeysWith: { a, _ in a })
            func remap(_ dict: [String: Int]?) -> [String: Int]? {
                guard let dict else { return nil }
                var out: [String: Int] = [:]
                for ch in catalog.chapters {
                    if let oldKey = oldByURL[ch.url], let v = dict[oldKey] {
                        out[ch.id.uuidString] = v
                    }
                }
                return out.isEmpty ? nil : out
            }
            comics[i].chapterPageCounts = remap(comics[i].chapterPageCounts)
            comics[i].chapterReadPages = remap(comics[i].chapterReadPages)
            if let lastID = comics[i].lastChapterID,
               let old = comics[i].chapters.first(where: { $0.id == lastID }),
               let new = catalog.chapters.first(where: { $0.url == old.url }) {
                comics[i].lastChapterID = new.id
            }
            comics[i].chapters = catalog.chapters
            comics[i].title = catalog.title
            comics[i].coverURL = catalog.coverURL ?? comics[i].coverURL
            // Fill in a missing author, but never overwrite a manual edit.
            if (comics[i].author ?? "").isEmpty { comics[i].author = catalog.author }
        } else {
            comics.insert(Comic(title: catalog.title, coverURL: catalog.coverURL,
                                sourceURL: catalog.url, author: catalog.author,
                                chapters: catalog.chapters), at: 0)
        }
        save()
    }
    func addComic(_ comic: Comic) { comics.insert(comic, at: 0); save() }
    func deleteComic(_ comic: Comic) {
        comics.removeAll { $0.id == comic.id }
        try? FileManager.default.removeItem(at: Self.localRoot.appendingPathComponent(comic.id.uuidString))
        save()
    }
    func deleteSite(_ site: SiteCatalog) { sites.removeAll { $0.id == site.id }; save() }
    /// Manual author edit from the detail page; empty clears it.
    func setAuthor(comicID: UUID, author: String) {
        guard let i = comics.firstIndex(where: { $0.id == comicID }) else { return }
        let t = author.trimmingCharacters(in: .whitespacesAndNewlines)
        comics[i].author = t.isEmpty ? nil : t
        save()
    }
    /// Record where the reader is, how far this chapter has been read
    /// (furthest page, only grows), and the chapter's total page count
    /// once known. `page` is 0-based.
    func recordProgress(comicID: UUID, chapterID: UUID, page: Int, totalPages: Int? = nil) {
        guard let i = comics.firstIndex(where: { $0.id == comicID }) else { return }
        let key = chapterID.uuidString
        var changed = comics[i].lastChapterID != chapterID || comics[i].lastPage != page
        comics[i].lastChapterID = chapterID
        comics[i].lastPage = page
        if let totalPages, totalPages > 0, comics[i].chapterPageCounts?[key] != totalPages {
            if comics[i].chapterPageCounts == nil { comics[i].chapterPageCounts = [:] }
            comics[i].chapterPageCounts?[key] = totalPages
            changed = true
        }
        var furthest = page + 1
        if let total = comics[i].chapterPageCounts?[key] { furthest = min(furthest, total) }
        if furthest > (comics[i].chapterReadPages?[key] ?? 0) {
            if comics[i].chapterReadPages == nil { comics[i].chapterReadPages = [:] }
            comics[i].chapterReadPages?[key] = furthest
            changed = true
        }
        if changed { save() }
    }
    /// Remember a chapter's total page count as soon as it loads, even
    /// before any page is read, so shelf progress can show real totals.
    func recordChapterPageCount(comicID: UUID, chapterID: UUID, totalPages: Int) {
        guard totalPages > 0,
              let i = comics.firstIndex(where: { $0.id == comicID }),
              comics[i].chapterPageCounts?[chapterID.uuidString] != totalPages else { return }
        if comics[i].chapterPageCounts == nil { comics[i].chapterPageCounts = [:] }
        comics[i].chapterPageCounts?[chapterID.uuidString] = totalPages
        save()
    }

    /// Import one chapter page link as a one-chapter comic. Returns page count.
    func importChapterLink(_ raw: String) async throws -> Int {
        guard let url = Fetcher.normalize(raw) else { throw err("网址格式不对") }
        let html = try await Fetcher.fetchHTML(url)
        let images = Parser.chapterImages(html, base: url)
        guard !images.isEmpty else { throw err("这一页没有找到可导入的图片，网页可能需要登录或限制访问") }
        let title = Parser.pageTitle(html)
        let chapter = Chapter(title: title, url: url.absoluteString,
                              number: Parser.chapterNumber(title, url: url.absoluteString))
        addComic(Comic(title: title, coverURL: Parser.metaImage(html, base: url) ?? images.first,
                       sourceURL: url.absoluteString, author: Parser.author(html),
                       chapters: [chapter],
                       chapterPageCounts: [chapter.id.uuidString: images.count]))
        return images.count
    }

    func importLocalImages(title: String, datas: [Data]) {
        let parsed = Parser.authorFromName(title)
        let comic = Comic(title: parsed.title.isEmpty ? "本地漫画" : parsed.title,
                          author: parsed.author)
        let dir = Self.localRoot.appendingPathComponent(comic.id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var names: [String] = []
        for (i, data) in datas.enumerated() {
            let name = String(format: "%04d.jpg", i + 1)
            try? data.write(to: dir.appendingPathComponent(name))
            names.append(name)
        }
        var c = comic
        c.chapters = [Chapter(title: "全一话", localImages: names, number: 1)]
        addComic(c)
    }

    // MARK: local file import (zip/cbz/pdf/images/folder, LAN, WebDAV, direct link)

    /// Import files picked from the Files app. Returns a human summary.
    func importFileURLs(_ urls: [URL]) async throws -> String {
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let comics = try await Task.detached(priority: .userInitiated) {
            try LocalImporter.importURLs(urls)
        }.value
        guard !comics.isEmpty else { throw err("没找到可导入的漫画（支持 zip/cbz、PDF、图片、文件夹）") }
        for c in comics.reversed() { comicsInsert(c) }
        save()
        let pages = comics.reduce(0) { $0 + $1.chapters.reduce(0) { $0 + $1.localImages.count } }
        return "导入了 \(comics.count) 本漫画，共 \(pages) 页，已加入书架，去书架看吧"
    }

    /// Import one downloaded / uploaded file's bytes. Returns the comic title.
    @discardableResult
    func importData(name: String, data: Data) async throws -> String {
        let comic = try await Task.detached(priority: .userInitiated) {
            try LocalImporter.importData(name: name, data: data)
        }.value
        comicsInsert(comic)
        save()
        return comic.title
    }

    private func comicsInsert(_ comic: Comic) { comics.insert(comic, at: 0) }

    // MARK: custom cover
    func setCover(comicID: UUID, data: Data) {
        guard let i = comics.firstIndex(where: { $0.id == comicID }),
              let img = UIImage(data: data),
              let jpg = img.jpegData(compressionQuality: 0.9) else { return }
        let dir = Self.localRoot.appendingPathComponent(comicID.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = "cover-custom.jpg"
        try? jpg.write(to: dir.appendingPathComponent(name))
        comics[i].coverLocalFile = name
        save()
    }
    func clearCover(comicID: UUID) {
        guard let i = comics.firstIndex(where: { $0.id == comicID }) else { return }
        comics[i].coverLocalFile = nil
        save()
    }
    /// Local cover file (custom first, else first local page), if it exists on disk.
    nonisolated static func coverFileURL(for comic: Comic) -> URL? {
        let dir = localRoot.appendingPathComponent(comic.id.uuidString, isDirectory: true)
        if let f = comic.coverLocalFile {
            let u = dir.appendingPathComponent(f)
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        if let first = comic.chapters.first?.localImages.first {
            let u = dir.appendingPathComponent(first)
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    private func err(_ msg: String) -> NSError {
        NSError(domain: "ComicReader", code: 0, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    // MARK: whole-site crawl (checkpointed: pause / app-kill / network loss all resume)

    func pauseCrawl() {
        guard isCrawling else { return }
        crawlManuallyPaused = true
        crawlWaitingNetwork = false
        saveCheckpointNow?()
        crawlStatus = "已暂停，进度已保存，杀掉 App 回来也能继续"
    }
    func resumeCrawl() {
        crawlManuallyPaused = false
        crawlWaitingNetwork = false
    }
    func cancelCrawl() {
        crawlCancelled = true
        crawlManuallyPaused = false
        crawlWaitingNetwork = false
    }

    func crawlSite(_ raw: String, maxPages: Int? = nil) async {
        guard !isCrawling else { return }
        guard let start = Fetcher.normalize(raw), start.host != nil else {
            crawlStatus = "网址格式不对"; return
        }
        let fresh = CrawlCheckpoint(startURL: start.absoluteString,
                                    queue: [start.absoluteString], visited: [],
                                    catalog: [:], failures: 0, maxPages: maxPages ?? crawlMaxPagesSetting,
                                    sitemapDone: false, savedAt: Date())
        await runCrawl(fresh)
    }

    /// Continue the saved unfinished crawl from its queue / visited / catalog.
    func resumePendingCrawl() async {
        guard !isCrawling, let cp = pendingCrawl else { return }
        await runCrawl(cp)
    }

    private func runCrawl(_ initial: CrawlCheckpoint) async {
        guard let start = URL(string: initial.startURL), let host = start.host else {
            crawlStatus = "保存的导入网址无效，已清除"; clearCheckpoint(); return
        }
        isCrawling = true
        crawlCancelled = false
        crawlManuallyPaused = false
        crawlWaitingNetwork = false
        defer {
            isCrawling = false
            crawlManuallyPaused = false
            crawlWaitingNetwork = false
            saveCheckpointNow = nil
        }

        var queue: [URL] = initial.queue.compactMap { URL(string: $0) }
        var visited = Set(initial.visited)
        var queued = Set(initial.queue).union(visited)
        var catalog = initial.catalog
        var failures = initial.failures
        let maxPages = crawlMaxPagesSetting   // 设置里的上限，续抓也按当前设置
        var siteName = initial.siteName
        var sitemapDone = initial.sitemapDone
        var inFlight: String? = nil
        var failedSinceSuccess: [String] = []
        var consecutiveNetworkFailures = 0

        var lastSnapshotAt = Date.distantPast
        func snapshot(requeueFailed: Bool = false, force: Bool = false) {
            // Throttle periodic saves: encoding a big catalog every page
            // would jank the UI. Pause / outage / start always force.
            if !force && Date().timeIntervalSince(lastSnapshotAt) < 5 { return }
            lastSnapshotAt = Date()
            var q = queue.map { $0.absoluteString }
            var v = visited
            if requeueFailed {
                // Pages that failed during the outage get retried first.
                q = failedSinceSuccess + q
                v.subtract(failedSinceSuccess)
            } else if let f = inFlight {
                q = [f] + q
                v.remove(f)
            }
            writeCheckpoint(CrawlCheckpoint(startURL: initial.startURL, queue: q,
                                            visited: Array(v), catalog: catalog,
                                            failures: failures, maxPages: maxPages,
                                            sitemapDone: sitemapDone, savedAt: Date(),
                                            siteName: siteName))
        }
        saveCheckpointNow = { snapshot(force: true) }
        snapshot(force: true)   // resumable from the very start

        func enqueue(_ u: URL) {
            let key = u.absoluteString
            guard !visited.contains(key), !queued.contains(key) else { return }
            guard let h = u.host, h == host || h.hasSuffix("." + host) || host.hasSuffix("." + h) else { return }
            queued.insert(key); queue.append(u)
        }
        if !sitemapDone {
            if let sm = URL(string: "/sitemap.xml", relativeTo: start)?.absoluteURL,
               let xml = try? await Fetcher.fetchHTML(sm) {
                for m in Parser.regex("<loc>([^<]+)</loc>", in: xml) {
                    if let s = Parser.group(m, 1, in: xml), let u = URL(string: Parser.decodeEntities(s)) { enqueue(u) }
                }
            }
            sitemapDone = true
            snapshot(force: true)
        }

        crawlProgress = Double(visited.count) / Double(max(visited.count + queue.count, 1))

        while !queue.isEmpty && visited.count < maxPages {
            if crawlCancelled { break }
            // Manual pause: wait for the user, never auto-resume.
            while crawlManuallyPaused && !crawlCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            if crawlCancelled { break }
            let url = queue.removeFirst()
            let key = url.absoluteString
            if visited.contains(key) { continue }
            visited.insert(key)
            inFlight = key
            crawlStatus = "导入中 \(visited.count) 页 · 已整理 \(catalog.count) 本目录 · 队列 \(queue.count)"
            crawlProgress = Double(visited.count) / Double(max(visited.count + queue.count, 1))

            let html: String
            do {
                html = try await Fetcher.fetchHTML(url)
                consecutiveNetworkFailures = 0
                failedSinceSuccess = []
            } catch {
                failures += 1
                inFlight = nil
                // Only real network errors count toward an outage; HTTP
                // errors (403 anti-scrape etc.) just skip the page.
                if error is URLError {
                    consecutiveNetworkFailures += 1
                    failedSinceSuccess.append(key)
                    if consecutiveNetworkFailures >= 5 && !crawlManuallyPaused {
                        // Network outage: save everything, wait for recovery.
                        crawlWaitingNetwork = true
                        snapshot(requeueFailed: true, force: true)
                        persistSite(start: start, catalog: catalog, visited: visited.count, siteName: siteName)
                        crawlStatus = crawlAutoResumeSetting
                            ? "网络中断，已保存进度（已处理 \(visited.count) 页，整理出 \(catalog.count) 本目录），恢复网络后自动继续"
                            : "网络中断，已保存进度（已处理 \(visited.count) 页，整理出 \(catalog.count) 本目录），恢复网络后点「继续」接着导入"
                        let waitStart = Date()
                        while !crawlCancelled && !crawlManuallyPaused && crawlWaitingNetwork {
                            let waited = Date().timeIntervalSince(waitStart)
                            // Network path recovered during the wait -> resume
                            // after a short grace. If the path never went down
                            // (site itself unreachable), retry after a backoff
                            // instead of waiting forever.
                            if crawlAutoResumeSetting && networkAvailable && waited >= 20 { break }
                            if crawlAutoResumeSetting && networkAvailable && waited >= 2,
                               let recovered = networkRecoveredAt, recovered >= waitStart { break }
                            try? await Task.sleep(nanoseconds: 500_000_000)
                        }
                        crawlWaitingNetwork = false
                        if crawlCancelled { break }
                        if crawlManuallyPaused {
                            // User paused during the outage: stay paused,
                            // failed pages stay queued in the checkpoint.
                            queue = failedSinceSuccess.compactMap { URL(string: $0) } + queue
                            visited.subtract(failedSinceSuccess)
                            failedSinceSuccess = []
                            consecutiveNetworkFailures = 0
                            snapshot(force: true)
                            continue
                        }
                        queue = failedSinceSuccess.compactMap { URL(string: $0) } + queue
                        visited.subtract(failedSinceSuccess)
                        failedSinceSuccess = []
                        consecutiveNetworkFailures = 0
                        crawlStatus = "网络已恢复，继续导入…"
                        snapshot(force: true)
                    }
                }
                if visited.count % 10 == 0 {
                    persistSite(start: start, catalog: catalog, visited: visited.count, siteName: siteName)
                    snapshot()
                }
                continue
            }
            inFlight = nil
            if siteName == nil, let name = Parser.siteName(html, host: host,
                                          allowTitleFallback: url == start || url.path == "/" || url.path.isEmpty) {
                siteName = name
                persistSite(start: start, catalog: catalog, visited: visited.count, siteName: siteName)
                snapshot(force: true)
            }
            let links = Parser.links(html, base: url)
            var chapterLinks: [FoundLink] = []
            var discoveredNew = false
            for link in links {
                switch Parser.classify(link) {
                case .chapter: chapterLinks.append(link)
                case .comic:
                    let ck = link.url.absoluteString
                    if catalog[ck] == nil {
                        let t = Parser.cleanTitle(link.text)
                        if t.count >= 2 {
                            catalog[ck] = CatalogComic(title: t, url: ck, coverURL: link.cover)
                            discoveredNew = true
                        }
                    } else if catalog[ck]?.coverURL == nil {
                        catalog[ck]?.coverURL = link.cover
                    }
                    enqueue(link.url)
                case .listing: enqueue(link.url)
                case .skip: break
                }
            }
            // A page with many chapter links is a comic detail page.
            let uniqueChapters = Dictionary(grouping: chapterLinks, by: { $0.url.absoluteString })
                .compactMap { $0.value.first }
            if uniqueChapters.count >= 2 {
                let title = Parser.pageTitle(html)
                var entry = catalog[key] ?? CatalogComic(title: title, url: key)
                if entry.title.count < 2 { entry.title = title }
                entry.coverURL = entry.coverURL ?? Parser.metaImage(html, base: url)
                if entry.author == nil { entry.author = Parser.author(html) }
                var byURL = Dictionary(uniqueKeysWithValues: entry.chapters.map { ($0.url, $0) })
                for cl in uniqueChapters {
                    let cu = cl.url.absoluteString
                    let ct = cl.text.isEmpty ? "章节" : cl.text
                    if byURL[cu] == nil {
                        byURL[cu] = Chapter(title: ct, url: cu,
                                            number: Parser.chapterNumber(ct, url: cu))
                    }
                }
                entry.chapters = Parser.sortChapters(Array(byURL.values))
                catalog[key] = entry
            }
            if visited.count % 10 == 0 || discoveredNew {
                persistSite(start: start, catalog: catalog, visited: visited.count, siteName: siteName)
                snapshot()
            }
        }

        persistSite(start: start, catalog: catalog, visited: visited.count, siteName: siteName)
        if crawlCancelled {
            clearCheckpoint()
            crawlStatus = "已停止，已整理的目录已保存"
        } else {
            clearCheckpoint()
            let total = catalog.values.filter { !$0.chapters.isEmpty }.count
            if catalog.isEmpty {
                crawlStatus = "没有整理出图片目录。网页可能需要登录或限制访问，可以改用「导入」粘贴单个网页链接。"
            } else {
                crawlStatus = "导入完成：整理出 \(catalog.count) 本目录（\(total) 本有章节），共访问 \(visited.count) 页\(failures > 0 ? "，\(failures) 页失败" : "")"
            }
            crawlProgress = 1
        }
    }

    private func persistSite(start: URL, catalog: [String: CatalogComic], visited: Int,
                             siteName: String? = nil) {
        // Same author together (unknown author last), then by title.
        let comics = catalog.values.sorted {
            let a = ($0.author ?? "").trimmingCharacters(in: .whitespaces)
            let b = ($1.author ?? "").trimmingCharacters(in: .whitespaces)
            if a.isEmpty != b.isEmpty { return b.isEmpty }
            if a != b { return a.localizedStandardCompare(b) == .orderedAscending }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
        if let i = sites.firstIndex(where: { $0.baseURL == start.absoluteString }) {
            sites[i].comics = comics; sites[i].pagesVisited = visited; sites[i].crawledAt = Date()
            // Upgrade an old domain-only name to the site's own name.
            if let siteName, !siteName.isEmpty { sites[i].name = siteName }
        } else {
            sites.insert(SiteCatalog(name: siteName ?? start.host ?? start.absoluteString,
                                     baseURL: start.absoluteString,
                                     comics: comics, pagesVisited: visited), at: 0)
        }
        save()
    }
}


/// Full resumable state of an unfinished whole-site crawl, saved to
/// Documents/crawl-checkpoint.json so pause / app-kill / network loss
/// can all continue exactly where the crawl left off.
struct CrawlCheckpoint: Codable {
    var startURL: String
    var queue: [String]
    var visited: [String]
    var catalog: [String: CatalogComic]
    var failures: Int
    var maxPages: Int
    var sitemapDone: Bool
    var savedAt: Date
    var siteName: String? = nil   // optional so old checkpoints still decode
    var hostName: String { URL(string: startURL)?.host ?? startURL }
    var displayName: String { siteName ?? hostName }
}

// MARK: - Local import engine (nonisolated; safe to run off the main actor)

enum LocalImporter {
    static let imageExts: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "bmp", "heic", "heif", "avif"]
    static let archiveExts: Set<String> = ["zip", "cbz"]
    static func isSupportedFile(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return imageExts.contains(ext) || archiveExts.contains(ext) || ext == "pdf"
    }
    private static func fail(_ msg: String) -> NSError {
        NSError(domain: "ComicReader", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
    }
    /// Natural sort: 2.jpg before 10.jpg.
    static func naturalLess(_ a: String, _ b: String) -> Bool {
        a.localizedStandardCompare(b) == .orderedAscending
    }

    /// One chapter = title + ordered (fileName, data) pages.
    typealias ChapterData = (title: String, pages: [(name: String, data: Data)])

    /// Write chapters under localRoot/<newID>/ and build the Comic. Cover = first page.
    static func makeComic(title: String, chapters: [ChapterData],
                          author: String? = nil) throws -> Comic {
        let usable = chapters.filter { !$0.pages.isEmpty }
        guard !usable.isEmpty else { throw fail("没有找到图片页面") }
        // Local imports: 「[作者] 标题」「作者 - 标题」file/folder names
        // carry the author; parse it out so the shelf can group by author.
        let parsed = Parser.authorFromName(title)
        var comic = Comic(title: parsed.title.isEmpty ? "本地漫画" : parsed.title,
                          author: author ?? parsed.author)
        let dir = LibraryStore.localRoot.appendingPathComponent(comic.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var built: [Chapter] = []
        for (ci, ch) in usable.enumerated() {
            let sub = String(format: "%03d", ci + 1)
            let chDir = dir.appendingPathComponent(sub, isDirectory: true)
            try FileManager.default.createDirectory(at: chDir, withIntermediateDirectories: true)
            var names: [String] = []
            for (pi, page) in ch.pages.enumerated() {
                let ext = (page.name as NSString).pathExtension.lowercased()
                let file = String(format: "%04d.%@", pi + 1, ext.isEmpty ? "jpg" : ext)
                try page.data.write(to: chDir.appendingPathComponent(file))
                names.append("\(sub)/\(file)")
            }
            built.append(Chapter(title: ch.title, localImages: names, number: Double(ci + 1)))
        }
        comic.chapters = built
        comic.coverLocalFile = built.first?.localImages.first
        return comic
    }

    /// Group image entries by folder: subfolders become chapters, root images one chapter.
    /// A single common top folder (typical cbz layout) is stripped first.
    static func groupChapters(entries: [(path: String, data: Data)], rootTitle: String) -> [ChapterData] {
        var items = entries
        let tops = Set(items.map { $0.path.split(separator: "/").first.map(String.init) ?? "" })
        if tops.count == 1, let top = tops.first, !top.isEmpty,
           items.allSatisfy({ $0.path.contains("/") }) {
            items = items.map { (String($0.path.dropFirst(top.count + 1)), $0.data) }
        }
        var byFolder: [String: [(name: String, data: Data)]] = [:]
        for item in items {
            let parts = item.path.split(separator: "/").map(String.init)
            guard let file = parts.last else { continue }
            let folder = parts.dropLast().joined(separator: "/")
            byFolder[folder, default: []].append((file, item.data))
        }
        return byFolder.keys.sorted(by: naturalLess).map { folder in
            let pages = (byFolder[folder] ?? []).sorted { naturalLess($0.name, $1.name) }
            let title = folder.isEmpty ? rootTitle : (folder.split(separator: "/").last.map(String.init) ?? folder)
            return (title, pages)
        }
    }

    static func comicFromZip(title: String, data: Data) throws -> Comic {
        let entries = try ZipReader.entries(in: data)
            .filter { imageExts.contains(($0.path as NSString).pathExtension.lowercased()) }
        guard !entries.isEmpty else { throw fail("压缩包里没有图片") }
        return try makeComic(title: title, chapters: groupChapters(entries: entries, rootTitle: "全一话"))
    }

    static func comicFromPDF(title: String, data: Data) throws -> Comic {
        guard let doc = PDFDocument(data: data), doc.pageCount > 0 else {
            throw fail("PDF 打不开或没有页面")
        }
        var pages: [(name: String, data: Data)] = []
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i), let jpg = renderPDFPage(page) else { continue }
            pages.append((String(format: "%04d.jpg", i + 1), jpg))
        }
        guard !pages.isEmpty else { throw fail("PDF 页面渲染失败") }
        return try makeComic(title: title, chapters: [("全一话", pages)])
    }

    private static func renderPDFPage(_ page: PDFPage) -> Data? {
        let box = page.bounds(for: .mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let targetWidth: CGFloat = 1600
        let scale = targetWidth / box.width
        let size = CGSize(width: targetWidth, height: box.height * scale)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let cg = ctx.cgContext
            cg.translateBy(x: 0, y: size.height)
            cg.scaleBy(x: scale, y: -scale)
            cg.translateBy(x: -box.origin.x, y: -box.origin.y)
            page.draw(with: .mediaBox, to: cg)
        }
        return image.jpegData(compressionQuality: 0.85)
    }

    /// Single file bytes (LAN upload / WebDAV / direct link).
    static func importData(name: String, data: Data) throws -> Comic {
        let ext = (name as NSString).pathExtension.lowercased()
        let title = (name as NSString).deletingPathExtension
        if archiveExts.contains(ext) { return try comicFromZip(title: title, data: data) }
        if ext == "pdf" { return try comicFromPDF(title: title, data: data) }
        if imageExts.contains(ext) {
            return try makeComic(title: title, chapters: [("全一话", [(name, data)])])
        }
        // Unknown extension: sniff magic bytes.
        if data.starts(with: [0x50, 0x4B]) { return try comicFromZip(title: title, data: data) }
        if data.starts(with: Array("%PDF".utf8)) { return try comicFromPDF(title: title, data: data) }
        throw fail("不支持的文件类型：\(name)（支持 zip/cbz、PDF、图片）")
    }

    /// Files-app picks: archives/PDFs each become a comic, loose images one comic,
    /// a folder becomes one comic with subfolders as chapters.
    static func importURLs(_ urls: [URL]) throws -> [Comic] {
        var comics: [Comic] = []
        var looseImages: [(name: String, data: Data)] = []
        for url in urls {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue {
                comics.append(try comicFromFolder(url))
                continue
            }
            let ext = url.pathExtension.lowercased()
            let title = url.deletingPathExtension().lastPathComponent
            if archiveExts.contains(ext) {
                comics.append(try comicFromZip(title: title, data: try Data(contentsOf: url)))
            } else if ext == "pdf" {
                comics.append(try comicFromPDF(title: title, data: try Data(contentsOf: url)))
            } else if imageExts.contains(ext) {
                looseImages.append((url.lastPathComponent, try Data(contentsOf: url)))
            }
        }
        if !looseImages.isEmpty {
            let pages = looseImages.sorted { naturalLess($0.name, $1.name) }
            let title = pages.count == 1
                ? (pages[0].name as NSString).deletingPathExtension : "本地漫画"
            comics.append(try makeComic(title: title, chapters: [("全一话", pages)]))
        }
        return comics
    }

    static func comicFromFolder(_ folder: URL) throws -> Comic {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                         options: [.skipsHiddenFiles]) else {
            throw fail("文件夹读不了")
        }
        var entries: [(path: String, data: Data)] = []
        let base = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        for case let file as URL in walker {
            guard imageExts.contains(file.pathExtension.lowercased()) else { continue }
            let rel = file.path.hasPrefix(base) ? String(file.path.dropFirst(base.count))
                                               : file.lastPathComponent
            if let data = try? Data(contentsOf: file) { entries.append((rel, data)) }
        }
        guard !entries.isEmpty else { throw fail("文件夹里没有图片") }
        return try makeComic(title: folder.lastPathComponent,
                             chapters: groupChapters(entries: entries, rootTitle: "全一话"))
    }
}

// MARK: - Minimal ZIP reader (stored + deflate, via the central directory)

enum ZipReader {
    private static func fail(_ msg: String) -> NSError {
        NSError(domain: "ComicReader", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
    }
    private static func u16(_ d: Data, _ off: Int) -> Int {
        Int(d[off]) | (Int(d[off + 1]) << 8)
    }
    private static func u32(_ d: Data, _ off: Int) -> Int {
        Int(d[off]) | (Int(d[off + 1]) << 8) | (Int(d[off + 2]) << 16) | (Int(d[off + 3]) << 24)
    }

    static func entries(in data: Data) throws -> [(path: String, data: Data)] {
        let bytes = [UInt8](data)
        guard bytes.count > 22 else { throw fail("不是有效的 zip 文件") }
        // Find End Of Central Directory (scan backwards, comment up to 64K).
        var eocd = -1
        let floor = max(0, bytes.count - 22 - 65536)
        var i = bytes.count - 22
        while i >= floor {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4B, bytes[i + 2] == 0x05, bytes[i + 3] == 0x06 {
                eocd = i; break
            }
            i -= 1
        }
        guard eocd >= 0 else { throw fail("不是有效的 zip 文件") }
        let count = u16(data, eocd + 10)
        var pos = u32(data, eocd + 16)
        var out: [(path: String, data: Data)] = []
        for _ in 0..<count {
            guard pos + 46 <= bytes.count, u32(data, pos) == 0x02014B50 else { break }
            let method = u16(data, pos + 10)
            let compSize = u32(data, pos + 20)
            let rawSize = u32(data, pos + 24)
            let nameLen = u16(data, pos + 28)
            let extraLen = u16(data, pos + 30)
            let commentLen = u16(data, pos + 32)
            let localOff = u32(data, pos + 42)
            let nameStart = pos + 46
            guard nameStart + nameLen <= bytes.count else { break }
            let nameBytes = Array(bytes[nameStart..<(nameStart + nameLen)])
            let name = String(bytes: nameBytes, encoding: .utf8)
                ?? String(bytes: nameBytes, encoding: .isoLatin1) ?? ""
            pos = nameStart + nameLen + extraLen + commentLen
            if name.hasSuffix("/") || name.hasPrefix("__MACOSX/")
                || (name as NSString).lastPathComponent.hasPrefix(".") { continue }
            guard compSize != 0xFFFFFFFF, rawSize != 0xFFFFFFFF else {
                throw fail("暂不支持 Zip64 大压缩包")
            }
            // Local header: data follows its own name/extra lengths.
            guard localOff + 30 <= bytes.count, u32(data, localOff) == 0x04034B50 else { continue }
            let dataStart = localOff + 30 + u16(data, localOff + 26) + u16(data, localOff + 28)
            guard dataStart + compSize <= bytes.count else { continue }
            let comp = data.subdata(in: dataStart..<(dataStart + compSize))
            switch method {
            case 0:
                out.append((name, comp))
            case 8:
                if let raw = inflate(comp, rawSize: rawSize) { out.append((name, raw)) }
            default:
                continue   // bzip2/lzma etc. not supported; skip entry
            }
        }
        return out
    }

    /// Raw DEFLATE via Compression (COMPRESSION_ZLIB decodes the raw stream zip uses).
    private static func inflate(_ comp: Data, rawSize: Int) -> Data? {
        guard rawSize > 0 else { return Data() }
        var dst = Data(count: rawSize)
        let written = dst.withUnsafeMutableBytes { dstPtr -> Int in
            comp.withUnsafeBytes { srcPtr -> Int in
                guard let d = dstPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let s = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return compression_decode_buffer(d, rawSize, s, comp.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == rawSize else { return nil }
        return dst
    }
}
