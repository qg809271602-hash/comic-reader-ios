import SwiftUI

struct SiteCrawlView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var urlText = ""
    @State private var showSettings = false
    @AppStorage("crawlAutoResumeAfterNetwork") private var autoResume = true
    var body: some View {
        NavigationStack {
            List {
                Section("网页内容导入") {
                    TextField("输入网页网址，如 example.com", text: $urlText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                    if !store.isCrawling, let pending = store.pendingCrawl {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("有未完成的网页导入", systemImage: "clock.arrow.circlepath")
                                .font(.subheadline).bold()
                            Text("\(pending.displayName)\(pending.siteName == nil ? "" : "（\(pending.hostName)）")：已处理 \(pending.visited.count) 页，整理出 \(pending.catalog.count) 本目录，队列还剩 \(pending.queue.count) 页")
                                .font(.footnote).foregroundColor(.secondary)
                            HStack {
                                Button("继续导入") { Task { await store.resumePendingCrawl() } }
                                    .buttonStyle(.borderedProminent)
                                Spacer()
                                Button("放弃", role: .destructive) { store.abandonPendingCrawl() }
                            }
                        }
                    }
                    if store.isCrawling {
                        ProgressView(value: store.crawlProgress)
                        if store.crawlWaitingNetwork {
                            Label(autoResume ? "网络中断，已保存进度，恢复网络后自动继续"
                                             : "网络中断，已保存进度，恢复网络后点「继续」接着导入",
                                  systemImage: "wifi.slash")
                                .font(.footnote).foregroundColor(.orange)
                        } else if store.crawlManuallyPaused {
                            Label("已暂停，进度已保存，杀掉 App 回来也能继续", systemImage: "pause.circle")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                        HStack {
                            if store.crawlManuallyPaused {
                                Button("继续") { store.resumeCrawl() }
                            } else {
                                Button("暂停") { store.pauseCrawl() }
                                if store.crawlWaitingNetwork {
                                    Button(autoResume ? "立即重试" : "继续") { store.resumeCrawl() }
                                }
                            }
                            Spacer()
                            Button("停止", role: .destructive) { store.cancelCrawl() }
                        }
                    } else {
                        Button("开始导入网页目录") {
                            Task { await store.crawlSite(urlText) }
                        }.disabled(urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if !store.crawlStatus.isEmpty {
                        Text(store.crawlStatus).font(.footnote).foregroundColor(.secondary)
                    }
                    Text("输入网址后，应用会顺着网页中的链接整理图片目录，页面较多时可能需要几分钟；可以暂停，进度会保存，关闭 App 或断网后回来都能继续，断网恢复后还会自动继续。需要登录或限制访问的网页可能导入不到，可改用「导入」粘贴单个网页链接。请只导入你拥有权利或已获授权的内容。")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Section("已导入的网页目录") {
                    if store.sites.isEmpty {
                        Text("还没有导入过网页目录").foregroundColor(.secondary)
                    }
                    ForEach(store.sites) { site in
                        NavigationLink {
                            CatalogView(siteID: site.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(site.name)
                                Text(site.name == site.hostName
                                     ? "\(site.comics.count) 本漫画 · 访问 \(site.pagesVisited) 页"
                                     : "\(site.hostName) · \(site.comics.count) 本漫画 · 访问 \(site.pagesVisited) 页")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                    .onDelete { idx in for i in idx { store.deleteSite(store.sites[i]) } }
                }
            }
            .navigationTitle("网页导入")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                }
            }
            .sheet(isPresented: $showSettings) { CrawlSettingsView() }
        }
    }
}

// MARK: - Settings (gear button on the 网页导入 tab)
struct CrawlSettingsView: View {
    @EnvironmentObject var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage("crawlMaxPages") private var maxPages = 2000
    @AppStorage("crawlAutoResumeAfterNetwork") private var autoResume = true
    @State private var confirmClear = false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("单次导入页数上限", selection: $maxPages) {
                        Text("500 页").tag(500)
                        Text("1000 页").tag(1000)
                        Text("2000 页").tag(2000)
                        Text("5000 页").tag(5000)
                    }
                    Toggle("断网恢复后自动继续", isOn: $autoResume)
                } header: {
                    Text("网页导入选项")
                } footer: {
                    Text("页数上限对新导入和续传都生效，页面较多的网页可调大些。自动继续关掉后，断网暂停的导入要等你点「继续」才会接着进行；手动暂停从来不会自动恢复。")
                }
                Section("未完成导入存档") {
                    if let pending = store.pendingCrawl {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(pending.displayName)
                            Text("\(pending.hostName) · 已处理 \(pending.visited.count) 页 · 整理出 \(pending.catalog.count) 本目录 · 队列还剩 \(pending.queue.count) 页")
                                .font(.caption).foregroundColor(.secondary)
                        }
                        Button("清除未完成导入存档", role: .destructive) { confirmClear = true }
                            .disabled(store.isCrawling)
                        if store.isCrawling {
                            Text("导入进行中，先停止再清除存档。")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                    } else {
                        Text("没有未完成的导入存档").foregroundColor(.secondary)
                    }
                }
                Section("关于") {
                    NavigationLink("应用定位") {
                        ComplianceTextView(title: "应用定位", text: AppCompliance.positioning)
                    }
                    NavigationLink("用户协议") {
                        ComplianceTextView(title: "用户协议", text: AppCompliance.userAgreement)
                    }
                    NavigationLink("隐私政策") {
                        ComplianceTextView(title: "隐私政策", text: AppCompliance.privacyPolicy)
                    }
                    NavigationLink("版权投诉") {
                        ComplianceTextView(title: "版权投诉", text: AppCompliance.copyrightComplaint)
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog("清除未完成导入存档？已整理的目录不受影响。",
                                isPresented: $confirmClear, titleVisibility: .visible) {
                Button("清除存档", role: .destructive) { store.abandonPendingCrawl() }
                Button("取消", role: .cancel) {}
            }
        }
    }
}

struct CatalogView: View {
    @EnvironmentObject var store: LibraryStore
    let siteID: UUID
    @State private var query = ""
    var site: SiteCatalog? { store.sites.first(where: { $0.id == siteID }) }
    var filtered: [CatalogComic] {
        let all = site?.comics ?? []
        let matched = query.isEmpty ? all : all.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || ($0.author ?? "").localizedCaseInsensitiveContains(query)
        }
        // Same author together (unknown author last), then by title.
        return matched.sorted {
            let a = ($0.author ?? "").trimmingCharacters(in: .whitespaces)
            let b = ($1.author ?? "").trimmingCharacters(in: .whitespaces)
            if a.isEmpty != b.isEmpty { return b.isEmpty }
            if a != b { return a.localizedStandardCompare(b) == .orderedAscending }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }
    var body: some View {
        List {
            if let site, site.name != site.hostName {
                Section {
                    Label(site.hostName, systemImage: "globe")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            ForEach(filtered) { comic in
            NavigationLink {
                CatalogComicView(comic: comic)
            } label: {
                HStack(spacing: 12) {
                    RemoteImage(urlString: comic.coverURL, referer: comic.url)
                        .frame(width: 48, height: 64).background(Color.secondary.opacity(0.12))
                        .cornerRadius(6).clipped()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(comic.title).lineLimit(2)
                        if let author = comic.author, !author.isEmpty {
                            Text("作者：\(author)").font(.caption).foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        Text(comic.chapters.isEmpty ? "暂无章节目录" : "\(comic.chapters.count) 话")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            }
        }
        .searchable(text: $query, prompt: "搜索漫画")
        .navigationTitle(site?.name ?? "目录")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct CatalogComicView: View {
    @EnvironmentObject var store: LibraryStore
    let comic: CatalogComic
    @State private var added = false
    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    RemoteImage(urlString: comic.coverURL, referer: comic.url)
                        .frame(width: 84, height: 112).background(Color.secondary.opacity(0.12))
                        .cornerRadius(8).clipped()
                    VStack(alignment: .leading, spacing: 8) {
                        Text(comic.title).font(.headline)
                        if let author = comic.author, !author.isEmpty {
                            Text("作者：\(author)").font(.subheadline).foregroundColor(.secondary)
                        }
                        Text("共 \(comic.chapters.count) 话").font(.subheadline).foregroundColor(.secondary)
                        Button(added ? "已加入书架 ✓" : "加入书架") {
                            store.addToShelf(comic); added = true
                        }.buttonStyle(.borderedProminent).disabled(added)
                    }
                }
            }
            Section("章节") {
                ForEach(comic.chapters) { chapter in
                    NavigationLink {
                        ReaderView(comic: Comic(title: comic.title, coverURL: comic.coverURL,
                                                sourceURL: comic.url, author: comic.author,
                                                chapters: comic.chapters),
                                   chapter: chapter, ephemeral: true)
                    } label: { Text(chapter.title).lineLimit(1) }
                }
            }
        }
        .navigationTitle(comic.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}


/// Plain-text page for 关于 / 协议 / 隐私 / 版权投诉.
struct ComplianceTextView: View {
    let title: String
    let text: String
    var body: some View {
        ScrollView {
            Text(text)
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
