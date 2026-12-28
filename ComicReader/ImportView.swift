import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import Network

struct ImportView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var linkText = ""
    @State private var status = ""
    @State private var busy = false
    @State private var localTitle = ""
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var cacheMB: Double = 0
    @State private var showFileImporter = false
    @StateObject private var lan = LANServer()
    @State private var directLink = ""
    @AppStorage("davServer") private var davServer = ""
    @AppStorage("davUser") private var davUser = ""
    @State private var davPassword = ""
    @State private var davStack: [URL] = []
    @State private var davEntries: [DavEntry] = []
    @State private var davBusy = false
    @AppStorage("opdsServer") private var opdsServer = ""
    @State private var opdsStack: [URL] = []
    @State private var opdsEntries: [OpdsEntry] = []
    @State private var opdsBusy = false
    @State private var alertTitle = ""
    @State private var alertMessage = ""
    @State private var showAlert = false
    @State private var documentsItems: [LocalImporter.DocumentsItem] = []
    @State private var importStartedAt: Date? = nil
    private func presentAlert(_ title: String, _ message: String) {
        alertTitle = title; alertMessage = message; showAlert = true
    }
    private func refreshDocuments() {
        documentsItems = LocalImporter.scanDocuments()
    }
    /// Shared file-import path (picker + App 文件夹): immediate feedback,
    /// busy always cleared, success/failure/timeout all end in an alert.
    private func runFileImport(_ urls: [URL]) {
        guard !urls.isEmpty else {
            status = "没有收到文件，请重新选择"
            presentAlert("导入失败", status)
            return
        }
        busy = true
        importStartedAt = Date()
        status = "已收到文件，导入中…（\(urls.map { $0.lastPathComponent }.joined(separator: "、"))）"
        Task {
            do {
                status = try await store.importFileURLs(urls)
                busy = false
                importStartedAt = nil
                presentAlert("导入成功", status)
            } catch {
                status = "导入失败：\(error.localizedDescription)"
                busy = false
                importStartedAt = nil
                presentAlert("导入失败", error.localizedDescription)
            }
            refreshDocuments()
        }
    }
    private func documentsIcon(_ item: LocalImporter.DocumentsItem) -> String {
        if item.isDir { return "folder" }
        switch item.url.pathExtension.lowercased() {
        case "zip", "cbz": return "doc.zipper"
        case "epub": return "book"
        case "pdf": return "doc.richtext"
        case "rar", "cbr", "7z", "mobi", "azw", "azw3", "kfx": return "exclamationmark.triangle"
        default: return "photo"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if busy || !status.isEmpty {
                    Section {
                        HStack(spacing: 10) {
                            if busy { ProgressView() }
                            Text(status.isEmpty ? "导入中…" : status)
                                .font(.callout)
                        }
                    }
                }
                Section("网页链接导入") {
                    TextField("粘贴网页网址，如 example.com/page", text: $linkText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    Button(busy ? "导入中…" : "导入并加入书架") {
                        busy = true; status = ""
                        Task {
                            do {
                                let n = try await store.importChapterLink(linkText)
                                status = "好了，已导入 \(n) 页并加入书架"
                                linkText = ""
                            } catch { status = error.localizedDescription }
                            busy = false
                        }
                    }.disabled(busy || linkText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Section("本地文件导入") {
                    Button {
                        status = "已打开文件选择器，选好文件点「打开」；文件已在耄耄漫画文件夹里的话，用下面「App 文件夹」直接点更稳"
                        showFileImporter = true
                    } label: {
                        Label(busy ? "导入中，请稍候…" : "从「文件」导入 zip/cbz、EPUB、PDF、图片或文件夹",
                              systemImage: "folder.badge.plus")
                    }.disabled(busy)
                    Text("导入你自己的文件：压缩包/文件夹里的子文件夹各成一话，嵌套的 zip/cbz/EPUB 会自动解开，图片按文件名顺序排；可多选。RAR/7z/MOBI 暂不支持。")
                        .font(.footnote).foregroundColor(.secondary)
                    TextField("漫画名（选图片时用，可留空）", text: $localTitle)
                    PhotosPicker(selection: $pickerItems, matching: .images) {
                        Label("多选相册图片拼成一本漫画", systemImage: "photo.on.rectangle.angled")
                    }
                    .onChange(of: pickerItems) { items in
                        guard !items.isEmpty else { return }
                        busy = true; status = "导入图片中…"
                        Task {
                            var datas: [Data] = []
                            for item in items {
                                if let d = try? await item.loadTransferable(type: Data.self) { datas.append(d) }
                            }
                            busy = false
                            if !datas.isEmpty {
                                store.importLocalImages(title: localTitle, datas: datas)
                                status = "已导入 \(datas.count) 张本地图片，去书架看吧"
                                presentAlert("导入成功", status)
                            } else {
                                status = "图片读取失败，请重试"
                                presentAlert("导入失败", status)
                            }
                            pickerItems = []
                        }
                    }
                }
                Section("App 文件夹") {
                    Text("把 zip/cbz、EPUB、PDF 或图片文件夹放进「文件」App 的「耄耄漫画」文件夹，这里会直接列出来，点一下就导入书架（不用走文件选择器）。")
                        .font(.footnote).foregroundColor(.secondary)
                    if documentsItems.isEmpty {
                        Text("App 文件夹里还没有可导入的文件")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    ForEach(documentsItems) { item in
                        Button {
                            runFileImport([item.url])
                        } label: {
                            HStack {
                                Image(systemName: documentsIcon(item))
                                Text(item.name).lineLimit(1).foregroundColor(.primary)
                                Spacer()
                                if item.isDir {
                                    Text("文件夹").font(.caption).foregroundColor(.secondary)
                                } else if item.size > 0 {
                                    Text(String(format: "%.1f MB", Double(item.size) / 1_048_576))
                                        .font(.caption).foregroundColor(.secondary)
                                }
                                Image(systemName: "arrow.down.circle")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                        }.disabled(busy)
                    }
                    Button {
                        refreshDocuments()
                    } label: {
                        Label("刷新 App 文件夹", systemImage: "arrow.clockwise")
                    }.disabled(busy)
                }
                Section("局域网传书") {
                    if lan.running {
                        Text("电脑浏览器打开：\(lan.address)")
                            .font(.callout).textSelection(.enabled)
                        Text("选你自己的 zip/cbz、EPUB、PDF 或图片上传，手机会自动导入书架。传完记得关闭。")
                            .font(.footnote).foregroundColor(.secondary)
                        Button("关闭传书服务", role: .destructive) { lan.stop() }
                    } else {
                        Button {
                            lan.start()
                        } label: {
                            Label("开启局域网传书（端口 8080）", systemImage: "wifi")
                        }
                    }
                    Text(lan.status).font(.footnote).foregroundColor(.secondary)
                }
                Section("网盘导入（WebDAV）") {
                    TextField("服务器地址，如 https://dav.example.com/dav", text: $davServer)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    TextField("账号", text: $davUser)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("密码", text: $davPassword)
                    HStack {
                        Button(davBusy ? "连接中…" : "连接并列目录") { davConnect() }
                            .disabled(davBusy || davServer.trimmingCharacters(in: .whitespaces).isEmpty)
                        if davStack.count > 1 {
                            Spacer()
                            Button("返回上级") { davBack() }.disabled(davBusy)
                        }
                    }
                    ForEach(davEntries) { entry in
                        Button {
                            if entry.isDir { davEnter(entry.url) } else { davDownload(entry) }
                        } label: {
                            HStack {
                                Image(systemName: entry.isDir ? "folder" : "doc.zipper")
                                Text(entry.name).lineLimit(1).foregroundColor(.primary)
                                Spacer()
                                if !entry.isDir, entry.size > 0 {
                                    Text(String(format: "%.1f MB", Double(entry.size) / 1_048_576))
                                        .font(.caption).foregroundColor(.secondary)
                                }
                                if entry.isDir {
                                    Image(systemName: "chevron.right").font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }.disabled(davBusy)
                    }
                }
                Section("OPDS 书库导入") {
                    TextField("OPDS 地址，如 https://example.com/opds", text: $opdsServer)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    HStack {
                        Button(opdsBusy ? "连接中…" : "连接并列书目") { opdsConnect() }
                            .disabled(opdsBusy || opdsServer.trimmingCharacters(in: .whitespaces).isEmpty)
                        if opdsStack.count > 1 {
                            Spacer()
                            Button("返回上级") { opdsBack() }.disabled(opdsBusy)
                        }
                    }
                    ForEach(opdsEntries) { entry in
                        Button {
                            if let nav = entry.navURL { opdsEnter(nav) }
                            else if let dl = entry.downloadURL { opdsDownload(entry, url: dl) }
                        } label: {
                            HStack {
                                Image(systemName: entry.navURL != nil ? "folder" : "book")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title).lineLimit(1).foregroundColor(.primary)
                                    if let author = entry.author, !author.isEmpty {
                                        Text(author).font(.caption).foregroundColor(.secondary)
                                    }
                                }
                                Spacer()
                                if entry.navURL != nil {
                                    Image(systemName: "chevron.right").font(.caption)
                                        .foregroundColor(.secondary)
                                } else {
                                    Image(systemName: "arrow.down.circle").font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }.disabled(opdsBusy)
                    }
                    Text("连接你自己的 OPDS 书库（如 Kavita、Komga、Calibre），点书目下载导入书架。")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Section("直链下载导入") {
                    TextField("粘贴 zip/cbz、EPUB、PDF 或图片的直链", text: $directLink)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    Button(busy ? "下载中…" : "下载并加入书架") { downloadDirect() }
                        .disabled(busy || directLink.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Section("缓存") {
                    HStack {
                        Text("已缓存页面图片")
                        Spacer()
                        Text(String(format: "%.1f MB", cacheMB)).foregroundColor(.secondary)
                    }
                    Button("清除图片缓存", role: .destructive) {
                        ImageLoader.clearCache(); cacheMB = 0
                    }
                    Text("读过的页面会缓存在手机里，之后翻页不用再等来源网页，断网也能看。")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .navigationTitle("导入")
            .overlay {
                if busy {
                    ZStack {
                        Color.black.opacity(0.35).ignoresSafeArea()
                        VStack(spacing: 12) {
                            ProgressView().controlSize(.large)
                            Text(status.isEmpty ? "导入中…" : status)
                                .font(.callout).multilineTextAlignment(.center)
                            if let importStartedAt {
                                TimelineView(.periodic(from: importStartedAt, by: 1)) { context in
                                    Text("已用时 \(max(0, Int(context.date.timeIntervalSince(importStartedAt)))) 秒")
                                        .font(.footnote).foregroundColor(.secondary)
                                }
                            }
                            Text("大文件解压需要一点时间，请不要关闭 App")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .padding(.horizontal, 40)
                    }
                }
            }
            .alert(alertTitle, isPresented: $showAlert) {
                Button("好", role: .cancel) { }
            } message: {
                Text(alertMessage)
            }
            .onAppear {
                refreshDocuments()
                cacheMB = ImageLoader.cacheSizeMB()
                lan.onImport = { name, data in
                    Task {
                        do {
                            let title = try await store.importData(name: name, data: data)
                            lan.note("已收到并导入《\(title)》，去书架看吧")
                        } catch {
                            lan.note("导入 \(name) 失败：\(error.localizedDescription)")
                        }
                    }
                }
            }
            .fileImporter(isPresented: $showFileImporter,
                          allowedContentTypes: [.zip, .pdf, .image, .folder, .epub,
                                                UTType(filenameExtension: "cbz") ?? .data,
                                                UTType(filenameExtension: "rar") ?? .data,
                                                UTType(filenameExtension: "7z") ?? .data,
                                                UTType(filenameExtension: "mobi") ?? .data,
                                                UTType(filenameExtension: "azw3") ?? .data],
                          allowsMultipleSelection: true) { result in
                // Immediate feedback the moment the picker answers, so a
                // tap on 「打开」 never looks like nothing happened.
                switch result {
                case .success(let urls):
                    runFileImport(urls)
                case .failure(let error):
                    busy = false
                    importStartedAt = nil
                    status = "选择文件失败：\(error.localizedDescription)"
                    presentAlert("导入失败", status)
                }
            }
        }
    }

    // MARK: WebDAV actions
    private func davBaseURL() -> URL? {
        var raw = davServer.trimmingCharacters(in: .whitespaces)
        if !raw.contains("://") { raw = "https://" + raw }
        if !raw.hasSuffix("/") { raw += "/" }
        return URL(string: raw)
    }
    private func davConnect() {
        guard let base = davBaseURL() else { status = "服务器地址格式不对"; return }
        davStack = [base]
        davLoad(base)
    }
    private func davEnter(_ url: URL) {
        davStack.append(url)
        davLoad(url)
    }
    private func davBack() {
        guard davStack.count > 1 else { return }
        davStack.removeLast()
        if let top = davStack.last { davLoad(top) }
    }
    private func davLoad(_ url: URL) {
        davBusy = true; status = ""
        Task {
            do {
                davEntries = try await WebDAV.list(url, user: davUser, password: davPassword)
                if davEntries.isEmpty { status = "这个目录是空的（或没有可导入的文件）" }
            } catch {
                status = "WebDAV 连接失败：\(error.localizedDescription)"
                davEntries = []
            }
            davBusy = false
        }
    }
    private func davDownload(_ entry: DavEntry) {
        davBusy = true; status = "下载 \(entry.name) 中…"
        Task {
            do {
                let data = try await WebDAV.download(entry.url, user: davUser, password: davPassword)
                let title = try await store.importData(name: entry.name, data: data)
                status = "已导入《\(title)》，去书架看吧"
            } catch {
                status = "下载导入失败：\(error.localizedDescription)"
            }
            davBusy = false
        }
    }
    // MARK: OPDS actions
    private func opdsConnect() {
        var raw = opdsServer.trimmingCharacters(in: .whitespaces)
        if !raw.contains("://") { raw = "https://" + raw }
        guard let url = URL(string: raw) else { status = "OPDS 地址格式不对"; return }
        opdsStack = [url]
        opdsLoad(url)
    }
    private func opdsEnter(_ url: URL) {
        opdsStack.append(url)
        opdsLoad(url)
    }
    private func opdsBack() {
        guard opdsStack.count > 1 else { return }
        opdsStack.removeLast()
        if let top = opdsStack.last { opdsLoad(top) }
    }
    private func opdsLoad(_ url: URL) {
        opdsBusy = true; status = ""
        Task {
            do {
                opdsEntries = try await OPDS.list(url)
                if opdsEntries.isEmpty { status = "这个 OPDS 目录里没有可导入的书目" }
            } catch {
                status = "OPDS 连接失败：\(error.localizedDescription)"
                opdsEntries = []
            }
            opdsBusy = false
        }
    }
    private func opdsDownload(_ entry: OpdsEntry, url: URL) {
        opdsBusy = true; status = "下载《\(entry.title)》中…"
        Task {
            do {
                var req = URLRequest(url: url)
                req.setValue(Fetcher.userAgent, forHTTPHeaderField: "User-Agent")
                req.timeoutInterval = 120
                let (data, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                    throw NSError(domain: "ComicReader", code: http.statusCode,
                                  userInfo: [NSLocalizedDescriptionKey: "服务器返回 \(http.statusCode)"])
                }
                var name = resp.suggestedFilename ?? url.lastPathComponent
                if (name as NSString).pathExtension.isEmpty {
                    name = entry.title + "." + (entry.fileExt ?? "zip")
                }
                let title = try await store.importData(name: name, data: data)
                status = "已导入《\(title)》，去书架看吧"
                presentAlert("导入成功", status)
            } catch {
                status = "OPDS 下载导入失败：\(error.localizedDescription)"
                presentAlert("导入失败", error.localizedDescription)
            }
            opdsBusy = false
        }
    }
    private func downloadDirect() {
        let raw = directLink.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: raw), url.scheme != nil else {
            status = "直链格式不对"; return
        }
        busy = true; status = "下载中…"
        Task {
            do {
                var req = URLRequest(url: url)
                req.setValue(Fetcher.userAgent, forHTTPHeaderField: "User-Agent")
                let (data, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                    throw NSError(domain: "ComicReader", code: http.statusCode,
                                  userInfo: [NSLocalizedDescriptionKey: "服务器返回 \(http.statusCode)"])
                }
                let name = resp.suggestedFilename ?? url.lastPathComponent
                let title = try await store.importData(name: name, data: data)
                status = "已导入《\(title)》，去书架看吧"
                directLink = ""
            } catch {
                status = "直链导入失败：\(error.localizedDescription)"
            }
            busy = false
        }
    }
}

// MARK: - OPDS client (Atom feed: navigation + acquisition links)

struct OpdsEntry: Identifiable {
    let id = UUID()
    let title: String
    let author: String?
    let navURL: URL?        // subsection feed to drill into
    let downloadURL: URL?   // acquisition link to download
    let fileExt: String?
}

enum OPDS {
    static func list(_ url: URL) async throws -> [OpdsEntry] {
        var req = URLRequest(url: url)
        req.setValue(Fetcher.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/atom+xml, application/xml, text/xml",
                     forHTTPHeaderField: "Accept")
        req.timeoutInterval = 60
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "ComicReader", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "服务器返回 \(http.statusCode)（OPDS 可能需要登录，暂不支持账号密码）"])
        }
        let parser = OpdsParser(base: resp.url ?? url)
        let xml = XMLParser(data: data)
        xml.shouldProcessNamespaces = true
        xml.delegate = parser
        guard xml.parse() else {
            throw NSError(domain: "ComicReader", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "OPDS 目录解析失败，地址可能不对"])
        }
        return parser.entries
    }
}

final class OpdsParser: NSObject, XMLParserDelegate {
    private let base: URL
    var entries: [OpdsEntry] = []
    private var inEntry = false
    private var inAuthor = false
    private var title = ""
    private var author: String? = nil
    private var navURL: URL? = nil
    private var downloadURL: URL? = nil
    private var fileExt: String? = nil
    private var text = ""
    private static let bookExts = ["zip", "cbz", "epub", "pdf"]

    init(base: URL) { self.base = base }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text = ""
        switch elementName {
        case "entry":
            inEntry = true; title = ""; author = nil
            navURL = nil; downloadURL = nil; fileExt = nil
        case "author":
            inAuthor = true
        case "link":
            guard inEntry, let href = attributeDict["href"],
                  let url = URL(string: href, relativeTo: base)?.absoluteURL else { return }
            let rel = (attributeDict["rel"] ?? "").lowercased()
            let type = (attributeDict["type"] ?? "").lowercased()
            let ext = url.pathExtension.lowercased()
            if rel.contains("acquisition") || Self.bookExts.contains(ext)
                || type.contains("epub") || type.contains("zip")
                || type.contains("pdf") || type.contains("cbz") {
                // Prefer a format we can actually import.
                let candidateExt = Self.bookExts.contains(ext) ? ext
                    : (type.contains("epub") ? "epub"
                       : type.contains("pdf") ? "pdf"
                       : type.contains("cbz") ? "cbz" : "zip")
                if downloadURL == nil {
                    downloadURL = url; fileExt = candidateExt
                }
            } else if type.contains("atom") || rel.contains("subsection")
                        || rel == "http://opds-spec.org/catalog" {
                if navURL == nil { navURL = url }
            }
        default:
            break
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "title":
            if inEntry, title.isEmpty { title = value }
        case "name":
            if inEntry, inAuthor, !value.isEmpty { author = value }
        case "author":
            inAuthor = false
        case "entry":
            if inEntry, navURL != nil || downloadURL != nil {
                entries.append(OpdsEntry(
                    title: title.isEmpty ? "未命名" : title,
                    author: author,
                    navURL: downloadURL == nil ? navURL : nil,
                    downloadURL: downloadURL,
                    fileExt: fileExt))
            }
            inEntry = false
        default:
            break
        }
        text = ""
    }
}

// MARK: - WebDAV client

struct DavEntry: Identifiable {
    var id: String { url.absoluteString }
    let name: String
    let url: URL
    let isDir: Bool
    let size: Int
}

enum WebDAV {
    private static func request(_ url: URL, method: String, user: String, password: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 60
        if !user.isEmpty {
            let token = Data("\(user):\(password)".utf8).base64EncodedString()
            req.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        return req
    }
    private static func check(_ resp: URLResponse) throws {
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            let hint = http.statusCode == 401 ? "（账号或密码不对）" : ""
            throw NSError(domain: "ComicReader", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "服务器返回 \(http.statusCode)\(hint)"])
        }
    }
    static func list(_ url: URL, user: String, password: String) async throws -> [DavEntry] {
        var req = request(url, method: "PROPFIND", user: user, password: password)
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <propfind xmlns="DAV:"><prop><displayname/><resourcetype/><getcontentlength/></prop></propfind>
        """.utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        try check(resp)
        let parser = DavParser()
        let xml = XMLParser(data: data)
        xml.shouldProcessNamespaces = true
        xml.delegate = parser
        xml.parse()
        let selfPath = url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path
        var entries: [DavEntry] = []
        for raw in parser.items {
            guard let entryURL = URL(string: raw.href, relativeTo: url)?.absoluteURL else { continue }
            var path = entryURL.path
            if path.hasSuffix("/") { path = String(path.dropLast()) }
            if path == selfPath { continue }   // the directory itself
            let name = raw.display.isEmpty
                ? entryURL.lastPathComponent.removingPercentEncoding ?? entryURL.lastPathComponent
                : raw.display
            if !raw.isDir && !LocalImporter.isSupportedFile(name) { continue }
            entries.append(DavEntry(name: name, url: entryURL, isDir: raw.isDir, size: raw.size))
        }
        return entries.sorted {
            if $0.isDir != $1.isDir { return $0.isDir }
            return LocalImporter.naturalLess($0.name, $1.name)
        }
    }
    static func download(_ url: URL, user: String, password: String) async throws -> Data {
        let (data, resp) = try await URLSession.shared.data(
            for: request(url, method: "GET", user: user, password: password))
        try check(resp)
        return data
    }
}

final class DavParser: NSObject, XMLParserDelegate {
    struct Raw { var href = ""; var display = ""; var isDir = false; var size = 0 }
    var items: [Raw] = []
    private var current: Raw? = nil
    private var text = ""
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text = ""
        if elementName == "response" { current = Raw() }
        if elementName == "collection" { current?.isDir = true }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "href": current?.href = value
        case "displayname": current?.display = value
        case "getcontentlength": current?.size = Int(value) ?? 0
        case "response":
            if let current, !current.href.isEmpty { items.append(current) }
            current = nil
        default: break
        }
        text = ""
    }
}

// MARK: - LAN upload server (plain HTTP on :8080, multipart/form-data)

final class LANServer: ObservableObject {
    @Published var running = false
    @Published var address = ""
    @Published var status = "未开启"
    var onImport: ((String, Data) -> Void)? = nil
    private var listener: NWListener? = nil
    private let queue = DispatchQueue(label: "maomao.lan", qos: .userInitiated)

    func note(_ msg: String) {
        DispatchQueue.main.async { self.status = msg }
    }
    func start() {
        guard listener == nil else { return }
        do {
            let l = try NWListener(using: .tcp, on: 8080)
            listener = l
            l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            l.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self.running = true
                        let ip = Self.localIP() ?? "手机IP"
                        self.address = "http://\(ip):8080"
                        self.status = "传书服务已开启，等待电脑上传…"
                    case .failed(let error):
                        self.running = false
                        self.status = "开启失败：\(error.localizedDescription)（端口可能被占用）"
                        self.listener = nil
                    case .cancelled:
                        self.running = false
                    default:
                        break
                    }
                }
            }
            l.start(queue: queue)
        } catch {
            status = "开启失败：\(error.localizedDescription)"
        }
    }
    func stop() {
        listener?.cancel()
        listener = nil
        running = false
        status = "已关闭"
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }
    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let req = Self.parseRequest(buf) {
                self.respond(conn, req: req)
            } else if isComplete || error != nil {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private struct Request {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }
    /// Returns nil until headers + full Content-Length body have arrived.
    private static func parseRequest(_ buf: Data) -> Request? {
        let sep = Data("\r\n\r\n".utf8)
        guard let headRange = buf.range(of: sep) else { return nil }
        let head = String(decoding: buf.subdata(in: buf.startIndex..<headRange.lowerBound), as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ").map(String.init)
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headRange.upperBound
        guard buf.count - bodyStart >= length else { return nil }
        let body = length > 0 ? buf.subdata(in: bodyStart..<(bodyStart + length)) : Data()
        return Request(method: parts[0], path: parts[1], headers: headers, body: body)
    }

    private func respond(_ conn: NWConnection, req: Request) {
        var html: String
        if req.method == "GET" {
            html = Self.uploadPage
        } else if req.method == "POST" {
            let files = Self.parseMultipart(body: req.body, contentType: req.headers["content-type"] ?? "")
            if files.isEmpty {
                html = Self.page(title: "没收到文件", body: "<p>没有解析到上传文件，请重试。</p>")
            } else {
                let names = files.map { $0.name }.joined(separator: "、")
                DispatchQueue.main.async {
                    self.status = "收到 \(files.count) 个文件，导入中…"
                    for f in files { self.onImport?(f.name, f.data) }
                }
                html = Self.page(title: "上传成功",
                                 body: "<p>已收到：\(names)</p><p>手机正在导入书架，可以继续传下一本。</p>")
            }
        } else {
            html = Self.page(title: "不支持", body: "<p>不支持这个请求。</p>")
        }
        let body = Data(html.utf8)
        var head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    /// Split multipart/form-data into (filename, bytes) parts.
    static func parseMultipart(body: Data, contentType: String) -> [(name: String, data: Data)] {
        guard let marker = contentType.range(of: "boundary=") else { return [] }
        var boundary = String(contentType[marker.upperBound...])
            .trimmingCharacters(in: .whitespaces)
        if boundary.hasPrefix("\"") && boundary.hasSuffix("\"") && boundary.count >= 2 {
            boundary = String(boundary.dropFirst().dropLast())
        }
        if let semi = boundary.firstIndex(of: ";") { boundary = String(boundary[..<semi]) }
        let delim = Data("--\(boundary)".utf8)
        var cuts: [Range<Data.Index>] = []
        var searchFrom = body.startIndex
        while let r = body.range(of: delim, in: searchFrom..<body.endIndex) {
            cuts.append(r)
            searchFrom = r.upperBound
        }
        guard cuts.count >= 2 else { return [] }
        var files: [(name: String, data: Data)] = []
        for idx in 0..<(cuts.count - 1) {
            var part = body.subdata(in: cuts[idx].upperBound..<cuts[idx + 1].lowerBound)
            if part.starts(with: [0x2D, 0x2D]) { continue }        // closing "--"
            if part.starts(with: [0x0D, 0x0A]) { part = part.dropFirst(2) }
            if part.suffix(2) == Data([0x0D, 0x0A]) { part = part.dropLast(2) }
            let sep = Data("\r\n\r\n".utf8)
            guard let headRange = part.range(of: sep) else { continue }
            let head = String(decoding: part.subdata(in: part.startIndex..<headRange.lowerBound),
                              as: UTF8.self)
            guard let name = filename(in: head), !name.isEmpty else { continue }
            let data = part.subdata(in: headRange.upperBound..<part.endIndex)
            files.append((name, data))
        }
        return files
    }
    private static func filename(in head: String) -> String? {
        guard let start = head.range(of: "filename=\"") else { return nil }
        let rest = head[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let raw = String(rest[..<end])
        // Browsers may send a full Windows path; keep just the file name.
        return raw.split(separator: "\\").last.map(String.init) ?? raw
    }

    private static func page(title: String, body: String) -> String {
        """
        <!DOCTYPE html><html lang="zh"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(title) · 耄耄漫画传书</title>
        <style>body{font-family:-apple-system,sans-serif;margin:40px auto;max-width:520px;padding:0 20px;color:#222}
        h1{font-size:22px}button{background:#0a84ff;color:#fff;border:0;border-radius:10px;
        padding:12px 22px;font-size:16px;margin-top:16px}input{margin-top:12px}</style></head>
        <body><h1>\(title)</h1>\(body)<p><a href="/">继续传书</a></p></body></html>
        """
    }
    private static var uploadPage: String {
        page(title: "耄耄漫画 · 局域网传书", body: """
        <p>选择 zip/cbz、PDF 或图片文件（可多选），点上传就会进手机书架。</p>
        <form method="post" action="/upload" enctype="multipart/form-data">
        <input type="file" name="file" multiple accept=".zip,.cbz,.epub,.pdf,image/*"><br>
        <button type="submit">上传到手机</button></form>
        """)
    }

    static func localIP() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var result: String? = nil
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let iface = cur.pointee
            if iface.ifa_addr.pointee.sa_family == UInt8(AF_INET),
               String(cString: iface.ifa_name) == "en0" {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(iface.ifa_addr, socklen_t(iface.ifa_addr.pointee.sa_len),
                            &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                result = String(cString: host)
            }
            ptr = iface.ifa_next
        }
        return result
    }
}
