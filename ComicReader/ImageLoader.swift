import SwiftUI
import CryptoKit

/// Downloads page images with a browser UA + Referer (many comic CDNs check it)
/// and caches them on disk so re-reading works offline.
enum ImageLoader {
    static var cacheDir: URL {
        let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("pages", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static func cacheFile(for urlString: String) -> URL {
        let hash = SHA256.hash(data: Data(urlString.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent(hash + ".img")
    }
    /// Download with browser UA + chapter-page Referer (most comic CDNs
    /// hotlink-check it). If that is refused (401/403, or an HTML error
    /// page served with 200), retry the variants CDNs commonly accept:
    /// https-upgraded URL, no Referer, and origin-only Referer.
    /// Plain http is allowed by ATS (NSAllowsArbitraryLoads in Info.plist),
    /// so http images load as-is; the https variant is only a fallback.
    static func load(_ urlString: String, referer: String?) async -> UIImage? {
        let file = cacheFile(for: urlString)
        if let data = try? Data(contentsOf: file), let img = UIImage(data: data) { return img }
        guard let data = await downloadData(urlString, referer: referer),
              let img = UIImage(data: data) else { return nil }
        try? data.write(to: file)
        return img
    }

    /// Raw image bytes (validated decodable), with the same Referer /
    /// https-upgrade / no-Referer / origin fallbacks as `load`.
    /// Used by whole-comic download to save pages as local files.
    static func downloadData(_ urlString: String, referer: String?) async -> Data? {
        let file = cacheFile(for: urlString)
        if let data = try? Data(contentsOf: file), UIImage(data: data) != nil {
            return data
        }
        guard let url = Parser.resolveImageURL(urlString,
                                               base: URL(string: referer ?? "")
                                                   ?? URL(string: "https://example.com/")!)
        else { return nil }

        var attempts: [(url: URL, referer: String?)] = [(url, referer)]
        if url.scheme == "http",
           var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            comps.scheme = "https"
            if let upgraded = comps.url { attempts.append((upgraded, referer)) }
        }
        attempts.append((url, nil))
        if let host = url.host {
            attempts.append((url, "\(url.scheme ?? "https")://\(host)/"))
        }
        var tried = Set<String>()
        for attempt in attempts {
            let key = attempt.url.absoluteString + "|" + (attempt.referer ?? "-")
            guard !tried.contains(key) else { continue }
            tried.insert(key)
            var req = URLRequest(url: attempt.url)
            req.setValue(Fetcher.userAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("image/avif,image/webp,image/png,image/jpeg,image/*,*/*;q=0.8",
                         forHTTPHeaderField: "Accept")
            req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
            if let ref = attempt.referer, !ref.isEmpty,
               URL(string: ref)?.host != nil {
                req.setValue(ref, forHTTPHeaderField: "Referer")
            }
            req.timeoutInterval = 20
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  ((resp as? HTTPURLResponse)?.statusCode ?? 200) < 400,
                  UIImage(data: data) != nil else { continue }
            try? data.write(to: file)
            return data
        }
        return nil
    }
    static func cacheSizeMB() -> Double {
        let files = (try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let total = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return Double(total) / 1_048_576
    }
    static func clearCache() { try? FileManager.default.removeItem(at: cacheDir) }
}

struct RemoteImage: View {
    let urlString: String?
    var referer: String? = nil
    var fillWidth: CGFloat? = nil   // manga mode: stretch page to screen width
    @State private var image: UIImage?
    @State private var failed = false
    @State private var attempt = 0
    var body: some View {
        Group {
            if let image {
                if let fillWidth {
                    Image(uiImage: image).resizable().scaledToFit().frame(width: fillWidth)
                } else {
                    Image(uiImage: image).resizable().scaledToFit()
                }
            } else if failed {
                Button {
                    failed = false
                    attempt += 1
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.badge.exclamationmark").font(.title2)
                        Text("图片加载失败，点这里重试").font(.caption)
                    }.foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 180)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 180)
            }
        }
        .task(id: "\(urlString ?? "")|\(attempt)") {
            guard let urlString else { failed = true; return }
            image = await ImageLoader.load(urlString, referer: referer)
            failed = image == nil
        }
    }
}
