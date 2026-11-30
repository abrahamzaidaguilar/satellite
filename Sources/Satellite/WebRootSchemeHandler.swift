import CEFKit
import Foundation

/// Serves an extension's `web_root` folder at `satellite-ext://<extension id>/<path>`, so a sidebar item can open a
/// page the extension ships (a web app, a WebAssembly game) without a server.
///
/// - Only enabled, healthy extensions with a `web_root` are served, and only files inside that folder (symlinks that
///   lead out of it are refused).
/// - Only pages of the same extension can load its files: a website, or another extension's page, gets 403. The
///   page a request belongs to is the browser's own record of its frame, not something the page says.
/// - The origin (`satellite-ext://<id>`) is a secure context with its own IndexedDB and localStorage, kept across
///   launches. It has no `satellite` API.
/// - Files are streamed in chunks off the main thread; single byte ranges are supported for media.
final class WebRootSchemeHandler: NSObject, SATSchemeHandler {
    static let scheme = "satellite-ext"
    static let shared = WebRootSchemeHandler()

    private static let chunkSize = 1 << 20
    private static let types: [String: String] = [
        "html": "text/html; charset=utf-8", "htm": "text/html; charset=utf-8",
        "js": "text/javascript; charset=utf-8", "mjs": "text/javascript; charset=utf-8",
        "css": "text/css; charset=utf-8", "json": "application/json", "map": "application/json",
        "txt": "text/plain; charset=utf-8", "xml": "application/xml",
        "wasm": "application/wasm", "pck": "application/octet-stream", "bin": "application/octet-stream",
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp",
        "svg": "image/svg+xml", "ico": "image/x-icon",
        "ogg": "audio/ogg", "wav": "audio/wav", "mp3": "audio/mpeg", "mp4": "video/mp4", "webm": "video/webm",
        "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf",
    ]

    static func url(extensionID id: String, path: String = "") -> URL? {
        URL(string: "\(scheme)://\(id)/\(path)")
    }

    // MARK: SATSchemeHandler

    /// Called on a background thread for every request.
    func start(_ task: SATSchemeTask) {
        guard let url = URL(string: task.url), let id = url.host?.lowercased() else { return fail(task, 400, "Bad address") }

        // Only the extension's own pages: the page itself, or something it loads.
        guard let main = URL(string: task.mainDocumentURL), main.scheme?.lowercased() == Self.scheme, main.host?.lowercased() == id else {
            return fail(task, 403, "Only \(id)'s own pages can load this")
        }
        // The extension list belongs to the main thread.
        let file = DispatchQueue.main.sync { resolve(id: id, path: url.path) }
        guard let file else { return fail(task, 404, "Not found") }

        let range = task.headers.first { $0.key.lowercased() == "range" }?.value
        serve(file, method: task.method.uppercased(), range: range, task: task)
    }

    // MARK: Files

    /// The file `path` names inside the extension's web root, if it's there and allowed. Main thread.
    private func resolve(id: String, path: String) -> URL? {
        guard let info = ExtensionManager.shared.info(id), info.isEnabled, info.error == nil,
              let webRoot = info.manifest?.webRoot else { return nil }
        let root = info.directory.appendingPathComponent(webRoot, isDirectory: true).resolvingSymlinksInPath()

        var relative = path.removingPercentEncoding ?? path
        while relative.hasPrefix("/") { relative.removeFirst() }
        if relative.isEmpty || relative.hasSuffix("/") { relative += "index.html" }
        guard ExtensionManifest.isSafeRelativePath(relative) else { return nil }

        let candidate = root.appendingPathComponent(relative).resolvingSymlinksInPath()
        guard candidate.path.hasPrefix(root.path + "/") else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue {
            let index = candidate.appendingPathComponent("index.html")
            return FileManager.default.fileExists(atPath: index.path) ? index : nil
        }
        return candidate
    }

    private func serve(_ file: URL, method: String, range: String?, task: SATSchemeTask) {
        guard let handle = try? FileHandle(forReadingFrom: file),
              let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue else {
            return fail(task, 404, "Not found")
        }
        defer { try? handle.close() }

        var start = 0
        var end = size - 1
        var status = 200
        if let range {
            guard let bounds = Self.parseRange(range, size: size) else {
                return fail(task, 416, "Range not satisfiable", headers: ["Content-Range": "bytes */\(size)"])
            }
            (start, end, status) = (bounds.lowerBound, bounds.upperBound, 206)
        }
        let length = max(0, end - start + 1)

        var headers = [
            "Accept-Ranges": "bytes",
            // Saving a file and reloading shows the new version.
            "Cache-Control": "no-cache",
            // HEAD sends no body, so the length it reports is set here rather than counted from what is sent.
            "Content-Length": String(length),
        ]
        if status == 206 { headers["Content-Range"] = "bytes \(start)-\(end)/\(size)" }
        let type = Self.types[file.pathExtension.lowercased()] ?? "application/octet-stream"
        let sendsBody = method != "HEAD" && length > 0
        // The body's length when there is one; -1 (unknown) for HEAD, so Chromium keeps the Content-Length above.
        task.respond(withStatus: status, statusText: status == 206 ? "Partial Content" : "OK", mimeType: Self.mimeType(type),
                     headers: headers, length: sendsBody ? Int64(length) : (method == "HEAD" ? -1 : 0))
        guard sendsBody else { return task.finish() }

        do {
            try handle.seek(toOffset: UInt64(start))
            var remaining = length
            while remaining > 0, !task.isCancelled {
                guard let chunk = try handle.read(upToCount: min(Self.chunkSize, remaining)), !chunk.isEmpty else { break }
                remaining -= chunk.count
                task.append(chunk)
            }
        } catch {}
        task.finish()
    }

    /// CEF takes the MIME type and its charset separately; "text/html; charset=utf-8" is fine as a whole too, but
    /// Chromium sniffs less when given the bare type.
    private static func mimeType(_ type: String) -> String {
        String(type.split(separator: ";").first ?? Substring(type)).trimmingCharacters(in: .whitespaces)
    }

    /// One range of `bytes=a-b`, `bytes=a-` or `bytes=-n`; nil when it can't be served.
    static func parseRange(_ header: String, size: Int) -> ClosedRange<Int>? {
        guard size > 0, header.hasPrefix("bytes="), !header.contains(",") else { return nil }
        let parts = header.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let first = parts[0].trimmingCharacters(in: .whitespaces)
        let second = parts[1].trimmingCharacters(in: .whitespaces)
        if first.isEmpty {
            guard let suffix = Int(second), suffix > 0 else { return nil }
            return max(0, size - suffix)...(size - 1)
        }
        guard let start = Int(first), start < size else { return nil }
        let end = second.isEmpty ? size - 1 : min(Int(second) ?? -1, size - 1)
        return end >= start ? start...end : nil
    }

    private func fail(_ task: SATSchemeTask, _ status: Int, _ message: String, headers: [String: String] = [:]) {
        let body = Data(message.utf8)
        task.respond(withStatus: status, statusText: message, mimeType: "text/plain", headers: headers, length: Int64(body.count))
        task.append(body)
        task.finish()
    }
}
