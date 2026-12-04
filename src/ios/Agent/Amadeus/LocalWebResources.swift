import Foundation
import WebKit

// BEGIN LocalWebResourceResolver

/// Dual-root resource resolver for `amadeus://scene/*`:
/// - Non-`local/*` paths resolve exclusively from the bundled bare procedural `WebResources/` shell.
/// - `local/model-entry.json` synthesizes the dynamic Live2D entry descriptor from the active leased pack
///   (or legacy `Documents/AmadeusLive2D/` fallback).
/// - `local/*` paths resolve exclusively from the active `PackLease` root (or legacy fallback) with
///   canonical symlink containment and defensive `.motion3.json` `TotalSegmentCount` sanitization.
final class LocalWebResourceResolver: @unchecked Sendable {
    static let scheme = "amadeus"
    static let host = "scene"
    static let pageURL = URL(string: "\(scheme)://\(host)/index.html")!

    struct ResolvedPayload: Sendable {
        let data: Data
        let mimeType: String
        let textEncodingName: String?
    }

    private let bundleRoot: URL
    private let lock = NSLock()
    private var activeLive2DLease: PackLease?
    private var legacyLive2DRoot: URL?

    static func isLocal(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme && url.host?.lowercased() == host
    }

    init(
        bundleRoot: URL,
        live2DLease: PackLease? = nil,
        legacyLive2DRoot: URL? = nil
    ) {
        self.bundleRoot = bundleRoot.standardizedFileURL
        self.activeLive2DLease = live2DLease
        self.legacyLive2DRoot = legacyLive2DRoot?.standardizedFileURL
    }

    /// Atomically swap the active Live2D pack lease and optional legacy fallback root.
    /// The previous lease is released strictly OUTSIDE `lock`.
    func replaceLive2DPack(lease: PackLease?, legacyLocalRoot: URL? = nil) {
        lock.lock()
        let previous = activeLive2DLease
        activeLive2DLease = lease
        if let legacyLocalRoot {
            legacyLive2DRoot = legacyLocalRoot.standardizedFileURL
        }
        lock.unlock()
        previous?.release()
    }

    /// Explicitly release any retained Live2D pack lease strictly OUTSIDE `lock`.
    func releaseLease() {
        lock.lock()
        let previous = activeLive2DLease
        activeLive2DLease = nil
        lock.unlock()
        previous?.release()
    }

    deinit {
        releaseLease()
    }

    /// Resolve a `amadeus://scene/*` request into bytes + MIME metadata.
    func resolve(url: URL) throws -> ResolvedPayload {
        guard Self.isLocal(url) else {
            throw URLError(.unsupportedURL)
        }

        let trimmedPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let relativePath = trimmedPath.isEmpty ? "index.html" : trimmedPath

        if relativePath == "local/model-entry.json" {
            return try resolveVirtualModelEntry()
        }

        if relativePath == "local" || relativePath.hasPrefix("local/") {
            let subPath = relativePath == "local" ? "" : String(relativePath.dropFirst("local/".count))
            return try resolveLive2DAsset(subPath: subPath)
        }

        return try resolveBundledAsset(relativePath: relativePath)
    }

    private func snapshotLive2DSource() -> (lease: PackLease?, root: URL?) {
        lock.lock()
        let lease = activeLive2DLease
        let legacy = legacyLive2DRoot
        lock.unlock()

        if let lease {
            return (lease, lease.rootURL)
        }
        if let legacy {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: legacy.path, isDirectory: &isDir), isDir.boolValue {
                return (nil, legacy)
            }
        }
        return (nil, nil)
    }

    private func resolveVirtualModelEntry() throws -> ResolvedPayload {
        let (lease, activeRoot) = snapshotLive2DSource()
        // Keep `lease` alive for the entire directory inspection.
        defer { _ = lease }

        var payload: [String: Any] = ["available": false]
        if let root = activeRoot {
            let fm = FileManager.default
            var coreRel: String?
            var modelRel: String?

            if let lease,
               let metaCore = lease.descriptor.metadata["core_file"], !metaCore.isEmpty,
               let metaModel = lease.descriptor.metadata["model_file"], !metaModel.isEmpty {
                let coreURL = root.appendingPathComponent(metaCore, isDirectory: false)
                let modelURL = root.appendingPathComponent(metaModel, isDirectory: false)
                if AmadeusPackStore.isPathContained(coreURL, within: root),
                   AmadeusPackStore.isPathContained(modelURL, within: root),
                   fm.fileExists(atPath: coreURL.path),
                   fm.fileExists(atPath: modelURL.path) {
                    coreRel = metaCore
                    modelRel = metaModel
                }
            }

            if coreRel == nil || modelRel == nil,
               let coreURL = AmadeusPackStore.locateLive2DCubismCore(in: root, fileManager: fm),
               let modelURL = AmadeusPackStore.locateLive2DModelJSON(in: root, fileManager: fm),
               AmadeusPackStore.isPathContained(coreURL, within: root),
               AmadeusPackStore.isPathContained(modelURL, within: root) {
                coreRel = AmadeusPackStore.relativePath(of: coreURL, from: root)
                modelRel = AmadeusPackStore.relativePath(of: modelURL, from: root)
            }

            if let coreRel, let modelRel {
                let encodedCore = Self.percentEncodeRelativePath(coreRel)
                let encodedModel = Self.percentEncodeRelativePath(modelRel)
                let prefix = lease.map { "local/_v/\(Self.percentEncodePathSegment($0.version))/" } ?? "local/"
                payload = [
                    "available": true,
                    "coreUrl": "\(prefix)\(encodedCore)",
                    "modelUrl": "\(prefix)\(encodedModel)",
                ]
            }
        }

        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return ResolvedPayload(data: data, mimeType: "application/json", textEncodingName: "utf-8")
    }

    private func resolveLive2DAsset(subPath: String) throws -> ResolvedPayload {
        guard !subPath.isEmpty else {
            throw URLError(.fileDoesNotExist)
        }

        let (lease, activeRoot) = snapshotLive2DSource()
        // Keep `lease` alive until Data read finishes so concurrent GC cannot unlink the version dir.
        defer { _ = lease }

        let resolvedSubPath: String
        let live2DRoot: URL
        if subPath.hasPrefix("_v/") {
            let remainder = subPath.dropFirst("_v/".count)
            guard let slashIndex = remainder.firstIndex(of: "/") else {
                throw URLError(.fileDoesNotExist)
            }
            let requestedVersion = String(remainder[..<slashIndex])
            let assetPath = String(remainder[remainder.index(after: slashIndex)...])
            guard let lease,
                  requestedVersion == lease.version,
                  !assetPath.isEmpty else {
                throw URLError(.fileDoesNotExist)
            }
            resolvedSubPath = assetPath
            live2DRoot = lease.rootURL
        } else {
            guard let activeRoot else {
                throw URLError(.fileDoesNotExist)
            }
            resolvedSubPath = subPath
            live2DRoot = activeRoot
        }

        let fileURL = live2DRoot.appendingPathComponent(resolvedSubPath, isDirectory: false).standardizedFileURL
        guard AmadeusPackStore.isPathContained(fileURL, within: live2DRoot) else {
            throw URLError(.noPermissionsToReadFile)
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw URLError(.fileDoesNotExist)
        }

        var data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
        if fileURL.lastPathComponent.hasSuffix(".motion3.json") {
            data = Live2DMotionSanitizer.patchTotalSegmentCountIfNeeded(data).data
        }
        let mimeType = Self.mimeType(forPathExtension: fileURL.pathExtension)
        return ResolvedPayload(
            data: data,
            mimeType: mimeType,
            textEncodingName: Self.textEncoding(forMimeType: mimeType)
        )
    }

    /// RFC 3986 unreserved characters allowed verbatim in a single URL path segment (encodes `#`, `?`, `%`, spaces, non-ASCII).
    private static let unreservedPathSegmentAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func percentEncodePathSegment(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: unreservedPathSegmentAllowed) ?? segment
    }

    static func percentEncodeRelativePath(_ relativePath: String) -> String {
        relativePath
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { percentEncodePathSegment(String($0)) }
            .joined(separator: "/")
    }

    private func resolveBundledAsset(relativePath: String) throws -> ResolvedPayload {
        let fileURL = bundleRoot.appendingPathComponent(relativePath, isDirectory: false).standardizedFileURL
        guard AmadeusPackStore.isPathContained(fileURL, within: bundleRoot) else {
            throw URLError(.noPermissionsToReadFile)
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw URLError(.fileDoesNotExist)
        }

        let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
        let mimeType = Self.mimeType(forPathExtension: fileURL.pathExtension)
        return ResolvedPayload(
            data: data,
            mimeType: mimeType,
            textEncodingName: Self.textEncoding(forMimeType: mimeType)
        )
    }

    static func mimeType(forPathExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html"
        case "js", "mjs": return "application/javascript"
        case "css": return "text/css"
        case "json": return "application/json"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "wasm": return "application/wasm"
        case "txt": return "text/plain"
        default: return "application/octet-stream"
        }
    }

    static func textEncoding(forMimeType mimeType: String) -> String? {
        if mimeType.hasPrefix("text/") || mimeType == "application/javascript" || mimeType == "application/json" {
            return "utf-8"
        }
        return nil
    }

    /// Construct an `HTTPURLResponse` (HTTP/1.1 200) for `WKURLSchemeHandler` so WebKit's `fetch()`
    /// and XHR receive `response.status === 200` and `response.ok === true` on custom `amadeus://` URLs.
    static func makeHTTPResponse(url: URL, payload: ResolvedPayload) -> URLResponse {
        let contentType: String
        if let encoding = payload.textEncodingName {
            contentType = "\(payload.mimeType); charset=\(encoding)"
        } else {
            contentType = payload.mimeType
        }
        if let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": contentType,
                "Content-Length": "\(payload.data.count)",
                "Cache-Control": "no-store",
            ]
        ) {
            return httpResponse
        }
        return URLResponse(
            url: url,
            mimeType: payload.mimeType,
            expectedContentLength: payload.data.count,
            textEncodingName: payload.textEncodingName
        )
    }
}

// END LocalWebResourceResolver

/// Custom ``WKURLSchemeHandler`` serving the bare bundled `WebResources/` shell and
/// externally imported `local/*` Live2D packs over same-origin `amadeus://scene/`.
final class LocalWebResources: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    static let scheme = LocalWebResourceResolver.scheme
    static let host = LocalWebResourceResolver.host
    static let pageURL = LocalWebResourceResolver.pageURL

    private static let logger = AppLogger(category: "AmadeusWeb")

    private let resolver: LocalWebResourceResolver
    private let lock = NSLock()
    private var stoppedTasks = Set<ObjectIdentifier>()

    static func isLocal(_ url: URL) -> Bool {
        LocalWebResourceResolver.isLocal(url)
    }

    init(
        rootURL: URL? = nil,
        live2DLease: PackLease? = nil,
        legacyLive2DRoot: URL? = nil
    ) {
        let resolvedBundleRoot = rootURL
            ?? Bundle.main.url(forResource: "WebResources", withExtension: nil)
            ?? Bundle.main.bundleURL.appendingPathComponent("WebResources", isDirectory: true)
        let resolvedLegacyRoot = legacyLive2DRoot
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
                .appendingPathComponent("AmadeusLive2D", isDirectory: true)
        self.resolver = LocalWebResourceResolver(
            bundleRoot: resolvedBundleRoot,
            live2DLease: live2DLease,
            legacyLive2DRoot: resolvedLegacyRoot
        )
        super.init()
    }

    func replaceLive2DPack(lease: PackLease?, legacyLocalRoot: URL? = nil) {
        resolver.replaceLive2DPack(lease: lease, legacyLocalRoot: legacyLocalRoot)
    }

    func releaseLease() {
        resolver.releaseLease()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask as AnyObject)
        defer { clearStopped(taskID) }

        guard let url = urlSchemeTask.request.url else {
            finishIfActive(taskID, task: urlSchemeTask, error: URLError(.unsupportedURL))
            return
        }

        do {
            let payload = try resolver.resolve(url: url)
            let response = LocalWebResourceResolver.makeHTTPResponse(url: url, payload: payload)
            lock.lock()
            let stopped = stoppedTasks.contains(taskID)
            lock.unlock()
            guard !stopped else { return }
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(payload.data)
            urlSchemeTask.didFinish()
        } catch let urlError as URLError {
            if urlError.code == .noPermissionsToReadFile {
                Self.logger.warning("[LocalWeb] blocked out-of-root request path=\(url.path)")
            } else if urlError.code == .fileDoesNotExist {
                Self.logger.warning("[LocalWeb] missing asset path=\(url.path)")
            } else {
                Self.logger.error("[LocalWeb] scheme error path=\(url.path) err=\(urlError)")
            }
            finishIfActive(taskID, task: urlSchemeTask, error: urlError)
        } catch {
            Self.logger.error("[LocalWeb] read failed path=\(url.path) err=\(error)")
            finishIfActive(taskID, task: urlSchemeTask, error: error)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask as AnyObject)
        lock.lock()
        stoppedTasks.insert(taskID)
        lock.unlock()
    }

    private func finishIfActive(_ taskID: ObjectIdentifier, task: any WKURLSchemeTask, error: Error) {
        lock.lock()
        let stopped = stoppedTasks.contains(taskID)
        lock.unlock()
        guard !stopped else { return }
        task.didFailWithError(error)
    }

    private func clearStopped(_ taskID: ObjectIdentifier) {
        lock.lock()
        stoppedTasks.remove(taskID)
        lock.unlock()
    }
}
