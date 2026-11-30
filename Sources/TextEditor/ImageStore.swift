import AppKit

/// Loads images for markdown image syntax: paths relative to the document,
/// absolute paths and https URLs. Loads in the background and caches.
@MainActor
final class ImageStore {
    private enum Entry {
        case loading([() -> Void])
        case loaded(NSImage?)
    }

    private var entries: [URL: Entry] = [:]

    /// The image if it has loaded. Otherwise starts loading it and calls
    /// `loaded` once it has.
    func image(for source: String, relativeTo directory: URL?, loaded: @escaping () -> Void) -> NSImage? {
        guard let url = Self.url(for: source, relativeTo: directory) else { return nil }
        switch entries[url] {
        case .loaded(let image):
            return image
        case .loading(let waiting):
            entries[url] = .loading(waiting + [loaded])
            return nil
        case nil:
            entries[url] = .loading([loaded])
            Task.detached {
                let data: Data? =
                    if url.isFileURL {
                        try? Data(contentsOf: url)
                    } else {
                        try? await URLSession.shared.data(from: url).0
                    }
                await self.finish(url, data: data)
            }
            return nil
        }
    }

    private func finish(_ url: URL, data: Data?) {
        guard case .loading(let waiting) = entries[url] else { return }
        entries[url] = .loaded(data.flatMap(NSImage.init(data:)))
        for callback in waiting {
            callback()
        }
    }

    static func url(for source: String, relativeTo directory: URL?) -> URL? {
        let source = source.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
        guard !source.isEmpty else { return nil }
        if source.hasPrefix("https://") || source.hasPrefix("http://") {
            return URL(string: source)
        }
        let path = source.removingPercentEncoding ?? source
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        if path.hasPrefix("~/") {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return directory.map { URL(fileURLWithPath: path, relativeTo: $0).standardizedFileURL }
    }
}
