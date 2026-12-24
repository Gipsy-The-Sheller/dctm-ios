import Foundation

/// App-private local PDF library (parity with Android filesDir/pdfs).
final class PdfStore {
    private let dir: URL
    private let indexURL: URL
    private let lock = NSLock()
    private let pendingKey = "dctm_pending_open_pdf_id"

    init(baseDir: URL) {
        dir = baseDir.appendingPathComponent("pdfs", isDirectory: true)
        indexURL = dir.appendingPathComponent("index.json")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    // MARK: - Bridge API

    func listPdfsJSON() -> String {
        lock.lock()
        defer { lock.unlock() }
        return jsonString(readLiveIndexLocked()) ?? "[]"
    }

    func importPdfBase64(name: String, base64: String) -> String {
        guard let data = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]), !data.isEmpty else {
            return ""
        }
        lock.lock()
        defer { lock.unlock() }
        return importDataLocked(name: name, data: data) ?? ""
    }

    func readPdfBase64(id: String) -> String {
        let sid = sanitizePdfId(id)
        guard !sid.isEmpty else { return "" }
        lock.lock()
        defer { lock.unlock() }
        let fileURL = dir.appendingPathComponent(sid + ".pdf")
        guard let data = try? Data(contentsOf: fileURL) else { return "" }
        return data.base64EncodedString()
    }

    func deletePdf(id: String) -> Bool {
        let sid = sanitizePdfId(id)
        guard !sid.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        var entries = readLiveIndexLocked()
        let before = entries.count
        entries.removeAll { ($0["id"] as? String) == sid }
        if entries.count == before { return false }
        guard writeIndexLocked(entries) else { return false }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(sid + ".pdf"))
        return true
    }

    func renamePdf(id: String, title: String) -> String {
        let sid = sanitizePdfId(id)
        let nextTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty, !nextTitle.isEmpty else { return "" }
        lock.lock()
        defer { lock.unlock() }
        var entries = readLiveIndexLocked()
        guard let index = entries.firstIndex(where: { ($0["id"] as? String) == sid }) else { return "" }
        entries[index]["title"] = nextTitle
        entries[index]["updatedAt"] = Self.isoNow()
        guard writeIndexLocked(entries) else { return "" }
        return jsonString(entries[index]) ?? ""
    }

    func setPendingOpen(id: String) {
        let sid = sanitizePdfId(id)
        guard !sid.isEmpty else { return }
        UserDefaults.standard.set(sid, forKey: pendingKey)
    }

    func hasPendingOpen() -> Bool {
        let value = UserDefaults.standard.string(forKey: pendingKey) ?? ""
        return !sanitizePdfId(value).isEmpty
    }

    func consumePendingOpenPdf() -> String {
        let stored = UserDefaults.standard.string(forKey: pendingKey) ?? ""
        let sid = sanitizePdfId(stored)
        guard !sid.isEmpty else { return "" }
        UserDefaults.standard.removeObject(forKey: pendingKey)
        lock.lock()
        defer { lock.unlock() }
        let entries = readLiveIndexLocked()
        guard let meta = entries.first(where: { ($0["id"] as? String) == sid }) else { return "" }
        return jsonString(meta) ?? ""
    }

    /// Import a PDF opened from Files / another app via the document picker.
    /// Returns the metadata JSON (same shape as importPdfBase64) or nil.
    func importFile(at url: URL) -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        let name = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        defer { lock.unlock() }
        return importDataLocked(name: name.isEmpty ? "document.pdf" : name, data: data)
    }

    // MARK: - Import / index helpers

    private func importDataLocked(name: String, data: Data) -> String? {
        let safeName = sanitizePdfName(name)
        var entries = readLiveIndexLocked()
        if let existing = entries.first(where: {
            ($0["originalName"] as? String) == safeName && (($0["size"] as? NSNumber)?.intValue ?? -1) == data.count
        }) {
            var copy = existing
            copy["created"] = false
            return jsonString(copy)
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let id = "pdf-" + UUID().uuidString
        let fileURL = dir.appendingPathComponent(id + ".pdf")
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            return nil
        }
        let now = Self.isoNow()
        let meta: [String: Any] = [
            "id": id,
            "title": stripPdfExtension(safeName),
            "originalName": safeName,
            "size": data.count,
            "addedAt": now,
            "updatedAt": now
        ]
        var next: [[String: Any]] = [meta]
        next.append(contentsOf: entries)
        guard writeIndexLocked(next) else {
            try? fm.removeItem(at: fileURL)
            return nil
        }
        entries = []
        var copy = meta
        copy["created"] = true
        return jsonString(copy)
    }

    private func readIndexLocked() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: indexURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return object
    }

    private func readLiveIndexLocked() -> [[String: Any]] {
        let entries = readIndexLocked()
        let fm = FileManager.default
        var live: [[String: Any]] = []
        var changed = false
        for var entry in entries {
            guard let id = entry["id"] as? String, !sanitizePdfId(id).isEmpty else {
                changed = true
                continue
            }
            if !fm.fileExists(atPath: dir.appendingPathComponent(id + ".pdf").path) {
                changed = true
                continue
            }
            if entry["size"] == nil {
                changed = true
            }
            live.append(entry)
        }
        if changed {
            _ = writeIndexLocked(live)
        }
        return live
    }

    @discardableResult
    private func writeIndexLocked(_ entries: [[String: Any]]) -> Bool {
        guard let data = jsonData(entries) else { return false }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: indexURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: - JSON / naming

    private func jsonData(_ object: Any) -> Data? {
        guard JSONSerialization.isValidJSONObject(object) else { return nil }
        return try? JSONSerialization.data(withJSONObject: object, options: [])
    }

    private func jsonString(_ object: Any) -> String? {
        guard let data = jsonData(object) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func sanitizeFilename(_ name: String, maxLength: Int, fallback: String) -> String {
        var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "[\\\\/:*?\"<>|]+", with: "_", options: .regularExpression)
        if s.isEmpty { s = fallback }
        if s.count > maxLength { s = String(s.prefix(maxLength)) }
        return s
    }

    private func sanitizePdfName(_ name: String) -> String {
        sanitizeFilename(name, maxLength: 140, fallback: "document.pdf")
    }

    private func sanitizePdfId(_ id: String) -> String {
        let s = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.range(of: "^[A-Za-z0-9_-]{1,80}$", options: .regularExpression) != nil else {
            return ""
        }
        return s
    }

    private func stripPdfExtension(_ name: String) -> String {
        var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasSuffix(".pdf") {
            s = String(s.dropLast(4))
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "document" : s
    }

    private static func isoNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }
}
