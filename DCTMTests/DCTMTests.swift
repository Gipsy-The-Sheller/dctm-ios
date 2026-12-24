import XCTest
import CryptoKit
@testable import DCTM

final class DCTMTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ name: String = "dctm-test") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirs.append(url)
        return url
    }

    func testBundledWebAssetsPresent() {
        XCTAssertNotNil(WebAssets.rootURL(), "WebAssets should be bundled in the app")
        XCTAssertNotNil(WebAssets.resolve("dctm/index.html"))
        XCTAssertNil(WebAssets.resolve("../Info.plist"))
        XCTAssertFalse(WebAssets.bundledVersion().isEmpty)
    }

    func testPdfStoreLifecycle() throws {
        let store = PdfStore(baseDir: try makeTempDir())
        let bytes = Data("%PDF-1.4 test".utf8)
        let importedJSON = store.importPdfBase64(name: "paper.pdf", base64: bytes.base64EncodedString())
        let imported = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(importedJSON.utf8)) as? [String: Any])
        let id = try XCTUnwrap(imported["id"] as? String)
        XCTAssertEqual(imported["created"] as? Bool, true)
        XCTAssertEqual(imported["title"] as? String, "paper")

        let listJSON = store.listPdfsJSON()
        let list = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(listJSON.utf8)) as? [[String: Any]])
        XCTAssertEqual(list.count, 1)

        let dupJSON = store.importPdfBase64(name: "paper.pdf", base64: bytes.base64EncodedString())
        let dup = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(dupJSON.utf8)) as? [String: Any])
        XCTAssertEqual(dup["id"] as? String, id)
        XCTAssertEqual(dup["created"] as? Bool, false)

        XCTAssertEqual(store.readPdfBase64(id: id), bytes.base64EncodedString())

        let renamedJSON = store.renamePdf(id: id, title: "renamed")
        let renamed = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(renamedJSON.utf8)) as? [String: Any])
        XCTAssertEqual(renamed["title"] as? String, "renamed")

        store.setPendingOpen(id: id)
        let pendingJSON = store.consumePendingOpenPdf()
        let pending = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(pendingJSON.utf8)) as? [String: Any])
        XCTAssertEqual(pending["id"] as? String, id)
        XCTAssertEqual(store.consumePendingOpenPdf(), "")

        XCTAssertTrue(store.deletePdf(id: id))
        XCTAssertFalse(store.deletePdf(id: id))
        XCTAssertEqual(store.readPdfBase64(id: id), "")
    }

    func testLocalHttpServerAndFileServing() throws {
        let root = try makeTempDir()
        let hello = root.appendingPathComponent("hello.txt")
        try Data("hello dctm".utf8).write(to: hello)
        let server = LocalHTTPServer { path in
            if path == "hello.txt" { return hello }
            if path == "sub/index.html" { return hello }
            return nil
        }
        let ready = expectation(description: "server ready")
        var assignedPort: UInt16 = 0
        server.onReady = { port in
            assignedPort = port
            ready.fulfill()
        }
        server.onFailure = { message in
            XCTFail("server failed: \(message)")
            ready.fulfill()
        }
        server.start(port: 48221)
        wait(for: [ready], timeout: 10)
        XCTAssertGreaterThan(assignedPort, 0)
        defer { server.stop() }

        func fetch(_ path: String, completion: @escaping (String?, Int?) -> Void) {
            guard let url = URL(string: "http://127.0.0.1:\(assignedPort)/\(path)") else {
                completion(nil, nil)
                return
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            URLSession.shared.dataTask(with: request) { data, response, error in
                let code = (response as? HTTPURLResponse)?.statusCode
                let text = data.flatMap { String(data: $0, encoding: .utf8) }
                completion(error == nil ? text : nil, code)
            }.resume()
        }

        let okExpect = expectation(description: "GET hello")
        fetch("hello.txt") { text, code in
            XCTAssertEqual(code, 200)
            XCTAssertEqual(text, "hello dctm")
            okExpect.fulfill()
        }
        wait(for: [okExpect], timeout: 10)

        let dirExpect = expectation(description: "directory index")
        fetch("sub/") { text, code in
            XCTAssertEqual(code, 200)
            XCTAssertEqual(text, "hello dctm")
            dirExpect.fulfill()
        }
        wait(for: [dirExpect], timeout: 10)

        let missingExpect = expectation(description: "404")
        fetch("missing.txt") { _, code in
            XCTAssertEqual(code, 404)
            missingExpect.fulfill()
        }
        wait(for: [missingExpect], timeout: 10)
    }

    func testWebHotUpdateEndToEnd() throws {
        let remoteRoot = try makeTempDir("remote")
        let filesRoot = try makeTempDir("app-support")
        let zipBase64 = "UEsDBBQAAAAIACoFmV0hcC07OwAAAEQAAAAPAAAAZGN0bS9pbmRleC5odG1ss1F08XcOiQxwVcgoyc2xs4GQSfkplXYuziG+Cpn+wQoZ+SUKpQUpiSWpCmmZFSWlRak2+mAVNvpg5QBQSwMEFAAAAAgAKgWZXQwrMIkgAAAAHgAAABYAAABhc3NldHMvanMvaW9zLXByb2JlLmpzK8/MS8kv14uPT0kuyfXMLw4oyk9KVbBVKCkqTbXmAgBQSwECFAAUAAAACAAqBZldIXAtOzsAAABEAAAADwAAAAAAAAAAAAAAgAEAAAAAZGN0bS9pbmRleC5odG1sUEsBAhQAFAAAAAgAKgWZXQwrMIkgAAAAHgAAABYAAAAAAAAAAAAAAIABaAAAAGFzc2V0cy9qcy9pb3MtcHJvYmUuanNQSwUGAAAAAAIAAgCBAAAAvAAAAAAA"
        let zipData = try XCTUnwrap(Data(base64Encoded: zipBase64))
        let zipURL = remoteRoot.appendingPathComponent("dctm-web-test.zip")
        try zipData.write(to: zipURL)
        let sha = "sha256:" + SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()

        let server = LocalHTTPServer { path in
            if path == "latest.json" || path == "dctm-web-test.zip" {
                return remoteRoot.appendingPathComponent(path)
            }
            return nil
        }
        let ready = expectation(description: "fixture server ready")
        var port: UInt16 = 0
        server.onReady = { assigned in
            port = assigned
            ready.fulfill()
        }
        server.onFailure = { message in
            XCTFail("fixture server failed: \(message)")
            ready.fulfill()
        }
        server.start(port: 48222)
        wait(for: [ready], timeout: 10)
        XCTAssertGreaterThan(port, 0)
        defer { server.stop() }

        let manifest: [String: Any] = [
            "schema_version": 1,
            "kind": "dctm-web",
            "version": "web-iosfixture",
            "min_app_version_code": 1,
            "bundle": [
                "url": "http://127.0.0.1:\(port)/dctm-web-test.zip",
                "sha256": sha,
                "bytes": zipData.count,
                "file_count": 2
            ]
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [])
        try manifestData.write(to: remoteRoot.appendingPathComponent("latest.json"))

        let manager = WebHotUpdateManager(
            filesRoot: filesRoot,
            appVersion: "1.1.1",
            appVersionCode: 6,
            manifestURL: URL(string: "http://127.0.0.1:\(port)/latest.json")!,
            allowedHosts: ["127.0.0.1"],
            allowedSchemes: ["http"]
        )
        XCTAssertTrue(manager.startCheck())
        var status: [String: Any] = [:]
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let data = manager.statusJSONString().data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                status = obj
                let state = (obj["state"] as? String) ?? ""
                let busy = (obj["busy"] as? Bool) ?? false
                if !busy && state != "checking" && state != "downloading" && state != "extracting" && state != "applying" {
                    break
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertEqual(status["state"] as? String, "updated", "unexpected status: \(status)")
        XCTAssertEqual(status["activeVersion"] as? String, "web-iosfixture")
        let hotIndex = try XCTUnwrap(manager.findHotFile("dctm/index.html"))
        let hotText = try String(contentsOf: hotIndex, encoding: .utf8)
        XCTAssertTrue(hotText.contains("hot update fixture"))
        XCTAssertNotNil(manager.findHotFile("assets/js/ios-probe.js"))
        XCTAssertNil(manager.findHotFile("../Info.plist"))
        XCTAssertTrue(manager.reset())
        XCTAssertNil(manager.findHotFile("dctm/index.html"))
        XCTAssertTrue(manager.statusJSONString().contains("\"state\":\"idle\""))
    }
}
