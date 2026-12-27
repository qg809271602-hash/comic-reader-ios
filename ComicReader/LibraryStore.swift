import Foundation
import SwiftUI

@MainActor
final class LibraryStore: ObservableObject {
    @Published var comics: [Comic] = []
    @Published var sites: [SiteCatalog] = []
    @Published var crawlStatus: String = ""
    @Published var isCrawling = false
    @Published var crawlProgress: Double = 0

    private var crawlPaused = false
    private var crawlCancelled = false

    private var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("library.json")
    }
    static var localRoot: URL {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("local", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    init() { load() }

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
            comics[i].chapters = catalog.chapters
            comics[i].title = catalog.title
            comics[i].coverURL = catalog.coverURL ?? comics[i].coverURL
        } else {
            comics.insert(Comic(title: catalog.title, coverURL: catalog.coverURL,
                                sourceURL: catalog.url, chapters: catalog.chapters), at: 0)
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
    func recordProgress(comicID: UUID, chapterID: UUID, page: Int) {
        guard let i = comics.firstIndex(where: { $0.id == comicID }) else { return }
        comics[i].lastChapterID = chapterID
        comics[i].lastPage = page
        save()
    }

    /// Import one chapter page link as a one-chapter comic. Returns page count.
    func importChapterLink(_ raw: String) async throws -> Int {
        guard let url = Fetcher.normalize(raw) else { throw err("网址格式不对") }
        let html = try await Fetcher.fetchHTML(url)
        let images = Parser.chapterImages(html, base: url)
        guard !images.isEmpty else { throw err("这一页没抓到漫画图片，可能需要登录或有反爬") }
        let title = Parser.pageTitle(html)
        let chapter = Chapter(title: title, url: url.absoluteString,
                              number: Parser.chapterNumber(title, url: url.absoluteString))
        addComic(Comic(title: title, coverURL: Parser.metaImage(html, base: url) ?? images.first,
                       sourceURL: url.absoluteString, chapters: [chapter]))
        return images.count
    }

    func importLocalImages(title: String, datas: [Data]) {
        let comic = Comic(title: title.isEmpty ? "本地漫画" : title)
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

    private func err(_ msg: String) -> NSError {
        NSError(domain: "ComicReader", code: 0, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    // MARK: whole-site crawl
    func pauseCrawl() { crawlPaused = true; crawlStatus = "已暂停，点继续接着抓" }
    func resumeCrawl() { crawlPaused = false }
    func cancelCrawl() { crawlCancelled = true; crawlPaused = false }

    func crawlSite(_ raw: String, maxPages: Int = 2000) async {
        guard !isCrawling else { return }
        guard let start = Fetcher.normalize(raw), let host = start.host else {
            crawlStatus = "网址格式不对"; return
        }
        isCrawling = true; crawlPaused = false; crawlCancelled = false
        crawlProgress = 0
        defer { isCrawling = false }

        var queue: [URL] = [start]
        var queued = Set<String>([start.absoluteString])
        var visited = Set<String>()
        var catalog: [String: CatalogComic] = [:]   // comic url -> comic
        var failures = 0

        func enqueue(_ u: URL) {
            let key = u.absoluteString
            guard !visited.contains(key), !queued.contains(key) else { return }
            guard let h = u.host, h == host || h.hasSuffix("." + host) || host.hasSuffix("." + h) else { return }
            queued.insert(key); queue.append(u)
        }
        // sitemap first, if the site has one
        if let sm = URL(string: "/sitemap.xml", relativeTo: start)?.absoluteURL,
           let xml = try? await Fetcher.fetchHTML(sm) {
            for m in Parser.regex("<loc>([^<]+)</loc>", in: xml) {
                if let s = Parser.group(m, 1, in: xml), let u = URL(string: Parser.decodeEntities(s)) { enqueue(u) }
            }
        }

        while !queue.isEmpty && visited.count < maxPages {
            if crawlCancelled { crawlStatus = "已取消，已抓到的目录已保存"; break }
            while crawlPaused && !crawlCancelled { try? await Task.sleep(nanoseconds: 300_000_000) }
            let url = queue.removeFirst()
            let key = url.absoluteString
            if visited.contains(key) { continue }
            visited.insert(key)
            crawlStatus = "抓取中 \(visited.count) 页 · 已发现 \(catalog.count) 本漫画 · 队列 \(queue.count)"
            crawlProgress = Double(visited.count) / Double(max(visited.count + queue.count, 1))

            guard let html = try? await Fetcher.fetchHTML(url) else { failures += 1; continue }
            let links = Parser.links(html, base: url)
            var chapterLinks: [FoundLink] = []
            for link in links {
                switch Parser.classify(link) {
                case .chapter: chapterLinks.append(link)
                case .comic:
                    let ck = link.url.absoluteString
                    if catalog[ck] == nil {
                        let t = Parser.cleanTitle(link.text)
                        if t.count >= 2 {
                            catalog[ck] = CatalogComic(title: t, url: ck, coverURL: link.cover)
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
            if visited.count % 10 == 0 { persistSite(start: start, catalog: catalog, visited: visited.count) }
        }

        persistSite(start: start, catalog: catalog, visited: visited.count)
        let total = catalog.values.filter { !$0.chapters.isEmpty }.count
        if catalog.isEmpty {
            crawlStatus = "没抓到漫画目录。这个站可能有反爬或需要登录，可以改用「导入」逐话抓链接。"
        } else if !crawlCancelled {
            crawlStatus = "抓完了：\(catalog.count) 本漫画（\(total) 本有章节目录），共访问 \(visited.count) 页\(failures > 0 ? "，\(failures) 页失败" : "")"
        }
        crawlProgress = 1
    }

    private func persistSite(start: URL, catalog: [String: CatalogComic], visited: Int) {
        let comics = catalog.values.sorted { $0.title < $1.title }
        let name = start.host ?? start.absoluteString
        if let i = sites.firstIndex(where: { $0.baseURL == start.absoluteString }) {
            sites[i].comics = comics; sites[i].pagesVisited = visited; sites[i].crawledAt = Date()
        } else {
            sites.insert(SiteCatalog(name: name, baseURL: start.absoluteString,
                                     comics: comics, pagesVisited: visited), at: 0)
        }
        save()
    }
}
