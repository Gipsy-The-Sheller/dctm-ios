import Foundation

/// Locates the generated `WebAssets` folder inside the app bundle.
enum WebAssets {
    static func rootURL() -> URL? {
        let fm = FileManager.default
        guard let resourceURL = Bundle.main.resourceURL else { return nil }
        let candidates = [
            resourceURL.appendingPathComponent("WebAssets", isDirectory: true),
            resourceURL
        ]
        for candidate in candidates {
            let index = candidate.appendingPathComponent("dctm/index.html")
            if fm.fileExists(atPath: index.path) {
                return candidate
            }
        }
        if let bundleURL = Bundle.main.url(forResource: "WebAssets", withExtension: "bundle") {
            let nested = bundleURL.appendingPathComponent("WebAssets", isDirectory: true)
            if fm.fileExists(atPath: nested.appendingPathComponent("dctm/index.html").path) {
                return nested
            }
            if fm.fileExists(atPath: bundleURL.appendingPathComponent("dctm/index.html").path) {
                return bundleURL
            }
        }
        return nil
    }

    static func resolve(_ relativePath: String) -> URL? {
        guard let root = rootURL() else { return nil }
        let decoded = relativePath.removingPercentEncoding ?? relativePath
        if decoded.isEmpty || decoded.hasPrefix("/") || decoded.contains("..") ||
            decoded.contains("\\") || decoded.contains("\0") {
            return nil
        }
        var candidate = root.standardizedFileURL
        for component in decoded.split(separator: "/") {
            if component.isEmpty || component == "." { continue }
            candidate.appendPathComponent(String(component))
        }
        candidate = candidate.standardizedFileURL
        let rootPath = root.standardizedFileURL.path
        guard candidate.path.hasPrefix(rootPath + "/") else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir),
              !isDir.boolValue else {
            return nil
        }
        return candidate
    }

    static func bundledVersion() -> String {
        guard let root = rootURL() else { return "" }
        let buildFile = root.appendingPathComponent("web-build.json")
        guard let data = try? Data(contentsOf: buildFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = obj["version"] as? String else {
            return ""
        }
        return version.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
