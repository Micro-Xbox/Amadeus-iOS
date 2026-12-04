import Combine
import Foundation
import GSVBackendCoreML
import GSVFamilyVITS
import GSVRuntime
import os
#if canImport(UIKit)
import UIKit
#endif

// BEGIN AmadeusPackStoreCore

/// External hot-import asset pack categories managed by `AmadeusPackStore`.
enum AmadeusPackKind: String, CaseIterable, Sendable, Codable, Identifiable {
    case voice
    case rag
    case live2d

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .voice:
            return "语音包（.gsvbundle）"
        case .rag:
            return "RAG 知识包"
        case .live2d:
            return "Live2D 角色包"
        }
    }

    var shortTitle: String {
        switch self {
        case .voice: return "语音包"
        case .rag: return "知识包"
        case .live2d: return "Live2D 角色包"
        }
    }
}

/// Active version pointer persisted atomically at `Documents/AmadeusPacks/<kind>/active.json`.
struct AmadeusPackDescriptor: Sendable, Codable, Equatable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let version: String
    let displayName: String
    let relativePath: String
    let importedAt: String
    let metadata: [String: String]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case version
        case displayName = "display_name"
        case relativePath = "relative_path"
        case importedAt = "imported_at"
        case metadata
    }
}

/// Validation summary returned by a staging pack validator before atomic promotion.
struct AmadeusPackValidationResult: Sendable, Equatable {
    let displayName: String
    let metadata: [String: String]
}

/// Errors emitted during pack validation, staging, promotion, or removal.
enum AmadeusPackError: LocalizedError, Sendable, Equatable {
    case sourceNotDirectory(String)
    case symlinkEscape(String)
    case symlinkLoop(String)
    case validationFailed(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .sourceNotDirectory(let path):
            return "所选路径不是有效目录：\(path)"
        case .symlinkEscape(let rel):
            return "资源包包含指向包目录之外的符号链接：\(rel)"
        case .symlinkLoop(let rel):
            return "资源包包含循环符号链接：\(rel)"
        case .validationFailed(let reason):
            return "资源包校验失败：\(reason)"
        case .ioFailed(let reason):
            return "资源包读写失败：\(reason)"
        }
    }
}

/// Repairs Live2D `.motion3.json` files whose `Meta.TotalSegmentCount` is smaller than the actual
/// segment count encoded in `Curves[*].Segments` (matching `prepare-local.sh` logic).
enum Live2DMotionSanitizer: Sendable {
    /// Inspect a `.motion3.json` payload and patch `Meta.TotalSegmentCount` only when it is strictly
    /// smaller than the actual curve segment count. Returns the original `Data` untouched otherwise.
    static func patchTotalSegmentCountIfNeeded(_ data: Data) -> (data: Data, patched: Bool) {
        guard let rawObject = try? JSONSerialization.jsonObject(with: data, options: []),
              var root = rawObject as? [String: Any],
              let curves = root["Curves"] as? [[String: Any]] else {
            return (data, false)
        }

        var actualSegments = 0
        for curve in curves {
            guard let segments = curve["Segments"] as? [Any] else { continue }
            var index = 2
            while index < segments.count {
                actualSegments += 1
                let segmentType = (segments[index] as? NSNumber)?.intValue ?? -1
                // Segment type 1 = cubic Bezier (7 numbers); others = linear/stepped/inverse-stepped (3 numbers).
                index += (segmentType == 1 ? 7 : 3)
            }
        }

        var meta = (root["Meta"] as? [String: Any]) ?? [:]
        let declaredSegments = (meta["TotalSegmentCount"] as? NSNumber)?.intValue ?? 0
        guard actualSegments > declaredSegments else {
            return (data, false)
        }

        meta["TotalSegmentCount"] = actualSegments
        root["Meta"] = meta
        guard let encoded = try? JSONSerialization.data(withJSONObject: root, options: []) else {
            return (data, false)
        }
        return (encoded, true)
    }
}

/// Reference-counted lease pinning a promoted pack version directory (`versions/<ver-uuid>/`)
/// so concurrent hot-swap GC never deletes files still open by GSVKit, Core ML, or WKWebView.
final class PackLease: @unchecked Sendable {
    let kind: AmadeusPackKind
    let version: String
    let rootURL: URL
    let descriptor: AmadeusPackDescriptor

    private let released = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let onRelease: @Sendable () -> Void

    init(
        kind: AmadeusPackKind,
        version: String,
        rootURL: URL,
        descriptor: AmadeusPackDescriptor,
        onRelease: @escaping @Sendable () -> Void
    ) {
        self.kind = kind
        self.version = version
        self.rootURL = rootURL
        self.descriptor = descriptor
        self.onRelease = onRelease
    }

    var isReleased: Bool {
        released.withLock { $0 }
    }

    /// Release this lease once. Safe to call multiple times or rely on `deinit`.
    func release() {
        let shouldInvoke = released.withLock { flag -> Bool in
            guard !flag else { return false }
            flag = true
            return true
        }
        if shouldInvoke {
            onRelease()
        }
    }

    deinit {
        release()
    }
}

typealias AmadeusPackValidator = @Sendable (AmadeusPackKind, URL) throws -> AmadeusPackValidationResult

/// Atomic, versioned, lease-protected hot-import store for external user asset packs:
/// `Documents/AmadeusPacks/{voice,rag,live2d}/{staging,versions,active.json}`.
final class AmadeusPackStore: @unchecked Sendable {
    static let packDidChangeNotification = Notification.Name("AmadeusPackStore.packDidChange")
    static let packKindUserInfoKey = "kind"

    let rootDirectory: URL
    private let validator: AmadeusPackValidator
    private let notificationCenter: NotificationCenter
    private let lock = NSLock()
    private var leaseCounts: [AmadeusPackKind: [String: Int]] = [:]
    private var launchCleanupCompleted = false

    init(
        rootDirectory: URL,
        validator: @escaping AmadeusPackValidator,
        notificationCenter: NotificationCenter = .default
    ) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.validator = validator
        self.notificationCenter = notificationCenter
    }

    // MARK: - Directory Layout Helpers

    func kindDirectory(for kind: AmadeusPackKind) -> URL {
        rootDirectory.appendingPathComponent(kind.rawValue, isDirectory: true)
    }

    func stagingDirectory(for kind: AmadeusPackKind) -> URL {
        kindDirectory(for: kind).appendingPathComponent("staging", isDirectory: true)
    }

    func versionsDirectory(for kind: AmadeusPackKind) -> URL {
        kindDirectory(for: kind).appendingPathComponent("versions", isDirectory: true)
    }

    func activePointerURL(for kind: AmadeusPackKind) -> URL {
        kindDirectory(for: kind).appendingPathComponent("active.json", isDirectory: false)
    }

    // MARK: - Canonical Containment & Backup Exclusion

    /// Strictly checks that `candidate` resolves canonically inside `root` (or equals `root`).
    static func isPathContained(_ candidate: URL, within root: URL) -> Bool {
        let rootPath = canonicalPath(for: root)
        let candidatePath = canonicalPath(for: candidate)
        if candidatePath == rootPath {
            return true
        }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return candidatePath.hasPrefix(prefix)
    }

    static func canonicalPath(for url: URL) -> String {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        if resolved.count > 1, resolved.hasSuffix("/") {
            return String(resolved.dropLast())
        }
        return resolved
    }

    static func setExcludedFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    // MARK: - Cold-Launch Preparation & Orphan Sweep

    /// Ensure pack directory layout exists with iCloud backup exclusion, purge incomplete `staging/*`
    /// leftovers from prior crashes, and GC unreferenced historical `versions/*` directories.
    /// Idempotent per store instance (guarded against repeated SwiftUI `.onAppear` calls so an
    /// active in-flight import in `staging/` is never swept).
    func prepareAndCleanupOrphansOnLaunch() {
        lock.lock()
        let alreadyRan = launchCleanupCompleted
        launchCleanupCompleted = true
        lock.unlock()
        guard !alreadyRan else { return }

        let fm = FileManager.default
        try? fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        Self.setExcludedFromBackup(rootDirectory)

        for kind in AmadeusPackKind.allCases {
            let kindDir = kindDirectory(for: kind)
            let stagingDir = stagingDirectory(for: kind)
            let versionsDir = versionsDirectory(for: kind)

            try? fm.createDirectory(at: kindDir, withIntermediateDirectories: true)
            try? fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            try? fm.createDirectory(at: versionsDir, withIntermediateDirectories: true)

            Self.setExcludedFromBackup(kindDir)
            Self.setExcludedFromBackup(stagingDir)
            Self.setExcludedFromBackup(versionsDir)

            if let staleStaging = try? fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil) {
                for item in staleStaging {
                    try? fm.removeItem(at: item)
                }
            }

            collectGarbage(for: kind)
        }
    }

    // MARK: - Active Pointer & Leases

    func activeDescriptor(for kind: AmadeusPackKind) -> AmadeusPackDescriptor? {
        lock.lock()
        defer { lock.unlock() }
        return readValidatedActiveLocked(for: kind)?.descriptor
    }

    func activeLeaseCount(for kind: AmadeusPackKind, version: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return leaseCounts[kind]?[version] ?? 0
    }

    /// Atomically resolve `active.json` and increment the reference lease count for that version.
    /// Returns `nil` if no valid pack is active.
    func acquireActiveLease(for kind: AmadeusPackKind) -> PackLease? {
        lock.lock()
        guard let resolved = readValidatedActiveLocked(for: kind) else {
            lock.unlock()
            return nil
        }
        var kindCounts = leaseCounts[kind] ?? [:]
        kindCounts[resolved.descriptor.version, default: 0] += 1
        leaseCounts[kind] = kindCounts
        lock.unlock()

        let version = resolved.descriptor.version
        return PackLease(
            kind: kind,
            version: version,
            rootURL: resolved.rootURL,
            descriptor: resolved.descriptor
        ) { [weak self] in
            self?.releaseLease(kind: kind, version: version)
        }
    }

    private func releaseLease(kind: AmadeusPackKind, version: String) {
        let shouldCollect: Bool
        lock.lock()
        var kindCounts = leaseCounts[kind] ?? [:]
        if let current = kindCounts[version] {
            if current <= 1 {
                kindCounts.removeValue(forKey: version)
                shouldCollect = true
            } else {
                kindCounts[version] = current - 1
                shouldCollect = false
            }
            if kindCounts.isEmpty {
                leaseCounts.removeValue(forKey: kind)
            } else {
                leaseCounts[kind] = kindCounts
            }
        } else {
            shouldCollect = false
        }
        lock.unlock()

        // Strictly run filesystem GC outside lock.
        if shouldCollect {
            collectGarbage(for: kind)
        }
    }

    /// Delete any `versions/<ver-uuid>` directory that is neither referenced by `active.json`
    /// nor pinned by any active `PackLease` (`leaseCount == 0`).
    func collectGarbage(for kind: AmadeusPackKind) {
        let versionsDir = versionsDirectory(for: kind)
        let fm = FileManager.default

        let candidatesToDelete: [URL]
        lock.lock()
        let activeVersion = readValidatedActiveLocked(for: kind)?.descriptor.version
        let pinnedCounts = leaseCounts[kind] ?? [:]
        let entries = (try? fm.contentsOfDirectory(
            at: versionsDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        )) ?? []
        // Because every import generates a fresh UUID, once a version is neither active nor leased,
        // no future `acquireActiveLease` can ever pick it again.
        candidatesToDelete = entries.filter { entry in
            let verName = entry.lastPathComponent
            return verName != activeVersion && pinnedCounts[verName, default: 0] == 0
        }
        lock.unlock()

        for orphan in candidatesToDelete {
            try? fm.removeItem(at: orphan)
        }
    }

    private func readValidatedActiveLocked(for kind: AmadeusPackKind) -> (descriptor: AmadeusPackDescriptor, rootURL: URL)? {
        let pointerURL = activePointerURL(for: kind)
        let fm = FileManager.default
        guard fm.fileExists(atPath: pointerURL.path),
              let data = try? Data(contentsOf: pointerURL),
              let descriptor = try? JSONDecoder().decode(AmadeusPackDescriptor.self, from: data),
              descriptor.schemaVersion == AmadeusPackDescriptor.currentSchemaVersion,
              !descriptor.version.isEmpty else {
            return nil
        }

        let versionsDir = versionsDirectory(for: kind)
        let candidateURL: URL
        if !descriptor.relativePath.isEmpty, !descriptor.relativePath.hasPrefix("/") {
            candidateURL = kindDirectory(for: kind).appendingPathComponent(descriptor.relativePath, isDirectory: true)
        } else {
            candidateURL = versionsDir.appendingPathComponent(descriptor.version, isDirectory: true)
        }

        guard Self.isPathContained(candidateURL, within: versionsDir) else {
            return nil
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: candidateURL.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return (descriptor, candidateURL.standardizedFileURL)
    }

    // MARK: - Atomic Hot-Import & Removal

    /// Synchronously execute the full staging -> symlink-safe copy -> validate -> promote ->
    /// atomic `active.json` swap -> GC -> notification flow. Call off the main thread.
    @discardableResult
    func importPackCore(
        kind: AmadeusPackKind,
        from sourceURL: URL,
        beginBackgroundTask: (() -> Void)? = nil,
        endBackgroundTask: (() -> Void)? = nil
    ) throws -> AmadeusPackDescriptor {
        beginBackgroundTask?()
        defer { endBackgroundTask?() }

        let securityScoped = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if securityScoped {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw AmadeusPackError.sourceNotDirectory(sourceURL.lastPathComponent)
        }

        let kindDir = kindDirectory(for: kind)
        let stagingRoot = stagingDirectory(for: kind)
        let versionsRoot = versionsDirectory(for: kind)
        do {
            try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
            try fm.createDirectory(at: kindDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
            try fm.createDirectory(at: versionsRoot, withIntermediateDirectories: true)
            Self.setExcludedFromBackup(rootDirectory)
            Self.setExcludedFromBackup(kindDir)
            Self.setExcludedFromBackup(stagingRoot)
            Self.setExcludedFromBackup(versionsRoot)
        } catch {
            throw AmadeusPackError.ioFailed(error.localizedDescription)
        }

        let tmpUUID = UUID().uuidString
        let stagedURL = stagingRoot.appendingPathComponent(tmpUUID, isDirectory: true)
        // Unconditionally clean up the outer `staging/<tmp-uuid>` directory on exit (including when
        // a single-nested wrapper folder was unwrapped and moved to `promotedURL`).
        defer {
            try? fm.removeItem(at: stagedURL)
        }

        try Self.copyDirectorySafely(from: sourceURL, to: stagedURL)

        let contentRoot = Self.resolveContentRoot(for: kind, in: stagedURL)
        let validation = try validator(kind, contentRoot)

        let versionID = UUID().uuidString
        let promotedURL = versionsRoot.appendingPathComponent(versionID, isDirectory: true)
        do {
            try fm.moveItem(at: contentRoot, to: promotedURL)
            Self.setExcludedFromBackup(promotedURL)
        } catch {
            throw AmadeusPackError.ioFailed("移动暂存包失败：\(error.localizedDescription)")
        }

        let descriptor = AmadeusPackDescriptor(
            schemaVersion: AmadeusPackDescriptor.currentSchemaVersion,
            version: versionID,
            displayName: validation.displayName,
            relativePath: "versions/\(versionID)",
            importedAt: ISO8601DateFormatter().string(from: Date()),
            metadata: validation.metadata
        )

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(descriptor)
            lock.lock()
            defer { lock.unlock() }
            try data.write(to: activePointerURL(for: kind), options: [.atomic])
        } catch {
            // Roll back promoted dir if pointer write fails.
            try? fm.removeItem(at: promotedURL)
            throw AmadeusPackError.ioFailed("写入 active.json 失败：\(error.localizedDescription)")
        }

        collectGarbage(for: kind)
        notificationCenter.post(
            name: Self.packDidChangeNotification,
            object: self,
            userInfo: [Self.packKindUserInfoKey: kind.rawValue]
        )
        return descriptor
    }

    /// Deactivate the current pack for `kind`, trigger immediate GC of unleased versions, and notify listeners.
    func removeActivePack(kind: AmadeusPackKind) throws {
        let fm = FileManager.default
        let pointerURL = activePointerURL(for: kind)
        lock.lock()
        if fm.fileExists(atPath: pointerURL.path) {
            do {
                try fm.removeItem(at: pointerURL)
            } catch {
                lock.unlock()
                throw AmadeusPackError.ioFailed("移除 active.json 失败：\(error.localizedDescription)")
            }
        }
        lock.unlock()

        collectGarbage(for: kind)
        notificationCenter.post(
            name: Self.packDidChangeNotification,
            object: self,
            userInfo: [Self.packKindUserInfoKey: kind.rawValue]
        )
    }

    /// Resolve the actual pack content root inside `stagedRoot`, unwrapping a single nested wrapper
    /// folder (e.g. an iOS Files unzipped archive `Archive/Amadeus.gsvbundle/`, `full-pack-ready/AmadeusRAG/`,
    /// or `Archive/local/`) when the expected pack marker sits directly inside that unique child directory.
    static func resolveContentRoot(for kind: AmadeusPackKind, in stagedRoot: URL, fileManager fm: FileManager = .default) -> URL {
        let markerFile: String
        switch kind {
        case .voice:
            markerFile = "bundle_manifest.json"
        case .rag:
            markerFile = "mobile-manifest.json"
        case .live2d:
            markerFile = "live2dcubismcore.min.js"
        }

        if fm.fileExists(atPath: stagedRoot.appendingPathComponent(markerFile, isDirectory: false).path) {
            return stagedRoot
        }

        guard let children = try? fm.contentsOfDirectory(
            at: stagedRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return stagedRoot
        }

        let candidateDirs = children.filter { child in
            let name = child.lastPathComponent
            if name == "__MACOSX" || name == ".DS_Store" { return false }
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: child.path, isDirectory: &isDir) && isDir.boolValue
        }

        let matchingDirs = candidateDirs.filter { dir in
            fm.fileExists(atPath: dir.appendingPathComponent(markerFile, isDirectory: false).path)
        }
        if matchingDirs.count == 1, let unwrapped = matchingDirs.first {
            return unwrapped.standardizedFileURL
        }
        return stagedRoot
    }

    // MARK: - Symlink-Safe Recursive Copy

    /// Recursively copy `sourceRoot` into `destRoot` as regular directories & files, rejecting any
    /// symbolic link whose canonical target escapes `sourceRoot` or forms a directory cycle.
    static func copyDirectorySafely(from sourceRoot: URL, to destRoot: URL) throws {
        let fm = FileManager.default
        let sourceCanonRoot = sourceRoot.resolvingSymlinksInPath().standardizedFileURL
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceCanonRoot.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw AmadeusPackError.sourceNotDirectory(sourceRoot.lastPathComponent)
        }

        try fm.createDirectory(at: destRoot, withIntermediateDirectories: true)
        var visitedCanonDirs: Set<String> = [canonicalPath(for: sourceCanonRoot)]
        try copyDirectoryRecursive(
            currentSource: sourceCanonRoot,
            sourceCanonRoot: sourceCanonRoot,
            currentDest: destRoot,
            relativePrefix: "",
            visitedCanonDirs: &visitedCanonDirs,
            fileManager: fm
        )
    }

    private static func copyDirectoryRecursive(
        currentSource: URL,
        sourceCanonRoot: URL,
        currentDest: URL,
        relativePrefix: String,
        visitedCanonDirs: inout Set<String>,
        fileManager fm: FileManager
    ) throws {
        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(
                at: currentSource,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey],
                options: []
            )
        } catch {
            throw AmadeusPackError.ioFailed("遍历目录失败：\(error.localizedDescription)")
        }

        for entry in entries {
            let name = entry.lastPathComponent
            if name == ".DS_Store" { continue }
            let relPath = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"

            let values = try entry.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
            let isSymlink = values.isSymbolicLink == true
            let resolvedEntry: URL
            if isSymlink {
                resolvedEntry = entry.resolvingSymlinksInPath().standardizedFileURL
                guard isPathContained(resolvedEntry, within: sourceCanonRoot) else {
                    throw AmadeusPackError.symlinkEscape(relPath)
                }
                guard fm.fileExists(atPath: resolvedEntry.path) else {
                    throw AmadeusPackError.symlinkEscape(relPath)
                }
            } else {
                resolvedEntry = entry
            }

            var targetIsDir: ObjCBool = false
            guard fm.fileExists(atPath: resolvedEntry.path, isDirectory: &targetIsDir) else {
                continue
            }

            let destEntry = currentDest.appendingPathComponent(name, isDirectory: targetIsDir.boolValue)
            if targetIsDir.boolValue {
                let canonDirPath = canonicalPath(for: resolvedEntry)
                if visitedCanonDirs.contains(canonDirPath) {
                    throw AmadeusPackError.symlinkLoop(relPath)
                }
                visitedCanonDirs.insert(canonDirPath)
                defer { visitedCanonDirs.remove(canonDirPath) }

                try fm.createDirectory(at: destEntry, withIntermediateDirectories: true)
                try copyDirectoryRecursive(
                    currentSource: resolvedEntry,
                    sourceCanonRoot: sourceCanonRoot,
                    currentDest: destEntry,
                    relativePrefix: relPath,
                    visitedCanonDirs: &visitedCanonDirs,
                    fileManager: fm
                )
            } else {
                do {
                    try fm.copyItem(at: resolvedEntry, to: destEntry)
                } catch {
                    throw AmadeusPackError.ioFailed("复制文件失败（\(relPath)）：\(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Live2D Staging Validation & Motion Sanitization

    /// Validate a staged Live2D character pack (`live2dcubismcore.min.js`, `*.model3.json`, all
    /// `FileReferences` contained inside `root`) and sanitize any under-counted `.motion3.json` files.
    static func validateAndSanitizeLive2DPack(at root: URL) throws -> AmadeusPackValidationResult {
        let fm = FileManager.default
        guard let coreURL = locateLive2DCubismCore(in: root, fileManager: fm) else {
            throw AmadeusPackError.validationFailed("缺少 live2dcubismcore.min.js")
        }
        guard isPathContained(coreURL, within: root) else {
            throw AmadeusPackError.symlinkEscape("live2dcubismcore.min.js")
        }

        guard let modelURL = locateLive2DModelJSON(in: root, fileManager: fm) else {
            throw AmadeusPackError.validationFailed("缺少 *.model3.json 模型描述文件")
        }
        guard isPathContained(modelURL, within: root) else {
            throw AmadeusPackError.symlinkEscape(modelURL.lastPathComponent)
        }

        let modelData: Data
        do {
            modelData = try Data(contentsOf: modelURL)
        } catch {
            throw AmadeusPackError.validationFailed("无法读取模型文件：\(error.localizedDescription)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: modelData, options: []) as? [String: Any],
              let fileRefs = json["FileReferences"] as? [String: Any] else {
            throw AmadeusPackError.validationFailed("model3.json 缺少有效的 FileReferences")
        }

        let modelBaseDir = modelURL.deletingLastPathComponent()

        func verifyReferencedFile(_ relative: String, label: String) throws -> URL {
            let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw AmadeusPackError.validationFailed("model3.json 中 \(label) 路径为空")
            }
            let target = modelBaseDir.appendingPathComponent(trimmed).standardizedFileURL
            guard isPathContained(target, within: root) else {
                throw AmadeusPackError.symlinkEscape(trimmed)
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: target.path, isDirectory: &isDir), !isDir.boolValue else {
                throw AmadeusPackError.validationFailed("model3.json 引用的 \(label) 缺失：\(trimmed)")
            }
            return target
        }

        guard let mocRel = fileRefs["Moc"] as? String else {
            throw AmadeusPackError.validationFailed("model3.json 缺少 Moc 字段")
        }
        _ = try verifyReferencedFile(mocRel, label: "Moc")

        guard let textures = fileRefs["Textures"] as? [String], !textures.isEmpty else {
            throw AmadeusPackError.validationFailed("model3.json 缺少 Textures 字段")
        }
        for tex in textures {
            _ = try verifyReferencedFile(tex, label: "Texture")
        }

        for optionalKey in ["Physics", "Pose", "DisplayInfo"] {
            if let rel = fileRefs[optionalKey] as? String, !rel.isEmpty {
                _ = try verifyReferencedFile(rel, label: optionalKey)
            }
        }

        if let expressions = fileRefs["Expressions"] as? [[String: Any]] {
            for exp in expressions {
                if let file = exp["File"] as? String, !file.isEmpty {
                    _ = try verifyReferencedFile(file, label: "Expression")
                }
            }
        }

        var sanitizedPaths: Set<String> = []
        var patchedCount = 0

        func sanitizeMotionFileIfNeeded(_ url: URL) throws {
            let canon = canonicalPath(for: url)
            guard !sanitizedPaths.contains(canon) else { return }
            sanitizedPaths.insert(canon)
            let raw = try Data(contentsOf: url)
            let result = Live2DMotionSanitizer.patchTotalSegmentCountIfNeeded(raw)
            if result.patched {
                try result.data.write(to: url, options: [.atomic])
                patchedCount += 1
            }
        }

        if let motions = fileRefs["Motions"] as? [String: [[String: Any]]] {
            for (_, entries) in motions {
                for entry in entries {
                    if let file = entry["File"] as? String, !file.isEmpty {
                        let motionURL = try verifyReferencedFile(file, label: "Motion")
                        if motionURL.lastPathComponent.hasSuffix(".motion3.json") {
                            try sanitizeMotionFileIfNeeded(motionURL)
                        }
                    }
                }
            }
        }

        // Also sanitize any unreferenced .motion3.json files present in the staged Live2D pack.
        if let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                if fileURL.lastPathComponent.hasSuffix(".motion3.json") {
                    try sanitizeMotionFileIfNeeded(fileURL)
                }
            }
        }

        let coreRel = relativePath(of: coreURL, from: root)
        let modelRel = relativePath(of: modelURL, from: root)
        let modelStem = modelURL.lastPathComponent.replacingOccurrences(of: ".model3.json", with: "")
        let displayName = modelStem.isEmpty ? root.lastPathComponent : modelStem

        return AmadeusPackValidationResult(
            displayName: displayName,
            metadata: [
                "core_file": coreRel,
                "model_file": modelRel,
                "patched_motions": "\(patchedCount)",
            ]
        )
    }

    static func locateLive2DCubismCore(in root: URL, fileManager fm: FileManager = .default) -> URL? {
        let direct = root.appendingPathComponent("live2dcubismcore.min.js", isDirectory: false)
        if fm.fileExists(atPath: direct.path) {
            return direct.standardizedFileURL
        }
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        var matches: [URL] = []
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent == "live2dcubismcore.min.js" {
                matches.append(fileURL.standardizedFileURL)
            }
        }
        return matches.sorted { $0.path < $1.path }.first
    }

    static func locateLive2DModelJSON(in root: URL, fileManager fm: FileManager = .default) -> URL? {
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        var matches: [URL] = []
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent.hasSuffix(".model3.json") {
                matches.append(fileURL.standardizedFileURL)
            }
        }
        guard !matches.isEmpty else { return nil }
        let sorted = matches.sorted { lhs, rhs in
            let lhsRel = relativePath(of: lhs, from: root)
            let rhsRel = relativePath(of: rhs, from: root)
            let lhsInModelDir = lhsRel.hasPrefix("model/")
            let rhsInModelDir = rhsRel.hasPrefix("model/")
            if lhsInModelDir != rhsInModelDir {
                return lhsInModelDir
            }
            return lhsRel < rhsRel
        }
        return sorted.first
    }

    static func relativePath(of fileURL: URL, from root: URL) -> String {
        let rootPath = canonicalPath(for: root)
        let filePath = canonicalPath(for: fileURL)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        if filePath.hasPrefix(prefix) {
            return String(filePath.dropFirst(prefix.count))
        }
        return fileURL.lastPathComponent
    }
}

// END AmadeusPackStoreCore

private let packStoreLogger = Logger(subsystem: "com.openminis.amadeus", category: "PackStore")

extension AmadeusPackStore {
    static let shared: AmadeusPackStore = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let root = docs.appendingPathComponent("AmadeusPacks", isDirectory: true)
        return AmadeusPackStore(
            rootDirectory: root,
            validator: { kind, stagedURL in
                try AmadeusPackStore.validateStagedPack(kind: kind, at: stagedURL)
            }
        )
    }()

    /// Run an async hot-import on a background thread protected by a UIKit background task assertion.
    @discardableResult
    func importPack(kind: AmadeusPackKind, from sourceURL: URL) async throws -> AmadeusPackDescriptor {
        #if canImport(UIKit)
        final class BGTaskBox: @unchecked Sendable {
            private let lock = NSLock()
            private var identifier: UIBackgroundTaskIdentifier = .invalid

            func set(_ id: UIBackgroundTaskIdentifier) {
                lock.lock()
                identifier = id
                lock.unlock()
            }

            func take() -> UIBackgroundTaskIdentifier {
                lock.lock()
                let id = identifier
                identifier = .invalid
                lock.unlock()
                return id
            }
        }
        let bgBox = BGTaskBox()
        await MainActor.run {
            let taskID = UIApplication.shared.beginBackgroundTask(withName: "AmadeusPackImport.\(kind.rawValue)") {
                let expired = bgBox.take()
                if expired != .invalid {
                    UIApplication.shared.endBackgroundTask(expired)
                }
            }
            bgBox.set(taskID)
        }
        defer {
            Task { @MainActor in
                let remaining = bgBox.take()
                if remaining != .invalid {
                    UIApplication.shared.endBackgroundTask(remaining)
                }
            }
        }
        #endif

        return try await Task.detached(priority: .userInitiated) { [self] in
            let descriptor = try self.importPackCore(kind: kind, from: sourceURL)
            packStoreLogger.info(
                "[PackStore] imported kind=\(kind.rawValue) version=\(descriptor.version) name=\(descriptor.displayName)"
            )
            return descriptor
        }.value
    }

    // MARK: - Production Validators

    private static func validateStagedPack(kind: AmadeusPackKind, at root: URL) throws -> AmadeusPackValidationResult {
        switch kind {
        case .voice:
            return try validateVoicePack(at: root)
        case .rag:
            return try validateRAGPack(at: root)
        case .live2d:
            return try validateAndSanitizeLive2DPack(at: root)
        }
    }

    private static func validateVoicePack(at root: URL) throws -> AmadeusPackValidationResult {
        let fm = FileManager.default
        let manifestURL = root.appendingPathComponent("bundle_manifest.json", isDirectory: false)
        guard fm.fileExists(atPath: manifestURL.path) else {
            throw AmadeusPackError.validationFailed("语音包缺少 bundle_manifest.json（请选择 .gsvbundle 目录）")
        }

        let manifest: VoiceBundleManifest
        do {
            manifest = try VoiceBundleManifest.load(from: manifestURL)
        } catch {
            throw AmadeusPackError.validationFailed("bundle_manifest.json 解析失败：\(error.localizedDescription)")
        }

        guard manifest.family.id == .gsvVITS, case .vits = manifest.pipeline else {
            throw AmadeusPackError.validationFailed(
                "不支持的语音包架构（\(manifest.family.id.rawValue)），当前仅支持 gsv-vits 语音包"
            )
        }

        guard !manifest.voices.prompts.isEmpty else {
            throw AmadeusPackError.validationFailed("语音包不包含任何可用音色")
        }

        // Verify referenced model artifacts exist on disk (fast existence check, no Core ML compile).
        if let rawData = try? Data(contentsOf: manifestURL),
           let rawJSON = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
           let artifacts = rawJSON["artifacts"] as? [String: [String: Any]] {
            for (artifactName, spec) in artifacts {
                if let rel = spec["path"] as? String, !rel.isEmpty {
                    let target = root.appendingPathComponent(rel).standardizedFileURL
                    guard isPathContained(target, within: root) else {
                        throw AmadeusPackError.symlinkEscape(rel)
                    }
                    guard fm.fileExists(atPath: target.path) else {
                        throw AmadeusPackError.validationFailed("缺少模型产物 \(artifactName)：\(rel)")
                    }
                }
            }
        }

        // Enforce P_bundle >= 16 across all voices in the staged bundle.
        let voiceStore = VoicePromptStore(bundleURL: root, manifest: manifest)
        var pBundle = Int.max
        var worstVoice = manifest.voices.defaultVoice
        for voiceName in manifest.voices.prompts.keys.sorted() {
            let prompt = try {
                do {
                    return try voiceStore.loadPrompt(named: voiceName)
                } catch {
                    throw AmadeusPackError.validationFailed("音色 \(voiceName) prompt 损坏或缺失：\(error.localizedDescription)")
                }
            }()
            let promptPhoneCount = try prompt.withInt32Tensor("prompt_phone_ids") { buf, _ in buf.count }
            let promptCodeCount = try prompt.withInt32Tensor("prompt_codes") { buf, _ in buf.count }
            let pSafe = VITSPipeline<CoreMLBackend, AmadeusJapaneseFrontend>.safeMaxTargetPhones(
                manifest: manifest,
                promptPhoneCount: promptPhoneCount,
                promptCodeCount: promptCodeCount
            )
            if pSafe < pBundle {
                pBundle = pSafe
                worstVoice = voiceName
            }
        }

        let minSafe = VITSPipeline<CoreMLBackend, AmadeusJapaneseFrontend>.minimumSafeTargetPhones
        guard pBundle >= minSafe else {
            throw AmadeusPackError.validationFailed(
                "参考音频过长（音色 \(worstVoice) P_bundle=\(pBundle) < 安全下限 \(minSafe)）"
            )
        }

        guard AmadeusSpeechService.locateOpenJTalkDictionary(bundleURL: root, manifest: manifest) != nil else {
            throw AmadeusPackError.validationFailed("缺少 OpenJTalk 日语词典（sys.dic）")
        }

        let displayName = manifest.displayName ?? manifest.bundleID
        return AmadeusPackValidationResult(
            displayName: displayName,
            metadata: [
                "bundle_id": manifest.bundleID,
                "sample_rate": "\(manifest.audio.sampleRate)",
                "voices": "\(manifest.voices.prompts.count)",
                "p_bundle": "\(pBundle)",
            ]
        )
    }

    private static func validateRAGPack(at root: URL) throws -> AmadeusPackValidationResult {
        let fm = FileManager.default
        let manifestURL = root.appendingPathComponent("mobile-manifest.json", isDirectory: false)
        guard fm.fileExists(atPath: manifestURL.path) else {
            throw AmadeusPackError.validationFailed("RAG 知识包缺少 mobile-manifest.json")
        }

        let mobile: MobileRAGResources
        do {
            mobile = try MobileRAGResources(folder: root)
        } catch {
            throw AmadeusPackError.validationFailed("RAG 契约校验失败：\(error.localizedDescription)")
        }

        guard mobile.embeddedCompiledModelURL != nil else {
            throw AmadeusPackError.validationFailed("RAG 知识包缺少内嵌预编译模型 \(mobile.compiledModelName).mlmodelc")
        }

        do {
            try MobileRAGResources.verifyCompiledModel(folder: root)
        } catch {
            throw AmadeusPackError.validationFailed("预编译 Core ML 权重哈希校验失败：\(error.localizedDescription)")
        }

        let displayName: String
        switch mobile.packVariant {
        case "sanitized":
            displayName = "脱敏知识包"
        case "full":
            displayName = "完整知识包"
        default:
            displayName = mobile.packVariant
        }

        return AmadeusPackValidationResult(
            displayName: displayName,
            metadata: [
                "pack_variant": mobile.packVariant,
                "chunk_count": "\(mobile.resources.chunks.count)",
                "sanitized": mobile.isSanitized ? "true" : "false",
                "compiled_model": mobile.compiledModelName,
            ]
        )
    }
}

/// Main-actor observable facade over `AmadeusPackStore.shared` for SwiftUI Settings panels.
@MainActor
final class AmadeusPackCenter: ObservableObject {
    static let shared = AmadeusPackCenter()

    @Published private(set) var activeDescriptors: [AmadeusPackKind: AmadeusPackDescriptor] = [:]
    @Published private(set) var importingKinds: Set<AmadeusPackKind> = []
    @Published private(set) var lastErrors: [AmadeusPackKind: String] = [:]
    @Published private(set) var lastSuccessMessages: [AmadeusPackKind: String] = [:]

    private let store: AmadeusPackStore
    private var cancellables: Set<AnyCancellable> = []

    init(store: AmadeusPackStore = .shared) {
        self.store = store
        refresh()
        NotificationCenter.default.publisher(for: AmadeusPackStore.packDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refresh()
            }
            .store(in: &cancellables)
    }

    func refresh() {
        var next: [AmadeusPackKind: AmadeusPackDescriptor] = [:]
        for kind in AmadeusPackKind.allCases {
            if let desc = store.activeDescriptor(for: kind) {
                next[kind] = desc
            }
        }
        activeDescriptors = next
    }

    func importPack(kind: AmadeusPackKind, from url: URL) {
        guard !importingKinds.contains(kind) else { return }
        // Acquire security-scoped resource access synchronously inside the `.fileImporter` completion
        // scope before hopping onto an async `Task`, and release it in `defer` when import completes.
        let outerScoped = url.startAccessingSecurityScopedResource()
        importingKinds.insert(kind)
        lastErrors[kind] = nil
        lastSuccessMessages[kind] = nil

        Task { [weak self] in
            defer {
                if outerScoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            guard let self else { return }
            do {
                let descriptor = try await self.store.importPack(kind: kind, from: url)
                self.refresh()
                self.lastSuccessMessages[kind] = "已导入：\(descriptor.displayName)"
            } catch {
                self.lastErrors[kind] = error.localizedDescription
            }
            self.importingKinds.remove(kind)
        }
    }

    func recordPickerError(kind: AmadeusPackKind, error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError {
            return
        }
        lastSuccessMessages[kind] = nil
        lastErrors[kind] = "选择目录失败：\(error.localizedDescription)"
    }

    func removePack(kind: AmadeusPackKind) {
        guard !importingKinds.contains(kind) else { return }
        lastErrors[kind] = nil
        lastSuccessMessages[kind] = nil
        do {
            try store.removeActivePack(kind: kind)
            refresh()
            lastSuccessMessages[kind] = "已移除当前\(kind.shortTitle)"
        } catch {
            lastErrors[kind] = error.localizedDescription
        }
    }
}
