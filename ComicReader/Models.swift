import Foundation

struct Chapter: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var title: String
    var url: String = ""                 // empty for local chapters
    var localImages: [String] = []       // file names under Documents/local/<comicID>/
    var number: Double? = nil
}

struct Comic: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var title: String
    var coverURL: String? = nil
    var coverLocalFile: String? = nil   // relative path under Documents/local/<comicID>/
    var sourceURL: String? = nil
    var author: String? = nil   // optional so old library.json still decodes
    var chapters: [Chapter] = []
    var addedAt: Date = Date()
    var lastChapterID: UUID? = nil
    var lastPage: Int = 0
    /// Reading progress, keyed by chapter id string. Optional so old
    /// library.json files (without these fields) still decode.
    var chapterPageCounts: [String: Int]? = nil   // chapterID -> total pages (once known)
    var chapterReadPages: [String: Int]? = nil    // chapterID -> pages read (furthest reached)

    // MARK: progress helpers
    /// Total pages of a chapter if known: local chapters know it directly,
    /// online chapters once they have been opened (or imported by link).
    func totalPages(of chapter: Chapter) -> Int? {
        if !chapter.localImages.isEmpty { return chapter.localImages.count }
        return chapterPageCounts?[chapter.id.uuidString]
    }
    /// Pages read in a chapter (furthest page reached, 0 if untouched).
    func readPages(of chapter: Chapter) -> Int {
        let read = chapterReadPages?[chapter.id.uuidString] ?? 0
        if let total = totalPages(of: chapter) { return min(read, total) }
        return read
    }
    var hasStartedReading: Bool {
        lastChapterID != nil || (chapterReadPages?.values.contains { $0 > 0 } ?? false)
    }
    /// Sum of known chapter page counts.
    var knownTotalPages: Int { chapters.reduce(0) { $0 + (totalPages(of: $1) ?? 0) } }
    /// True when every chapter's page count is known, so a real % is possible.
    var allPageCountsKnown: Bool {
        !chapters.isEmpty && chapters.allSatisfy { totalPages(of: $0) != nil }
    }
    var totalReadPages: Int { chapters.reduce(0) { $0 + readPages(of: $1) } }
    /// 0...1 when the full page total is known, else nil.
    var progressFraction: Double? {
        guard allPageCountsKnown, knownTotalPages > 0 else { return nil }
        return Double(totalReadPages) / Double(knownTotalPages)
    }
    /// 1-based index of the chapter last read, if any.
    var lastChapterNumber: Int? {
        guard let id = lastChapterID,
              let i = chapters.firstIndex(where: { $0.id == id }) else { return nil }
        return i + 1
    }
}

struct CatalogComic: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var title: String
    var url: String
    var coverURL: String? = nil
    var author: String? = nil   // optional so old catalogs/checkpoints still decode
    var chapters: [Chapter] = []
}

struct SiteCatalog: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var baseURL: String
    var comics: [CatalogComic] = []
    var pagesVisited: Int = 0
    var crawledAt: Date = Date()
    /// Domain shown as a subtitle under the site's own name.
    var hostName: String { URL(string: baseURL)?.host ?? baseURL }
}

struct LibraryData: Codable {
    var comics: [Comic] = []
    var sites: [SiteCatalog] = []
}
