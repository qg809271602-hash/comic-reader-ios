import SwiftUI

struct SiteCrawlView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var urlText = ""
    @State private var paused = false
    var body: some View {
        NavigationStack {
            List {
                Section("抓取整个网站") {
                    TextField("漫画站首页网址，如 example.com", text: $urlText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                    if store.isCrawling {
                        ProgressView(value: store.crawlProgress)
                        HStack {
                            Button(paused ? "继续" : "暂停") {
                                paused.toggle()
                                if paused { store.pauseCrawl() } else { store.resumeCrawl() }
                            }
                            Spacer()
                            Button("停止", role: .destructive) { store.cancelCrawl(); paused = false }
                        }
                    } else {
                        Button("开始抓全站目录") {
                            paused = false
                            Task { await store.crawlSite(urlText) }
                        }.disabled(urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if !store.crawlStatus.isEmpty {
                        Text(store.crawlStatus).font(.footnote).foregroundColor(.secondary)
                    }
                    Text("会顺着分类、书库、分页和每本漫画的详情页抓全站目录，大站可能要几分钟，可以暂停，抓到的目录会实时保存。有反爬或需要登录的站会抓不到，那种站请用「导入」逐话抓。")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Section("已抓取的站点") {
                    if store.sites.isEmpty {
                        Text("还没有抓过站点").foregroundColor(.secondary)
                    }
                    ForEach(store.sites) { site in
                        NavigationLink {
                            CatalogView(siteID: site.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(site.name)
                                Text("\(site.comics.count) 本漫画 · 访问 \(site.pagesVisited) 页")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                    .onDelete { idx in for i in idx { store.deleteSite(store.sites[i]) } }
                }
            }
            .navigationTitle("整站抓取")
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
        return query.isEmpty ? all : all.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        List(filtered) { comic in
            NavigationLink {
                CatalogComicView(comic: comic)
            } label: {
                HStack(spacing: 12) {
                    RemoteImage(urlString: comic.coverURL, referer: comic.url)
                        .frame(width: 48, height: 64).background(Color.secondary.opacity(0.12))
                        .cornerRadius(6).clipped()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(comic.title).lineLimit(2)
                        Text(comic.chapters.isEmpty ? "暂无章节目录" : "\(comic.chapters.count) 话")
                            .font(.caption).foregroundColor(.secondary)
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
                        Text("共 \(comic.chapters.count) 话").font(.subheadline).foregroundColor(.secondary)
                        Button(added ? "已加入书架 ✓" : "加入书架") {
                            store.addToShelf(comic); added = true
                        }.buttonStyle(.borderedProminent).disabled(added)
                    }
                }
            }
            Section("章节（点开直接读）") {
                ForEach(comic.chapters) { chapter in
                    NavigationLink {
                        ReaderView(comic: Comic(title: comic.title, coverURL: comic.coverURL,
                                                sourceURL: comic.url, chapters: comic.chapters),
                                   chapter: chapter, ephemeral: true)
                    } label: { Text(chapter.title).lineLimit(1) }
                }
            }
        }
        .navigationTitle(comic.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
