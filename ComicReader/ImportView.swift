import SwiftUI
import PhotosUI

struct ImportView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var linkText = ""
    @State private var status = ""
    @State private var busy = false
    @State private var localTitle = ""
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var cacheMB: Double = 0

    var body: some View {
        NavigationStack {
            Form {
                Section("单话链接") {
                    TextField("粘贴某一话的网址", text: $linkText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    Button(busy ? "抓取中…" : "抓取并加入书架") {
                        busy = true; status = ""
                        Task {
                            do {
                                let n = try await store.importChapterLink(linkText)
                                status = "好了，抓到 \(n) 页，已加入书架"
                                linkText = ""
                            } catch { status = error.localizedDescription }
                            busy = false
                        }
                    }.disabled(busy || linkText.trimmingCharacters(in: .whitespaces).isEmpty)
                    if !status.isEmpty { Text(status).font(.footnote).foregroundColor(.secondary) }
                }
                Section("本地图片") {
                    TextField("漫画名（可留空）", text: $localTitle)
                    PhotosPicker(selection: $pickerItems, matching: .images) {
                        Label("多选图片拼成一本漫画", systemImage: "photo.on.rectangle.angled")
                    }
                    .onChange(of: pickerItems) { items in
                        guard !items.isEmpty else { return }
                        Task {
                            var datas: [Data] = []
                            for item in items {
                                if let d = try? await item.loadTransferable(type: Data.self) { datas.append(d) }
                            }
                            if !datas.isEmpty {
                                store.importLocalImages(title: localTitle, datas: datas)
                                status = "已导入 \(datas.count) 张本地图片，去书架看吧"
                            }
                            pickerItems = []
                        }
                    }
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
                    Text("读过的页面会缓存在手机里，之后翻页不用再等原站，断网也能看。")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .navigationTitle("导入")
            .onAppear { cacheMB = ImageLoader.cacheSizeMB() }
        }
    }
}
