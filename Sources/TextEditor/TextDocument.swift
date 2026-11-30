import AppKit

/// A plain text file. What's on disk is exactly the text in the window.
final class TextDocument: NSDocument {
    let storage = NSTextStorage()
    private var encoding: String.Encoding = .utf8
    var isMarkdown: Bool {
        Self.isMarkdown(type: fileType ?? "", url: fileURL)
    }

    override nonisolated class var autosavesInPlace: Bool { true }

    override init() {
        super.init()
        undoManager?.groupsByEvent = false
    }

    override func makeWindowControllers() {
        addWindowController(EditorWindowController(document: self))
    }

    override func read(from data: Data, ofType typeName: String) throws {
        if let text = String(data: data, encoding: .utf8) {
            encoding = .utf8
            setText(text)
        } else {
            var converted: NSString?
            var lossy = ObjCBool(false)
            let detected = NSString.stringEncoding(
                for: data, encodingOptions: nil, convertedString: &converted, usedLossyConversion: &lossy)
            guard detected != 0, let converted else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            encoding = String.Encoding(rawValue: detected)
            setText(converted as String)
        }
    }

    private func setText(_ text: String) {
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
        for controller in windowControllers {
            (controller as? EditorWindowController)?.textDidLoad()
        }
    }

    override func data(ofType typeName: String) throws -> Data {
        // A typed character the encoding can't hold switches the file to UTF-8.
        if let data = storage.string.data(using: encoding) {
            return data
        }
        encoding = .utf8
        return Data(storage.string.utf8)
    }

    static func isMarkdown(type: String, url: URL?) -> Bool {
        if let ext = url?.pathExtension.lowercased(), !ext.isEmpty {
            return ["md", "markdown", "mdown", "mkd"].contains(ext)
        }
        return type == "net.daringfireball.markdown" || url == nil
    }
}
