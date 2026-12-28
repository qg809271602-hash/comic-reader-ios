import Foundation
import SwiftUI
import Compression
import PDFKit
import Network

/// One-shot gate for racing work against a timeout (top-level: Swift
/// forbids nesting a type inside a generic function).
private final class TimeoutGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true; return true
    }
}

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
    /// Whole-comic download state (one comic at a time).
    @Published var downloadingComicID: UUID? = nil
    @Published var downloadStatus: String = ""
    @Published var lastDownloadComicID: UUID? = nil
    @Published var downloadFraction: Double = 0
    /// Chapters that failed in the last download run, per comic (titles).
    @Published var downloadFailures: [UUID: [String]] = [:]
    private var downloadTask: Task<Void, Never>? = nil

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

    /// App Documents folder (visible in the Files app as 「耄耄漫画」).
    /// Files the user drops in there are read directly by path, no
    /// document picker / security scope involved.
    nonisolated static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private var fileURL: URL {
        Self.documentsURL.appendingPathComponent("library.json")
    }
    nonisolated static var localRoot: URL {
        let u = documentsURL.appendingPathComponent("local", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private var checkpointURL: URL {
        Self.documentsURL.appendingPathComponent("crawl-checkpoint.json")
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
    /// Chapter URLs must survive the catalog -> shelf conversion intact:
    /// trim, absolutize protocol-relative/relative references against the
    /// comic page, drop empties, de-dupe by URL keeping order.
    static func normalizedChapters(_ chapters: [Chapter], base: String) -> [Chapter] {
        let baseURL = Fetcher.normalize(base)
        var seen = Set<String>()
        var out: [Chapter] = []
        for var ch in chapters {
            if ch.localImages.isEmpty {
                let raw = ch.url.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { continue }
                if let baseURL, let resolved = Parser.resolveImageURL(raw, base: baseURL) {
                    ch.url = resolved.absoluteString
                } else if raw.hasPrefix("//") {
                    ch.url = "https:" + raw
                } else {
                    ch.url = raw
                }
                guard !seen.contains(ch.url) else { continue }
                seen.insert(ch.url)
            }
            out.append(ch)
        }
        return out
    }

    func addToShelf(_ catalog: CatalogComic) {
        var catalog = catalog
        catalog.chapters = Self.normalizedChapters(catalog.chapters, base: catalog.url)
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
            // Keep downloaded pages: carry localImages over by chapter URL
            // so re-adding from the catalog does not lose offline copies.
            let localByURL = Dictionary(
                comics[i].chapters.filter { !$0.localImages.isEmpty }
                    .map { ($0.url, $0.localImages) },
                uniquingKeysWith: { a, _ in a })
            comics[i].chapters = catalog.chapters.map { ch in
                var ch = ch
                if ch.localImages.isEmpty, let local = localByURL[ch.url] {
                    ch.localImages = local
                }
                return ch
            }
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

    // MARK: download whole comic to local (offline reading)

    /// Online chapters not yet downloaded for a comic.
    func pendingDownloadChapters(_ comic: Comic) -> [Chapter] {
        comic.chapters.filter { $0.localImages.isEmpty && !$0.url.isEmpty }
    }
    func isDownloading(_ comicID: UUID) -> Bool { downloadingComicID == comicID }

    func startDownload(comicID: UUID) {
        guard downloadingComicID == nil else { return }
        downloadTask = Task { await downloadWholeComic(comicID: comicID) }
    }
    func cancelDownload() { downloadTask?.cancel() }

    /// Fetch every not-yet-downloaded chapter serially (pages within a
    /// chapter at concurrency 3, short pause between chapters) and save
    /// pages under local/<comicID>/dl-<chapterID>/ as localImages, so the
    /// reader uses them offline. Already-downloaded chapters are skipped,
    /// which makes re-running after cancel/failure a resume. A chapter is
    /// only marked downloaded when every page arrived; partial folders are
    /// removed and the chapter is recorded in downloadFailures for retry.
    private func downloadWholeComic(comicID: UUID) async {
        guard let comic = comics.first(where: { $0.id == comicID }) else { return }
        let pending = pendingDownloadChapters(comic)
        guard !pending.isEmpty else {
            lastDownloadComicID = comicID
            downloadStatus = "已全部下载到本地，断网也能看"
            return
        }
        downloadingComicID = comicID
        lastDownloadComicID = comicID
        downloadFailures[comicID] = []
        defer {
            downloadingComicID = nil
            downloadTask = nil
        }
        var failed: [String] = []
        var donePages = 0
        for (idx, chapter) in pending.enumerated() {
            if Task.isCancelled { break }
            downloadFraction = Double(idx) / Double(pending.count)
            downloadStatus = "下载中：第 \(idx + 1)/\(pending.count) 话「\(chapter.title)」· 已下 \(donePages) 页"
            do {
                let pages = try await downloadChapter(comicID: comicID, chapter: chapter,
                                                      chapterLabel: "第 \(idx + 1)/\(pending.count) 话",
                                                      donePagesBefore: donePages)
                donePages += pages
            } catch is CancellationError {
                break
            } catch {
                failed.append(chapter.title)
            }
            // Be gentle with the site between chapters.
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        downloadFailures[comicID] = failed
        if Task.isCancelled {
            downloadStatus = "已取消下载，已下好的章节保留，再点下载可续下"
        } else if failed.isEmpty {
            downloadFraction = 1
            downloadStatus = "下载完成：共 \(pending.count) 话、\(donePages) 页已存到本地，断网也能看"
        } else {
            downloadStatus = "下载结束：\(pending.count - failed.count)/\(pending.count) 话成功，"
                + "\(failed.count) 话失败（\(failed.prefix(3).joined(separator: "、"))"
                + "\(failed.count > 3 ? "…" : "")），点重试只补失败的"
        }
    }

    /// Download one chapter's pages; returns page count. Throws on any
    /// failure (no images found, a page missing, write error, cancel).
    private func downloadChapter(comicID: UUID, chapter: Chapter,
                                 chapterLabel: String, donePagesBefore: Int) async throws -> Int {
        guard let url = Fetcher.normalize(chapter.url) else {
            throw err("章节链接无效")
        }
        let fetched = try await Fetcher.fetchHTMLWithFinalURL(url)
        let imageURLs = Parser.chapterImages(fetched.html, base: fetched.finalURL)
        guard !imageURLs.isEmpty else { throw err("没抓到图片") }
        let referer = fetched.finalURL.absoluteString

        // Pages at small concurrency, order preserved.
        var datas: [Data?] = Array(repeating: nil, count: imageURLs.count)
        var next = 0
        while next < imageURLs.count {
            if Task.isCancelled { throw CancellationError() }
            let batch = Array(next..<min(next + 3, imageURLs.count))
            let results = await withTaskGroup(of: (Int, Data?).self) { group in
                for i in batch {
                    group.addTask {
                        (i, await ImageLoader.downloadData(imageURLs[i], referer: referer))
                    }
                }
                var out: [(Int, Data?)] = []
                for await r in group { out.append(r) }
                return out
            }
            for (i, data) in results { datas[i] = data }
            next += batch.count
            downloadStatus = "下载中：\(chapterLabel)「\(chapter.title)」"
                + " \(min(next, imageURLs.count))/\(imageURLs.count) 页"
                + " · 已下 \(donePagesBefore + datas.compactMap { $0 }.count) 页"
        }
        guard datas.allSatisfy({ $0 != nil }) else {
            throw err("有页面下载失败")
        }

        // Write to a temp folder first, then move into place, so a
        // half-written chapter never looks downloaded.
        let comicDir = Self.localRoot.appendingPathComponent(comicID.uuidString,
                                                            isDirectory: true)
        let folderName = "dl-" + chapter.id.uuidString
        let finalDir = comicDir.appendingPathComponent(folderName, isDirectory: true)
        let tempDir = comicDir.appendingPathComponent(folderName + ".tmp",
                                                     isDirectory: true)
        let fm = FileManager.default
        try? fm.removeItem(at: tempDir)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        var names: [String] = []
        do {
            for (i, data) in datas.enumerated() {
                let ext = Self.imageExtension(for: data!, url: imageURLs[i])
                let file = String(format: "%04d.%@", i + 1, ext)
                try data!.write(to: tempDir.appendingPathComponent(file))
                names.append("\(folderName)/\(file)")
            }
            try? fm.removeItem(at: finalDir)
            try fm.moveItem(at: tempDir, to: finalDir)
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }

        // Mark downloaded: localImages set (reader prefers local), page
        // count recorded, cover filled from first page if none local yet.
        if let ci = comics.firstIndex(where: { $0.id == comicID }),
           let hi = comics[ci].chapters.firstIndex(where: { $0.id == chapter.id }) {
            comics[ci].chapters[hi].localImages = names
            if comics[ci].chapterPageCounts == nil { comics[ci].chapterPageCounts = [:] }
            comics[ci].chapterPageCounts?[chapter.id.uuidString] = names.count
            if comics[ci].coverLocalFile == nil, let first = names.first {
                comics[ci].coverLocalFile = first
            }
            save()
        }
        return names.count
    }

    private static func imageExtension(for data: Data, url: String) -> String {
        let head = [UInt8](data.prefix(12))
        if head.starts(with: [0xFF, 0xD8]) { return "jpg" }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if head.starts(with: Array("GIF".utf8)) { return "gif" }
        if head.count >= 12, Array(head[8..<12]) == Array("WEBP".utf8) { return "webp" }
        let ext = (url as NSString).pathExtension.lowercased()
            .components(separatedBy: "?").first ?? ""
        return ["jpg", "jpeg", "png", "webp", "gif", "avif", "bmp", "heic"]
            .contains(ext) ? ext : "jpg"
    }

    /// Import one chapter page link as a one-chapter comic. Returns page count.
    func importChapterLink(_ raw: String) async throws -> Int {
        guard let url = Fetcher.normalize(raw) else { throw err("网址格式不对") }
        let fetched = try await Fetcher.fetchHTMLWithFinalURL(url)
        let html = fetched.html
        let pageURL = fetched.finalURL
        let images = Parser.chapterImages(html, base: pageURL)
        guard !images.isEmpty else { throw err("这一页没有找到可导入的图片，网页可能需要登录、限制访问，或图片由脚本动态加载") }
        let title = Parser.pageTitle(html)
        let chapter = Chapter(title: title, url: pageURL.absoluteString,
                              number: Parser.chapterNumber(title, url: pageURL.absoluteString))
        addComic(Comic(title: title, coverURL: Parser.metaImage(html, base: pageURL) ?? images.first,
                       sourceURL: pageURL.absoluteString, author: Parser.author(html),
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

    /// Import files picked from the Files app, or sitting in the app's own
    /// Documents folder. Returns a human summary. Hard timeout: the caller
    /// always gets a result (success / failure / timeout), never a hang.
    func importFileURLs(_ urls: [URL]) async throws -> String {
        // Files inside our own Documents are read straight by path; picking
        // them through the document picker can hand back odd security-scoped
        // URLs, so normalize those away and only scope-access external ones.
        let docsPath = Self.documentsURL.standardizedFileURL.path
        let resolved = urls.map { url -> URL in
            let path = url.standardizedFileURL.path
            return path == docsPath || path.hasPrefix(docsPath + "/")
                ? URL(fileURLWithPath: path) : url
        }
        let external = resolved.filter {
            !$0.standardizedFileURL.path.hasPrefix(docsPath + "/")
        }
        let comics = try await Self.withTimeout(190) {
            let scoped = external.filter { $0.startAccessingSecurityScopedResource() }
            defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
            return try await Task.detached(priority: .userInitiated) {
                // Cooperative deadline inside the engine so a stuck/oversized
                // pack actually stops instead of spinning forever.
                try LocalImporter.$deadline.withValue(Date().addingTimeInterval(180)) {
                    try LocalImporter.importURLs(resolved)
                }
            }.value
        }
        guard !comics.isEmpty else { throw err("没找到可导入的漫画（支持 zip/cbz、EPUB、PDF、图片、文件夹）") }
        for c in comics.reversed() { comicsInsert(c) }
        save()
        let pages = comics.reduce(0) { $0 + $1.chapters.reduce(0) { $0 + $1.localImages.count } }
        return "导入了 \(comics.count) 本漫画，共 \(pages) 页，已加入书架，去书架看吧"
    }

    /// Race work against a timer. On timeout the work keeps running in the
    /// background but its result is discarded (nothing gets inserted), and
    /// the engine's own deadline stops it shortly after.
    private nonisolated static func withTimeout<T>(
        _ seconds: TimeInterval,
        _ work: @escaping () async throws -> T
    ) async throws -> T {
        let gate = TimeoutGate()
        return try await withCheckedThrowingContinuation { cont in
            Task {
                do {
                    let value = try await work()
                    if gate.claim() { cont.resume(returning: value) }
                } catch {
                    if gate.claim() { cont.resume(throwing: error) }
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if gate.claim() {
                    cont.resume(throwing: NSError(
                        domain: "ComicReader", code: 4,
                        userInfo: [NSLocalizedDescriptionKey:
                            "导入超时（超过 \(Int(seconds)) 秒），文件可能过大或已损坏。可以把文件放进「文件」App 的耄耄漫画文件夹，再从导入页的「App 文件夹」里点它导入。"]))
                }
            }
        }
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
            var pageURL = url
            do {
                let fetched = try await Fetcher.fetchHTMLWithFinalURL(url)
                html = fetched.html
                pageURL = fetched.finalURL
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
            let links = Parser.links(html, base: pageURL)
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
                entry.coverURL = entry.coverURL ?? Parser.metaImage(html, base: pageURL)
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
    /// Formats we know but cannot read yet (no library): say so plainly.
    static let unsupportedExts: Set<String> = ["rar", "cbr", "7z", "mobi", "azw", "azw3", "kfx"]
    static func isSupportedFile(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return imageExts.contains(ext) || archiveExts.contains(ext)
            || ext == "pdf" || ext == "epub"
    }
    static func unsupportedMessage(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "rar", "cbr":
            return "暂不支持 RAR/CBR 压缩包：\(name)。请先解压，或重新打包成 zip/cbz 再导入。"
        case "7z":
            return "暂不支持 7z 压缩包：\(name)。请先解压，或重新打包成 zip/cbz 再导入。"
        case "mobi", "azw", "azw3", "kfx":
            return "暂不支持 MOBI/AZW3 电子书：\(name)。请转换成 EPUB、PDF 或 zip 图片包再导入。"
        default:
            return "不支持的文件类型：\(name)（支持 zip/cbz、EPUB、PDF、图片）"
        }
    }
    static func fail(_ msg: String) -> NSError {
        NSError(domain: "ComicReader", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
    }
    /// Natural sort: 2.jpg before 10.jpg.
    static func naturalLess(_ a: String, _ b: String) -> Bool {
        a.localizedStandardCompare(b) == .orderedAscending
    }

    /// Cooperative import deadline, set by LibraryStore.importFileURLs.
    /// Long loops check it so a pathological pack stops with a clear error
    /// instead of hanging the import forever.
    @TaskLocal static var deadline: Date? = nil
    static func checkDeadline() throws {
        if let deadline, Date() > deadline {
            throw fail("导入超时（超过 3 分钟），文件可能过大、嵌套太深或已损坏。请拆小一点，或先解压检查后再导入。")
        }
    }

    /// One importable item sitting in the app's Documents folder.
    struct DocumentsItem: Identifiable {
        var id: String { url.path }
        let url: URL
        let name: String
        let isDir: Bool
        let size: Int   // bytes; 0 for folders
    }

    /// List importable files/folders in the app's own Documents folder
    /// (what the Files app shows as 「耄耄漫画」), excluding the app's
    /// internal data. Reading these needs no picker and no security scope,
    /// which sidesteps picker weirdness with own-container files.
    static func scanDocuments() -> [DocumentsItem] {
        let fm = FileManager.default
        let internalNames: Set<String> = ["local", "library.json", "crawl-checkpoint.json"]
        func items(in dir: URL, skipInternal: Bool) -> [DocumentsItem] {
            let urls = (try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                options: [.skipsHiddenFiles])) ?? []
            var out: [DocumentsItem] = []
            for url in urls {
                let name = url.lastPathComponent
                if skipInternal && internalNames.contains(name) { continue }
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let isDir = values?.isDirectory ?? false
                if isDir {
                    out.append(DocumentsItem(url: url, name: name, isDir: true, size: 0))
                } else {
                    let ext = url.pathExtension.lowercased()
                    guard isSupportedFile(name) || unsupportedExts.contains(ext) else { continue }
                    out.append(DocumentsItem(url: url, name: name, isDir: false,
                                             size: values?.fileSize ?? 0))
                }
            }
            return out
        }
        var found = items(in: LibraryStore.documentsURL, skipInternal: true)
            .filter { $0.name != "Inbox" }
        // Files shared into the app land in Documents/Inbox; surface them too.
        let inbox = LibraryStore.documentsURL.appendingPathComponent("Inbox", isDirectory: true)
        found += items(in: inbox, skipInternal: false)
        return found.sorted {
            if $0.isDir != $1.isDir { return $0.isDir }
            return naturalLess($0.name, $1.name)
        }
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
                try checkDeadline()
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

    /// Stream a zip/cbz to disk entry by entry (never hold the whole
    /// decompressed archive in memory: a 60MB pack can expand to several
    /// hundred MB and get the app killed).
    static func comicFromZip(title: String, data: Data) throws -> Comic {
        let all = try ZipReader.list(in: data)
        var images: [ZipReader.Entry] = []
        var nested: [ZipReader.Entry] = []
        var unsupportedNested = 0, otherFiles = 0
        for e in all {
            let base = (e.path as NSString).lastPathComponent
            if e.path.hasSuffix("/") || e.path.hasPrefix("__MACOSX/")
                || base.hasPrefix(".") { continue }
            let ext = (e.path as NSString).pathExtension.lowercased()
            if imageExts.contains(ext) { images.append(e) }
            else if archiveExts.contains(ext) || ext == "epub" { nested.append(e) }
            else if unsupportedExts.contains(ext) { unsupportedNested += 1 }
            else { otherFiles += 1 }
        }
        // Nested zip/cbz/epub inside: expand recursively (inner pack name
        // becomes the chapter grouping). This path holds pages in memory,
        // so it is only used when nesting is actually present.
        if !nested.isEmpty {
            let chapters = try zipChapterData(data: data, depth: 0)
            return try makeComic(title: title, chapters: chapters)
        }
        guard !images.isEmpty else {
            var why = "压缩包里没有可导入的图片（共 \(all.count) 个条目"
            if unsupportedNested > 0 {
                why += "，其中 \(unsupportedNested) 个是 RAR/7z/MOBI 等暂不支持的嵌套包，请先解开或转成 zip/cbz"
            }
            if otherFiles > 0 { why += "，\(otherFiles) 个是非图片文件" }
            throw fail(why + "）")
        }
        // Group by folder like groupChapters, but on entry metadata.
        var items = images
        let tops = Set(items.map { $0.path.split(separator: "/").first.map(String.init) ?? "" })
        if tops.count == 1, let top = tops.first, !top.isEmpty,
           items.allSatisfy({ $0.path.contains("/") }) {
            items = items.map { e in
                var c = e; c.path = String(e.path.dropFirst(top.count + 1)); return c
            }
        }
        var byFolder: [String: [ZipReader.Entry]] = [:]
        for e in items {
            let parts = e.path.split(separator: "/").map(String.init)
            let folder = parts.dropLast().joined(separator: "/")
            byFolder[folder, default: []].append(e)
        }
        let parsed = Parser.authorFromName(title)
        var comic = Comic(title: parsed.title.isEmpty ? "本地漫画" : parsed.title,
                          author: parsed.author)
        let dir = LibraryStore.localRoot.appendingPathComponent(comic.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var built: [Chapter] = []
        var failures: [String] = []
        for (ci, folder) in byFolder.keys.sorted(by: naturalLess).enumerated() {
            let pages = (byFolder[folder] ?? []).sorted {
                naturalLess(($0.path as NSString).lastPathComponent,
                            ($1.path as NSString).lastPathComponent)
            }
            let sub = String(format: "%03d", ci + 1)
            let chDir = dir.appendingPathComponent(sub, isDirectory: true)
            try FileManager.default.createDirectory(at: chDir, withIntermediateDirectories: true)
            var names: [String] = []
            for e in pages {
                try checkDeadline()
                do {
                    let raw = try ZipReader.extract(e, from: data)
                    let ext = (e.path as NSString).pathExtension.lowercased()
                    let file = String(format: "%04d.%@", names.count + 1,
                                      ext.isEmpty ? "jpg" : ext)
                    try raw.write(to: chDir.appendingPathComponent(file))
                    names.append("\(sub)/\(file)")
                } catch {
                    if failures.count < 10 {
                        failures.append("\((e.path as NSString).lastPathComponent)：\(error.localizedDescription)")
                    }
                }
            }
            if !names.isEmpty {
                let chTitle = folder.isEmpty ? "全一话"
                    : (folder.split(separator: "/").last.map(String.init) ?? folder)
                built.append(Chapter(title: chTitle, localImages: names,
                                     number: Double(built.count + 1)))
            }
        }
        guard !built.isEmpty else {
            try? FileManager.default.removeItem(at: dir)
            let detail = failures.prefix(3).joined(separator: "；")
            throw fail("压缩包里的 \(images.count) 张图片全部解压失败。\(detail)")
        }
        comic.chapters = built
        comic.coverLocalFile = built.first?.localImages.first
        return comic
    }

    /// Shared expansion budget for nested packs: depth alone does not stop
    /// a pack containing many copies of itself from exploding in memory.
    final class ByteBudget {
        var remaining: Int
        init(_ bytes: Int) { remaining = bytes }
        func spend(_ bytes: Int) throws {
            remaining -= bytes
            guard remaining >= 0 else {
                throw LocalImporter.fail("压缩包解开后太大了（嵌套展开超过 1GB），请解开几层、拆小一点再导入")
            }
        }
    }

    /// Expand a zip/cbz into chapters, recursing into nested zip/cbz/epub
    /// entries (max depth 3). Inner packs group by their file name; loose
    /// images group by folder as usual. Pages are held in memory here.
    static func zipChapterData(data: Data, depth: Int,
                               budget: ByteBudget = ByteBudget(1_000_000_000)) throws -> [ChapterData] {
        guard depth <= 3 else { throw fail("压缩包嵌套太深（超过 3 层），请解开几层再导入") }
        try budget.spend(data.count)
        let all = try ZipReader.list(in: data)
        var imageEntries: [(path: String, data: Data)] = []
        var chapters: [ChapterData] = []
        var unsupported = 0
        for e in all.sorted(by: { naturalLess($0.path, $1.path) }) {
            try checkDeadline()
            let base = (e.path as NSString).lastPathComponent
            if e.path.hasSuffix("/") || e.path.hasPrefix("__MACOSX/")
                || base.hasPrefix(".") { continue }
            let ext = (e.path as NSString).pathExtension.lowercased()
            if imageExts.contains(ext) {
                try budget.spend(e.rawSize)
                if let raw = try? ZipReader.extract(e, from: data) {
                    imageEntries.append((e.path, raw))
                }
            } else if archiveExts.contains(ext) {
                let inner = try ZipReader.extract(e, from: data)
                let innerTitle = (base as NSString).deletingPathExtension
                for ch in try zipChapterData(data: inner, depth: depth + 1, budget: budget) {
                    let title = ch.title == "全一话" ? innerTitle
                        : "\(innerTitle) · \(ch.title)"
                    chapters.append((title, ch.pages))
                }
            } else if ext == "epub" {
                let inner = try ZipReader.extract(e, from: data)
                try budget.spend(inner.count)
                let innerTitle = (base as NSString).deletingPathExtension
                let pages = try epubPages(data: inner)
                if !pages.isEmpty { chapters.append((innerTitle, pages)) }
            } else if unsupportedExts.contains(ext) {
                unsupported += 1
            }
        }
        if !imageEntries.isEmpty {
            chapters = groupChapters(entries: imageEntries, rootTitle: "全一话") + chapters
        }
        guard !chapters.isEmpty else {
            if unsupported > 0 {
                throw fail("包里只有 RAR/7z/MOBI 等暂不支持的嵌套文件，请先解开或转成 zip/cbz/EPUB")
            }
            throw fail("压缩包里没有可导入的图片")
        }
        return chapters
    }

    /// EPUB is a zip: read container.xml -> OPF, walk the spine in order,
    /// collect each document's images; fall back to manifest images sorted.
    static func epubPages(data: Data) throws -> [(name: String, data: Data)] {
        let all = try ZipReader.list(in: data)
        var byPath: [String: ZipReader.Entry] = [:]
        for e in all { byPath[e.path] = e }
        func text(of path: String) -> String? {
            guard let e = byPath[path],
                  let raw = try? ZipReader.extract(e, from: data) else { return nil }
            return String(data: raw, encoding: .utf8)
                ?? String(data: raw, encoding: .isoLatin1)
        }
        func attr(_ tag: String, _ name: String) -> String? {
            guard let r = tag.range(of: "\\b" + name + "\\s*=\\s*[\"']([^\"']+)[\"']",
                                    options: .regularExpression) else { return nil }
            let hit = String(tag[r])
            guard let q1 = hit.firstIndex(where: { $0 == "\"" || $0 == "'" }),
                  let q2 = hit.lastIndex(where: { $0 == "\"" || $0 == "'" }),
                  q1 < q2 else { return nil }
            return String(hit[hit.index(after: q1)..<q2])
        }
        func tags(_ xml: String, _ name: String) -> [String] {
            var out: [String] = []
            var rest = Substring(xml)
            while let r = rest.range(of: "<" + name + "\\b[^>]*>",
                                     options: [.regularExpression, .caseInsensitive]) {
                out.append(String(rest[r]))
                rest = rest[r.upperBound...]
            }
            return out
        }
        func resolve(_ href: String, relativeTo dir: String) -> String {
            let clean = href.removingPercentEncoding ?? href
            let joined = dir.isEmpty ? clean : dir + "/" + clean
            var parts: [String] = []
            for part in joined.split(separator: "/").map(String.init) {
                if part == ".." { if !parts.isEmpty { parts.removeLast() } }
                else if part != "." { parts.append(part) }
            }
            return parts.joined(separator: "/")
        }
        // Locate the OPF.
        var opfPath: String? = nil
        if let container = text(of: "META-INF/container.xml") {
            for tag in tags(container, "rootfile") {
                if let full = attr(tag, "full-path") { opfPath = full; break }
            }
        }
        if opfPath == nil {
            opfPath = all.first { $0.path.lowercased().hasSuffix(".opf") }?.path
        }
        var pages: [(name: String, data: Data)] = []
        var seen = Set<String>()
        func addImage(_ path: String) {
            guard !seen.contains(path), let e = byPath[path],
                  imageExts.contains((path as NSString).pathExtension.lowercased()),
                  let raw = try? ZipReader.extract(e, from: data) else { return }
            seen.insert(path)
            pages.append(((path as NSString).lastPathComponent, raw))
        }
        if let opfPath, let opf = text(of: opfPath) {
            let opfDir = (opfPath as NSString).deletingLastPathComponent
            var manifest: [String: String] = [:]   // id -> resolved href
            for tag in tags(opf, "item") {
                if let id = attr(tag, "id"), let href = attr(tag, "href") {
                    manifest[id] = resolve(href, relativeTo: opfDir)
                }
            }
            var spineDocs: [String] = []
            for tag in tags(opf, "itemref") {
                if let idref = attr(tag, "idref"), let href = manifest[idref] {
                    spineDocs.append(href)
                }
            }
            for doc in spineDocs {
                let ext = (doc as NSString).pathExtension.lowercased()
                if imageExts.contains(ext) { addImage(doc); continue }
                guard let html = text(of: doc) else { continue }
                let docDir = (doc as NSString).deletingLastPathComponent
                // <img src>, <image xlink:href/href> in document order.
                var rest = Substring(html)
                while let r = rest.range(
                    of: "(?:src|xlink:href|href)\\s*=\\s*[\"']([^\"']+)[\"']",
                    options: [.regularExpression, .caseInsensitive]) {
                    let hit = String(rest[r])
                    if let q1 = hit.firstIndex(where: { $0 == "\"" || $0 == "'" }),
                       let q2 = hit.lastIndex(where: { $0 == "\"" || $0 == "'" }),
                       q1 < q2 {
                        let href = String(hit[hit.index(after: q1)..<q2])
                        if imageExts.contains((href as NSString).pathExtension.lowercased()) {
                            addImage(resolve(href, relativeTo: docDir))
                        }
                    }
                    rest = rest[r.upperBound...]
                }
            }
            if pages.isEmpty {
                // No spine images: manifest images in natural order.
                for href in manifest.values.sorted(by: naturalLess) { addImage(href) }
            }
        }
        if pages.isEmpty {
            // Last resort: every image entry in the pack, natural order.
            for e in all.sorted(by: { naturalLess($0.path, $1.path) }) {
                addImage(e.path)
            }
        }
        return pages
    }

    /// EPUB metadata (dc:title / dc:creator) from the OPF, if present.
    static func epubMeta(data: Data) -> (title: String?, author: String?) {
        guard let all = try? ZipReader.list(in: data),
              let opfEntry = all.first(where: { $0.path.lowercased().hasSuffix(".opf") }),
              let raw = try? ZipReader.extract(opfEntry, from: data),
              let opf = String(data: raw, encoding: .utf8) else { return (nil, nil) }
        func dc(_ name: String) -> String? {
            guard let r = opf.range(of: "<dc:" + name + "[^>]*>([^<]+)</dc:" + name + ">",
                                    options: [.regularExpression, .caseInsensitive]) else { return nil }
            let hit = String(opf[r])
            guard let gt = hit.firstIndex(of: ">"),
                  let lt = hit.lastIndex(of: "<"), gt < lt else { return nil }
            let v = hit[hit.index(after: gt)..<lt]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return v.isEmpty ? nil : v
        }
        return (dc("title"), dc("creator"))
    }

    static func comicFromEPUB(title: String, data: Data) throws -> Comic {
        let pages = try epubPages(data: data)
        guard !pages.isEmpty else { throw fail("EPUB 里没有找到图片页面") }
        let meta = epubMeta(data: data)
        return try makeComic(title: meta.title ?? title,
                             chapters: [("全一话", pages)], author: meta.author)
    }

    static func comicFromPDF(title: String, data: Data) throws -> Comic {
        guard let doc = PDFDocument(data: data), doc.pageCount > 0 else {
            throw fail("PDF 打不开或没有页面")
        }
        var pages: [(name: String, data: Data)] = []
        guard doc.pageCount <= 5000 else { throw fail("PDF 页数太多（\(doc.pageCount) 页），请拆分后再导入") }
        for i in 0..<doc.pageCount {
            try checkDeadline()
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
        if ext == "epub" { return try comicFromEPUB(title: title, data: data) }
        if ext == "pdf" { return try comicFromPDF(title: title, data: data) }
        if imageExts.contains(ext) {
            return try makeComic(title: title, chapters: [("全一话", [(name, data)])])
        }
        if unsupportedExts.contains(ext) { throw fail(unsupportedMessage(name)) }
        // Unknown extension: sniff magic bytes.
        if data.starts(with: [0x50, 0x4B]) { return try comicFromZip(title: title, data: data) }
        if data.starts(with: Array("%PDF".utf8)) { return try comicFromPDF(title: title, data: data) }
        throw fail(unsupportedMessage(name))
    }

    /// Files-app picks: archives/PDFs each become a comic, loose images one comic,
    /// a folder becomes one comic with subfolders as chapters.
    static func importURLs(_ urls: [URL]) throws -> [Comic] {
        var comics: [Comic] = []
        var looseImages: [(name: String, data: Data)] = []
        var unsupported: [String] = []
        for url in urls {
            try checkDeadline()
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue {
                comics.append(try comicFromFolder(url))
                continue
            }
            let ext = url.pathExtension.lowercased()
            let title = url.deletingPathExtension().lastPathComponent
            if archiveExts.contains(ext) {
                comics.append(try comicFromZip(title: title, data: try Data(contentsOf: url, options: .mappedIfSafe)))
            } else if ext == "epub" {
                comics.append(try comicFromEPUB(title: title, data: try Data(contentsOf: url, options: .mappedIfSafe)))
            } else if ext == "pdf" {
                comics.append(try comicFromPDF(title: title, data: try Data(contentsOf: url)))
            } else if imageExts.contains(ext) {
                looseImages.append((url.lastPathComponent, try Data(contentsOf: url)))
            } else {
                unsupported.append(url.lastPathComponent)
            }
        }
        if comics.isEmpty && looseImages.isEmpty && !unsupported.isEmpty {
            throw fail(unsupported.map { unsupportedMessage($0) }.joined(separator: "\n"))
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
        var packChapters: [ChapterData] = []
        var unsupported = 0
        let base = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        var scanned = 0
        for case let file as URL in walker {
            scanned += 1
            guard scanned <= 100_000 else { throw fail("文件夹里文件太多（超过 10 万个），请拆分后再导入") }
            try checkDeadline()
            let ext = file.pathExtension.lowercased()
            let rel = file.path.hasPrefix(base) ? String(file.path.dropFirst(base.count))
                                               : file.lastPathComponent
            if imageExts.contains(ext) {
                if let data = try? Data(contentsOf: file) { entries.append((rel, data)) }
            } else if archiveExts.contains(ext) || ext == "epub" {
                // Packs inside the folder import too, grouped by pack name.
                guard let data = try? Data(contentsOf: file, options: .mappedIfSafe)
                else { continue }
                let packTitle = file.deletingPathExtension().lastPathComponent
                if ext == "epub" {
                    let pages = try epubPages(data: data)
                    if !pages.isEmpty { packChapters.append((packTitle, pages)) }
                } else {
                    for ch in try zipChapterData(data: data, depth: 0) {
                        let title = ch.title == "全一话" ? packTitle
                            : "\(packTitle) · \(ch.title)"
                        packChapters.append((title, ch.pages))
                    }
                }
            } else if unsupportedExts.contains(ext) {
                unsupported += 1
            }
        }
        var chapters = entries.isEmpty ? []
            : groupChapters(entries: entries, rootTitle: "全一话")
        chapters += packChapters.sorted { naturalLess($0.title, $1.title) }
        guard !chapters.isEmpty else {
            if unsupported > 0 {
                throw fail("文件夹里只有 RAR/7z/MOBI 等暂不支持的文件，请先解压或转成 zip/cbz/EPUB")
            }
            throw fail("文件夹里没有图片或压缩包")
        }
        return try makeComic(title: folder.lastPathComponent, chapters: chapters)
    }
}

// MARK: - ZIP reader (stored + deflate, via the central directory)
//
// Parses the central directory first (so data-descriptor entries, flag
// bit 3, work fine), then extracts one entry at a time. Handles Zip64
// sizes/offsets, UTF-8 and GBK/GB18030 file names, and reports specific
// errors instead of silently skipping entries.

enum ZipReader {
    struct Entry {
        var path: String
        var method: Int
        var flags: Int
        var compSize: Int
        var rawSize: Int
        var localOff: Int
    }
    private static func fail(_ msg: String) -> NSError {
        NSError(domain: "ComicReader", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
    }
    private static func u16(_ d: Data, _ off: Int) -> Int {
        Int(d[off]) | (Int(d[off + 1]) << 8)
    }
    private static func u32(_ d: Data, _ off: Int) -> Int {
        Int(d[off]) | (Int(d[off + 1]) << 8) | (Int(d[off + 2]) << 16) | (Int(d[off + 3]) << 24)
    }
    private static func u64(_ d: Data, _ off: Int) -> Int {
        var v: UInt64 = 0
        for k in 0..<8 { v |= UInt64(d[off + k]) << (8 * k) }
        return v > UInt64(Int.max) ? Int.max : Int(v)
    }
    private static func decodeName(_ bytes: [UInt8], flags: Int) -> String {
        if flags & 0x800 != 0, let s = String(bytes: bytes, encoding: .utf8) { return s }
        // No UTF-8 flag: Chinese packs are usually GBK/GB18030.
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s = String(bytes: bytes, encoding: gb) { return s }
        return String(bytes: bytes, encoding: .utf8)
            ?? String(bytes: bytes, encoding: .isoLatin1) ?? ""
    }

    static func list(in data: Data) throws -> [Entry] {
        let count = data.count
        guard count > 22 else { throw fail("不是有效的 zip 文件（文件太小）") }
        var eocd = -1
        let floor = max(0, count - 22 - 65536)
        var i = count - 22
        while i >= floor {
            if data[i] == 0x50, data[i + 1] == 0x4B, data[i + 2] == 0x05, data[i + 3] == 0x06 {
                // Real EOCD: its comment length accounts for the file tail.
                // (The signature can also occur inside file data/comments.)
                let commentLen = u16(data, i + 20)
                if i + 22 + commentLen == count { eocd = i; break }
            }
            i -= 1
        }
        guard eocd >= 0 else {
            throw fail("不是有效的 zip 文件（找不到中央目录，文件可能损坏或不是 zip）")
        }
        var total = u16(data, eocd + 10)
        var pos = u32(data, eocd + 16)
        // Zip64 end-of-central-directory, when the classic fields saturate.
        if total == 0xFFFF || pos == 0xFFFFFFFF {
            let loc = eocd - 20
            guard loc >= 0, u32(data, loc) == 0x07064B50 else {
                throw fail("Zip64 压缩包目录损坏，无法读取")
            }
            let eocd64 = u64(data, loc + 8)
            guard eocd64 >= 0, eocd64 <= count - 56, u32(data, eocd64) == 0x06064B50 else {
                throw fail("Zip64 压缩包目录损坏，无法读取")
            }
            total = u64(data, eocd64 + 32)
            pos = u64(data, eocd64 + 48)
        }
        // Entry-count cap: a corrupt/hostile directory must not send us
        // looping (or allocating) forever. Real comic packs are far below.
        guard total >= 0, total <= 100_000 else {
            throw fail("zip 条目数异常（\(total) 个），文件可能已损坏")
        }
        var out: [Entry] = []
        out.reserveCapacity(total)
        for _ in 0..<total {
            try LocalImporter.checkDeadline()
            guard pos >= 0, pos <= count - 46, u32(data, pos) == 0x02014B50 else {
                throw fail("zip 中央目录损坏（第 \(out.count + 1) 个条目处）")
            }
            let flags = u16(data, pos + 8)
            let method = u16(data, pos + 10)
            var compSize = u32(data, pos + 20)
            var rawSize = u32(data, pos + 24)
            let nameLen = u16(data, pos + 28)
            let extraLen = u16(data, pos + 30)
            let commentLen = u16(data, pos + 32)
            var localOff = u32(data, pos + 42)
            let nameStart = pos + 46
            guard nameLen <= count, extraLen <= count, commentLen <= count,
                  nameStart + nameLen + extraLen + commentLen <= count else {
                throw fail("zip 中央目录损坏（条目名越界）")
            }
            let name = decodeName(Array(data[nameStart..<(nameStart + nameLen)]), flags: flags)
            // Zip64 extra field (0x0001): 8-byte values in raw/comp/offset order,
            // present only for fields that saturated at 0xFFFFFFFF.
            var ex = nameStart + nameLen
            let exEnd = ex + extraLen
            while ex + 4 <= exEnd {
                let tag = u16(data, ex), size = u16(data, ex + 2)
                guard ex + 4 + size <= exEnd else { break }   // malformed extra field
                if tag == 0x0001 {
                    var p = ex + 4
                    if rawSize == 0xFFFFFFFF, p + 8 <= exEnd { rawSize = u64(data, p); p += 8 }
                    if compSize == 0xFFFFFFFF, p + 8 <= exEnd { compSize = u64(data, p); p += 8 }
                    if localOff == 0xFFFFFFFF, p + 8 <= exEnd { localOff = u64(data, p); p += 8 }
                }
                ex += 4 + size
            }
            let nextPos = nameStart + nameLen + extraLen + commentLen
            guard nextPos > pos else {
                throw fail("zip 中央目录损坏（条目位置不前进）")
            }
            pos = nextPos
            out.append(Entry(path: name, method: method, flags: flags,
                             compSize: compSize, rawSize: rawSize, localOff: localOff))
        }
        return out
    }

    static func extract(_ e: Entry, from data: Data) throws -> Data {
        if e.flags & 0x1 != 0 { throw fail("条目已加密，需要密码") }
        // Overflow-safe bounds (Zip64 fields can clamp to Int.max).
        guard e.localOff >= 0, e.localOff <= data.count - 30,
              u32(data, e.localOff) == 0x04034B50 else {
            throw fail("条目数据位置损坏")
        }
        let dataStart = e.localOff + 30 + u16(data, e.localOff + 26) + u16(data, e.localOff + 28)
        guard dataStart >= 0, dataStart <= data.count,
              e.compSize >= 0, e.compSize <= data.count - dataStart else {
            throw fail("条目数据不完整（文件可能没下载全）")
        }
        guard e.rawSize >= 0, e.rawSize <= 512 * 1024 * 1024 else {
            throw fail("条目解开后太大了（\(e.rawSize / 1_048_576) MB），文件可能已损坏")
        }
        let comp = data.subdata(in: dataStart..<(dataStart + e.compSize))
        switch e.method {
        case 0:
            return comp
        case 8:
            guard let raw = inflate(comp, rawSize: e.rawSize) else {
                throw fail("deflate 解压失败（数据损坏）")
            }
            return raw
        default:
            throw fail("不支持的压缩方式 method \(e.method)（如 bzip2/lzma，请重新打包为普通 zip）")
        }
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
