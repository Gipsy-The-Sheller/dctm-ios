import Foundation
import CryptoKit
import ZIPFoundation

/// Web front-end hot-update manager (parity with the Android manager).
///
/// Downloads the SHA-256-verified web bundle from GitHub Pages, safely extracts
/// it into app-private storage, and atomically switches the active version.
/// Updating the native app build number invalidates hot files created for the
/// previous native shell. Bundled web assets are always used as fallback.
final class WebHotUpdateManager {
    static let defaultManifestURL = URL(string: "https://gipsy-the-sheller.github.io/android-web-update/latest.json")!
    private static let defaultAllowedHosts: Set<String> = ["gipsy-the-sheller.github.io"]

    private static let connectTimeout: TimeInterval = 15
    private static let requestTimeout: TimeInterval = 30
    private static let maxManifestBytes = 128 * 1024
    private static let maxBundleBytes: Int64 = 60 * 1024 * 1024
    private static let maxUnzippedBytes: Int64 = 180 * 1024 * 1024
    private static let maxZipEntries = 4000

    private static let allowedRoots: Set<String> = [
        "assets", "cv", "dctm", "works", "yrplot", "zjxc", "biowasm"
    ]
    private static let allowedRootFiles: Set<String> = [
        "bhl.svg", "favicon.ico", "open-access.svg"
    ]
    private static let busyStates: Set<String> = ["checking", "downloading", "extracting", "applying"]

    enum HotError: LocalizedError {
        case invalidManifest(String)
        case invalidURL
        case http(Int)
        case bundleTooLarge
        case sizeMismatch
        case shaMismatch
        case invalidZip
        case unsafePath(String)
        case tooManyEntries
        case expandsTooLarge
        case missingEntry(String)
        case unsupportedEntry(String)
        case downloadFailed

        var errorDescription: String? {
            switch self {
            case .invalidManifest(let why): return "invalid manifest: \(why)"
            case .invalidURL: return "invalid bundle URL"
            case .http(let code): return "HTTP \(code)"
            case .bundleTooLarge: return "bundle expands beyond limit"
            case .sizeMismatch: return "bundle size mismatch"
            case .shaMismatch: return "bundle SHA-256 mismatch"
            case .invalidZip: return "invalid zip archive"
            case .unsafePath(let path): return "unsafe zip entry: \(path)"
            case .tooManyEntries: return "too many zip entries"
            case .expandsTooLarge: return "bundle expands beyond limit"
            case .missingEntry(let name): return "bundle missing \(name)"
            case .unsupportedEntry(let name): return "unsupported zip entry: \(name)"
            case .downloadFailed: return "download failed"
            }
        }
    }

    private final class ResultBox {
        var data: Data?
        var error: Error?
    }

    private final class ProgressGate {
        private var last = -2
        private let lock = NSLock()
        func shouldEmit(_ percent: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if percent == last { return false }
            if percent >= 99 || percent - last >= 2 {
                last = percent
                return true
            }
            return false
        }
    }

    private final class DownloadDelegate: NSObject, URLSessionDataDelegate {
        let expectedBytes: Int64
        let maxBytes: Int64
        let onProgress: (Int) -> Void
        let onComplete: (Result<Data, Error>) -> Void
        private var buffer = Data()
        private var statusCode = 0
        private var terminalError: Error?
        private var completed = false

        init(expectedBytes: Int64, maxBytes: Int64, onProgress: @escaping (Int) -> Void, onComplete: @escaping (Result<Data, Error>) -> Void) {
            self.expectedBytes = expectedBytes
            self.maxBytes = maxBytes
            self.onProgress = onProgress
            self.onComplete = onComplete
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if let http = response as? HTTPURLResponse {
                statusCode = http.statusCode
            } else {
                statusCode = 0
            }
            if statusCode == 200 {
                completionHandler(.allow)
            } else {
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard statusCode == 200 else { return }
            buffer.append(data)
            if Int64(buffer.count) > maxBytes {
                terminalError = HotError.bundleTooLarge
                buffer.removeAll()
                dataTask.cancel()
                return
            }
            let percent = Int(min(Int64(99), Int64(buffer.count) * 100 / max(1, expectedBytes)))
            onProgress(percent)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish(error: error)
            session.finishTasksAndInvalidate()
        }

        private func finish(error: Error?) {
            if completed { return }
            completed = true
            if let terminalError = terminalError {
                onComplete(.failure(terminalError))
            } else if statusCode != 200 {
                onComplete(.failure(HotError.http(statusCode)))
            } else if let error = error {
                onComplete(.failure(error))
            } else {
                onComplete(.success(buffer))
            }
        }
    }

    private let lock = NSLock()
    private let filesRoot: URL
    private let rootDir: URL
    private let versionsDir: URL
    private let activeFile: URL
    private let appVersion: String
    private let appVersionCode: Int
    private let manifestURL: URL
    private let allowedHosts: Set<String>
    private let allowedSchemes: Set<String>

    private var bundledVersion = ""
    private var activeRoot: URL?

    private var activeVersion = ""
    private var activeSha = ""
    private var previousDir = ""
    private var previousVersion = ""
    private var previousSha = ""
    private var state = "idle"
    private var error = ""
    private var remoteVersion = ""
    private var minAppVersionCode = 0
    private var requiresAppUpdate = false
    private var lastCheckAt = ""
    private var updatedAt = ""
    private var downloadPercent = -1
    private var checking = false

    var onStatusChange: ((String) -> Void)?

    init(filesRoot: URL,
         appVersion: String,
         appVersionCode: Int,
         manifestURL: URL = WebHotUpdateManager.defaultManifestURL,
         allowedHosts: Set<String> = WebHotUpdateManager.defaultAllowedHosts,
         allowedSchemes: Set<String> = ["https"]) {
        self.filesRoot = filesRoot
        self.appVersion = appVersion
        self.appVersionCode = appVersionCode
        self.manifestURL = manifestURL
        self.allowedHosts = allowedHosts
        self.allowedSchemes = allowedSchemes
        rootDir = filesRoot.appendingPathComponent("web-hot", isDirectory: true)
        versionsDir = rootDir.appendingPathComponent("versions", isDirectory: true)
        activeFile = rootDir.appendingPathComponent("active.json")
        bundledVersion = WebAssets.bundledVersion()
        loadActiveFromDisk()
    }

    // MARK: - Status

    func statusJSONString() -> String {
        lock.lock()
        defer { lock.unlock() }
        return statusJSONLocked()
    }

    private func statusJSONLocked() -> String {
        var dict: [String: Any] = [
            "supported": true,
            "appVersion": appVersion,
            "appVersionCode": appVersionCode,
            "bundledVersion": bundledVersion,
            "activeVersion": activeRoot != nil ? activeVersion : "",
            "activeSha256": activeRoot != nil ? activeSha : "",
            "previousVersion": previousVersion,
            "remoteVersion": remoteVersion,
            "state": state,
            "busy": checking || Self.busyStates.contains(state),
            "error": error,
            "requiresAppUpdate": requiresAppUpdate,
            "minAppVersionCode": minAppVersionCode,
            "lastCheckAt": lastCheckAt,
            "updatedAt": updatedAt,
            "downloadPercent": downloadPercent,
            "manifestUrl": manifestURL.absoluteString
        ]
        if activeRoot == nil {
            dict["activeVersion"] = ""
            dict["activeSha256"] = ""
        }
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: []) else {
            return "{\"supported\":true,\"state\":\"error\",\"error\":\"status serialization failed\"}"
        }
        return String(data: data, encoding: .utf8) ?? "{\"supported\":true,\"state\":\"error\"}"
    }

    private func notifyStatus() {
        let status = statusJSONString()
        onStatusChange?(status)
    }

    // MARK: - Serving

    func findHotFile(_ path: String) -> URL? {
        lock.lock()
        let root = activeRoot
        lock.unlock()
        guard let root = root, !path.isEmpty else { return nil }
        let decoded = path.removingPercentEncoding ?? path
        if path.hasPrefix("/") || path.contains("..") || path.contains("\\") || path.contains("\0") ||
            decoded.contains("..") || decoded.contains("\\") || decoded.contains("\0") {
            return nil
        }
        let rootPath = root.standardizedFileURL.path
        var candidate = root.standardizedFileURL
        for component in path.split(separator: "/") {
            if component.isEmpty || component == "." || component == ".." { return nil }
            candidate.appendPathComponent(String(component))
        }
        candidate = candidate.standardizedFileURL
        guard candidate.path.hasPrefix(rootPath + "/") else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir),
              !isDir.boolValue else {
            return nil
        }
        return candidate
    }

    // MARK: - Check / apply

    func startCheck() -> Bool {
        lock.lock()
        if checking {
            lock.unlock()
            return false
        }
        checking = true
        state = "checking"
        error = ""
        remoteVersion = ""
        requiresAppUpdate = false
        minAppVersionCode = 0
        downloadPercent = -1
        lock.unlock()
        notifyStatus()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runCheck()
        }
        return true
    }

    private func runCheck() {
        var staging: URL?
        defer {
            if let staging = staging {
                try? FileManager.default.removeItem(at: staging)
            }
            lock.lock()
            checking = false
            lock.unlock()
            notifyStatus()
        }

        do {
            let manifest = try fetchManifest()
            try validateManifestHeader(manifest)
            guard let remote = (manifest["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw HotError.invalidManifest("missing version")
            }
            let minCode = (manifest["min_app_version_code"] as? NSNumber)?.intValue ?? 0
            let checkTime = Self.isoNow()
            lock.lock()
            remoteVersion = remote
            minAppVersionCode = minCode
            lastCheckAt = checkTime
            lock.unlock()
            notifyStatus()

            if minCode > appVersionCode {
                lock.lock()
                requiresAppUpdate = true
                state = "skipped"
                lock.unlock()
                notifyStatus()
                return
            }

            lock.lock()
            let currentActive = activeRoot != nil ? activeVersion : ""
            let currentBundled = bundledVersion
            lock.unlock()
            if remote == currentActive || (currentActive.isEmpty && !currentBundled.isEmpty && remote == currentBundled) {
                lock.lock()
                state = "up-to-date"
                lock.unlock()
                notifyStatus()
                return
            }

            guard let bundle = manifest["bundle"] as? [String: Any] else {
                throw HotError.invalidManifest("missing bundle")
            }
            guard let urlString = bundle["url"] as? String,
                  let url = URL(string: urlString),
                  let scheme = url.scheme?.lowercased(),
                  allowedSchemes.contains(scheme),
                  let host = url.host?.lowercased(),
                  allowedHosts.contains(host) else {
                throw HotError.invalidURL
            }
            guard let shaRaw = bundle["sha256"] as? String,
                  let expectedBytesNumber = bundle["bytes"] as? NSNumber else {
                throw HotError.invalidManifest("missing bundle metadata")
            }
            let expectedBytes = expectedBytesNumber.int64Value
            let expectedSha = Self.normalizeSha(shaRaw)
            guard expectedBytes > 0, expectedBytes <= Self.maxBundleBytes else {
                throw HotError.bundleTooLarge
            }

            lock.lock()
            state = "downloading"
            downloadPercent = 0
            lock.unlock()
            notifyStatus()

            let zipData = try downloadVerified(url: url, expectedBytes: expectedBytes, expectedSha: expectedSha, version: remote)

            lock.lock()
            state = "extracting"
            downloadPercent = 100
            lock.unlock()
            notifyStatus()

            guard let safeVersion = Self.sanitizeVersion(remote) else {
                throw HotError.invalidManifest("invalid version name")
            }
            let fm = FileManager.default
            try fm.createDirectory(at: versionsDir, withIntermediateDirectories: true)
            let newStaging = versionsDir.appendingPathComponent(".staging-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: newStaging, withIntermediateDirectories: true)
            staging = newStaging
            try extractZip(data: zipData, to: newStaging)

            lock.lock()
            state = "applying"
            lock.unlock()
            notifyStatus()

            let target = versionsDir.appendingPathComponent(safeVersion, isDirectory: true)
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: newStaging, to: target)
            staging = nil

            var oldDir = ""
            var oldVersion = ""
            var oldSha = ""
            lock.lock()
            if let oldRoot = activeRoot {
                oldDir = "versions/\(oldRoot.lastPathComponent)"
                oldVersion = activeVersion
                oldSha = activeSha
            }
            lock.unlock()

            let now = Self.isoNow()
            var activeObject: [String: Any] = [
                "schema_version": 1,
                "app_version_code": appVersionCode,
                "version": remote,
                "sha256": expectedSha,
                "dir": "versions/\(target.lastPathComponent)",
                "updated_at": now
            ]
            if !oldDir.isEmpty {
                activeObject["previous"] = [
                    "dir": oldDir,
                    "version": oldVersion,
                    "sha256": oldSha
                ]
            }
            let activeData = try JSONSerialization.data(withJSONObject: activeObject, options: [.prettyPrinted, .sortedKeys])
            try activeData.write(to: activeFile, options: .atomic)

            var keep: Set<String> = [target.lastPathComponent]
            if !oldDir.isEmpty, let oldName = oldDir.split(separator: "/").last {
                keep.insert(String(oldName))
            }

            lock.lock()
            activeRoot = target
            activeVersion = remote
            activeSha = expectedSha
            if !oldDir.isEmpty {
                previousDir = oldDir
                previousVersion = oldVersion
                previousSha = oldSha
            } else {
                previousDir = ""
                previousVersion = ""
                previousSha = ""
            }
            updatedAt = now
            downloadPercent = 100
            error = ""
            state = "updated"
            lock.unlock()
            cleanupVersions(keeping: keep)
            notifyStatus()
        } catch {
            let isOffline = Self.isOfflineError(error)
            lock.lock()
            state = isOffline ? "offline" : "error"
            self.error = Self.safeErrorMessage(error)
            downloadPercent = -1
            lock.unlock()
            notifyStatus()
        }
    }

    func reset() -> Bool {
        lock.lock()
        if checking {
            lock.unlock()
            return false
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: rootDir.path) {
            do {
                try fm.removeItem(at: rootDir)
            } catch {
                lock.unlock()
                return false
            }
        }
        activeRoot = nil
        activeVersion = ""
        activeSha = ""
        previousDir = ""
        previousVersion = ""
        previousSha = ""
        remoteVersion = ""
        requiresAppUpdate = false
        minAppVersionCode = 0
        downloadPercent = -1
        lastCheckAt = ""
        updatedAt = ""
        error = ""
        state = "idle"
        lock.unlock()
        notifyStatus()
        return true
    }

    // MARK: - Manifest / download

    private func manifestRequestURL() -> URL {
        guard var components = URLComponents(url: manifestURL, resolvingAgainstBaseURL: false) else {
            return manifestURL
        }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970 * 1000))))
        components.queryItems = items
        return components.url ?? manifestURL
    }

    private func fetchManifest() throws -> [String: Any] {
        var request = URLRequest(url: manifestRequestURL(), cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: Self.requestTimeout)
        request.httpMethod = "GET"
        request.setValue("dctm-ios-updater", forHTTPHeaderField: "User-Agent")
        let box = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error = error {
                box.error = error
                return
            }
            guard let http = response as? HTTPURLResponse else {
                box.error = HotError.http(0)
                return
            }
            guard http.statusCode == 200 else {
                box.error = HotError.http(http.statusCode)
                return
            }
            guard let data = data, data.count <= Self.maxManifestBytes else {
                box.error = HotError.invalidManifest("manifest too large")
                return
            }
            box.data = data
        }
        task.resume()
        if semaphore.wait(timeout: .now() + Self.requestTimeout) == .timedOut {
            task.cancel()
            throw URLError(.timedOut)
        }
        if let error = box.error { throw error }
        guard let data = box.data else { throw HotError.invalidManifest("empty manifest") }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HotError.invalidManifest("not a JSON object")
        }
        return object
    }

    private func validateManifestHeader(_ manifest: [String: Any]) throws {
        let schema = (manifest["schema_version"] as? NSNumber)?.intValue ?? 0
        guard schema == 1 else { throw HotError.invalidManifest("unsupported schema") }
        guard (manifest["kind"] as? String) == "dctm-web" else {
            throw HotError.invalidManifest("unexpected kind")
        }
        guard let version = manifest["version"] as? String,
              Self.sanitizeVersion(version.trimmingCharacters(in: .whitespacesAndNewlines)) != nil else {
            throw HotError.invalidManifest("invalid version")
        }
        guard manifest["bundle"] is [String: Any] else {
            throw HotError.invalidManifest("missing bundle")
        }
    }

    private func downloadVerified(url: URL, expectedBytes: Int64, expectedSha: String, version: String) throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Self.requestTimeout
        configuration.timeoutIntervalForResource = 180
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let resultBox = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        let gate = ProgressGate()
        let delegate = DownloadDelegate(
            expectedBytes: expectedBytes,
            maxBytes: Self.maxBundleBytes,
            onProgress: { [weak self] percent in
                guard let self = self, gate.shouldEmit(percent) else { return }
                self.lock.lock()
                if self.remoteVersion == version {
                    self.downloadPercent = percent
                }
                self.lock.unlock()
                self.notifyStatus()
            },
            onComplete: { result in
                switch result {
                case .success(let data):
                    resultBox.data = data
                case .failure(let error):
                    resultBox.error = error
                }
                semaphore.signal()
            }
        )
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: url)
        task.resume()
        if semaphore.wait(timeout: .now() + 190) == .timedOut {
            task.cancel()
            session.invalidateAndCancel()
            throw URLError(.timedOut)
        }
        if let error = resultBox.error { throw error }
        guard let data = resultBox.data else { throw HotError.downloadFailed }
        guard Int64(data.count) == expectedBytes else { throw HotError.sizeMismatch }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == expectedSha else { throw HotError.shaMismatch }
        return data
    }

    // MARK: - Zip extraction

    private func extractZip(data: Data, to staging: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        let tmpURL = rootDir.appendingPathComponent("download-" + UUID().uuidString + ".zip.tmp")
        try data.write(to: tmpURL, options: .atomic)
        defer { try? fm.removeItem(at: tmpURL) }

        guard let archive = Archive(url: tmpURL, accessMode: .read) else {
            throw HotError.invalidZip
        }
        let stagingPath = staging.standardizedFileURL.path
        var entryCount = 0
        var totalBytes: Int64 = 0

        for entry in archive {
            entryCount += 1
            if entryCount > Self.maxZipEntries { throw HotError.tooManyEntries }
            let rawPath = entry.path
            if rawPath.isEmpty { continue }
            if rawPath.contains("\\") || rawPath.hasPrefix("/") || rawPath.contains("\0") ||
                rawPath.contains("//") || rawPath.split(separator: "/").contains("..") {
                throw HotError.unsafePath(rawPath)
            }
            var name = rawPath
            while name.hasPrefix("./") {
                name.removeFirst(2)
            }
            if name.isEmpty { continue }
            let isDirectory = rawPath.hasSuffix("/") || entry.type == .directory
            let clean = isDirectory && !name.hasSuffix("/") ? name + "/" : name
            try Self.validateZipPath(clean)

            var target = staging.standardizedFileURL
            for component in clean.split(separator: "/") {
                if component.isEmpty { continue }
                target.appendPathComponent(String(component))
            }
            target = target.standardizedFileURL
            let targetPath = target.path
            guard targetPath == stagingPath || targetPath.hasPrefix(stagingPath + "/") else {
                throw HotError.unsafePath(rawPath)
            }

            if isDirectory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            guard entry.type == .file else {
                throw HotError.unsupportedEntry(rawPath)
            }
            let declaredSize = Int64(entry.uncompressedSize)
            if declaredSize > Self.maxUnzippedBytes || totalBytes + declaredSize > Self.maxUnzippedBytes {
                throw HotError.expandsTooLarge
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            var fileData = Data()
            fileData.reserveCapacity(Int(max(0, declaredSize)))
            _ = try archive.extract(entry, consumer: { chunk in
                fileData.append(chunk)
                if totalBytes + Int64(fileData.count) > Self.maxUnzippedBytes {
                    throw HotError.expandsTooLarge
                }
            })
            totalBytes += Int64(fileData.count)
            if totalBytes > Self.maxUnzippedBytes {
                throw HotError.expandsTooLarge
            }
            try fileData.write(to: target, options: .atomic)
        }

        guard fm.fileExists(atPath: staging.appendingPathComponent("dctm/index.html").path) else {
            throw HotError.missingEntry("dctm/index.html")
        }
    }

    private static func validateZipPath(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        if components.count <= 1 {
            if !allowedRootFiles.contains(path) {
                throw HotError.unsafePath(path)
            }
            return
        }
        guard let first = components.first.map(String.init), allowedRoots.contains(first) else {
            throw HotError.unsafePath(path)
        }
    }

    // MARK: - Active pointer / cleanup

    private func loadActiveFromDisk() {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        guard fm.fileExists(atPath: activeFile.path) else {
            cleanupVersionsLocked(keeping: [])
            return
        }
        do {
            let data = try Data(contentsOf: activeFile)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw HotError.invalidManifest("active pointer is not an object")
            }
            let code = (object["app_version_code"] as? NSNumber)?.intValue ?? -1
            if code != appVersionCode {
                // Native app was upgraded: discard hot files created for an older shell.
                clearActiveLocked()
                cleanupVersionsLocked(keeping: [])
                return
            }
            let dirRel = object["dir"] as? String ?? ""
            let version = object["version"] as? String ?? ""
            let sha = object["sha256"] as? String ?? ""
            guard let dir = resolveVersionDir(dirRel),
                  fm.fileExists(atPath: dir.appendingPathComponent("dctm/index.html").path),
                  Self.sanitizeVersion(version) != nil else {
                clearActiveLocked()
                cleanupVersionsLocked(keeping: [])
                return
            }
            if !bundledVersion.isEmpty && version == bundledVersion {
                clearActiveLocked()
                cleanupVersionsLocked(keeping: [])
                return
            }
            activeRoot = dir
            activeVersion = version
            activeSha = sha
            updatedAt = object["updated_at"] as? String ?? ""

            var keep: Set<String> = [dir.lastPathComponent]
            if let prev = object["previous"] as? [String: Any],
               let prevRel = prev["dir"] as? String,
               let prevURL = resolveVersionDir(prevRel),
               fm.fileExists(atPath: prevURL.appendingPathComponent("dctm/index.html").path) {
                previousDir = "versions/\(prevURL.lastPathComponent)"
                previousVersion = prev["version"] as? String ?? ""
                previousSha = prev["sha256"] as? String ?? ""
                keep.insert(prevURL.lastPathComponent)
            }
            cleanupVersionsLocked(keeping: keep)
        } catch {
            clearActiveLocked()
            cleanupVersionsLocked(keeping: [])
        }
    }

    private func clearActiveLocked() {
        activeRoot = nil
        activeVersion = ""
        activeSha = ""
        previousDir = ""
        previousVersion = ""
        previousSha = ""
        try? FileManager.default.removeItem(at: activeFile)
    }

    private func resolveVersionDir(_ dirRel: String) -> URL? {
        if dirRel.isEmpty || dirRel.contains("..") || dirRel.contains("\\") { return nil }
        let prefix = "versions/"
        guard dirRel.hasPrefix(prefix) else { return nil }
        let name = String(dirRel.dropFirst(prefix.count))
        guard !name.isEmpty, !name.contains("/"), Self.sanitizeVersion(name) != nil else { return nil }
        return versionsDir.appendingPathComponent(name, isDirectory: true)
    }

    private func cleanupVersions(keeping: Set<String>) {
        lock.lock()
        cleanupVersionsLocked(keeping: keeping)
        lock.unlock()
    }

    private func cleanupVersionsLocked(keeping: Set<String>) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: versionsDir, includingPropertiesForKeys: nil) else {
            return
        }
        for entry in entries where !keeping.contains(entry.lastPathComponent) {
            try? fm.removeItem(at: entry)
        }
    }

    // MARK: - Helpers

    private static func sanitizeVersion(_ version: String) -> String? {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: "^[A-Za-z0-9._-]{1,80}$", options: .regularExpression) != nil else {
            return nil
        }
        return trimmed
    }

    private static func normalizeSha(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("sha256:") {
            s = String(s.dropFirst("sha256:".count))
        }
        return s
    }

    private static func isoNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }

    private static func safeErrorMessage(_ error: Error) -> String {
        if let hot = error as? HotError {
            return hot.errorDescription ?? "hot update failed"
        }
        if let urlError = error as? URLError {
            return "network error (\(urlError.code.rawValue))"
        }
        return error.localizedDescription
    }

    private static func isOfflineError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .timedOut, .dataNotAllowed:
            return true
        default:
            return false
        }
    }
}
