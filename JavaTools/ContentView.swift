//
//  ContentView.swift
//  Python 学习工具 - iOS 壳（内置双模型版）
//
//  改动说明：
//  1. App 启动时在 127.0.0.1 上起一个极简 HTTP 服务，把包内的
//     index.html、webllm.mjs、models/3b、models/15b 暴露给 WKWebView。
//     （WKWebView 不支持 file:// 的 fetch，所以必须走本地 HTTP）
//  2. 网页从 http://127.0.0.1:端口/ 加载，index.html 里已打补丁：
//     检测到 127.0.0.1 时把 WebLLM 运行时和模型地址切到本地。
//  3. 仍保留 alert / confirm / prompt（对应 Python 的 input()）三个弹窗。
//
import SwiftUI
import WebKit
import Network
import UIKit

// MARK: - 极简本地 HTTP 服务

final class LocalHTTPServer {
    static let shared = LocalHTTPServer()

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "python.tools.local.http")
    private var currentPort: UInt16 = 0

    private init() {}

    func start(completion: @escaping (UInt16) -> Void) {
        if currentPort > 0 {
            completion(currentPort)
            return
        }
        tryBind([8765, 8766, 8767, 0], completion: completion)
    }

    private func tryBind(_ ports: [UInt16], completion: @escaping (UInt16) -> Void) {
        guard let candidate = ports.first else {
            completion(0)
            return
        }
        let nwPort: NWEndpoint.Port = candidate == 0 ? .any : NWEndpoint.Port(rawValue: candidate)!
        guard let l = try? NWListener(using: .tcp, on: nwPort) else {
            tryBind(Array(ports.dropFirst()), completion: completion)
            return
        }
        var settled = false
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self = self, let l = l else { return }
            switch state {
            case .ready:
                guard !settled else { return }
                settled = true
                self.listener = l
                self.currentPort = l.port?.rawValue ?? candidate
                NSLog("LocalHTTPServer ready on port %d", Int(self.currentPort))
                completion(self.currentPort)
            case .failed, .cancelled:
                guard !settled else { return }
                settled = true
                l.cancel()
                self.tryBind(Array(ports.dropFirst()), completion: completion)
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        l.start(queue: queue)
    }

    // MARK: 连接处理

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        readRequest(conn, buffer: Data())
    }

    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { conn.cancel(); return }
            var buf = buffer
            if let d = data { buf.append(d) }
            if let headerEnd = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(data: buf.subdata(in: 0..<headerEnd.lowerBound), encoding: .utf8) ?? ""
                self.respond(conn, head: head)
            } else if isComplete || error != nil || buf.count > 2_000_000 {
                conn.cancel()
            } else {
                self.readRequest(conn, buffer: buf)
            }
        }
    }

    private func respond(_ conn: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { conn.cancel(); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0]).uppercased()
        var path = String(parts[1])
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        path = path.removingPercentEncoding ?? path

        if method == "OPTIONS" {
            send(conn, status: "204 No Content", extraHeaders: "", bodyLength: 0, headOnly: true)
            return
        }
        guard method == "GET" || method == "HEAD" else {
            send(conn, status: "405 Method Not Allowed", extraHeaders: "", bodyLength: 0, headOnly: true)
            return
        }
        guard let fileURL = resolve(path),
              FileManager.default.fileExists(atPath: fileURL.path) else {
            send(conn, status: "404 Not Found", extraHeaders: "", bodyLength: 0, headOnly: method == "HEAD")
            return
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let mime = contentType(for: fileURL.pathExtension)

        var start: UInt64 = 0
        var end: UInt64 = size > 0 ? size - 1 : 0
        var partial = false
        if let rangeLine = lines.first(where: { $0.lowercased().hasPrefix("range:") }) {
            let value = rangeLine.drop(while: { $0 != ":" }).dropFirst()
                .trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("bytes=") {
                let spec = value.replacingOccurrences(of: "bytes=", with: "")
                let comps = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
                if comps.count == 2 {
                    if let s = UInt64(comps[0]) { start = s }
                    if let e = UInt64(comps[1]) { end = min(e, size > 0 ? size - 1 : 0) }
                    partial = true
                }
            }
        }
        if size == 0 {
            send(conn, status: "200 OK", extraHeaders: "Content-Type: \(mime)\r\n", bodyLength: 0, headOnly: true)
            return
        }
        if start >= size || end < start {
            conn.send(content: Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nConnection: close\r\n\r\n".utf8),
                      completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        let length = end - start + 1
        var extra = "Content-Type: \(mime)\r\nAccept-Ranges: bytes\r\n"
        if partial {
            extra += "Content-Range: bytes \(start)-\(end)/\(size)\r\n"
        }
        send(conn, status: partial ? "206 Partial Content" : "200 OK",
             extraHeaders: extra, bodyLength: length, headOnly: method == "HEAD")

        if method == "HEAD" { return }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            conn.cancel()
            return
        }
        try? handle.seek(toOffset: start)
        stream(conn, handle: handle, remaining: length)
    }

    private func send(_ conn: NWConnection, status: String, extraHeaders: String,
                      bodyLength: UInt64, headOnly: Bool) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Length: \(bodyLength)\r\n"
        header += extraHeaders
        header += "Access-Control-Allow-Origin: *\r\n"
        header += "Access-Control-Allow-Headers: *\r\n"
        header += "Access-Control-Allow-Methods: GET, HEAD, OPTIONS\r\n"
        header += "Connection: close\r\n\r\n"
        conn.send(content: Data(header.utf8), completion: .contentProcessed { error in
            if error != nil || headOnly {
                conn.cancel()
            }
        })
    }

    private func stream(_ conn: NWConnection, handle: FileHandle, remaining: UInt64) {
        if remaining == 0 {
            try? handle.close()
            conn.cancel()
            return
        }
        let chunk = Int(min(remaining, 512 * 1024))
        let data = handle.readData(ofLength: chunk)
        if data.isEmpty {
            try? handle.close()
            conn.cancel()
            return
        }
        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil {
                try? handle.close()
                conn.cancel()
                return
            }
            self?.stream(conn, handle: handle, remaining: remaining - UInt64(data.count))
        })
    }

    // MARK: 路由

    private func resolve(_ path: String) -> URL? {
        guard let base = Bundle.main.resourceURL else { return nil }
        var p = path
        if p.hasPrefix("/") { p.removeFirst() }
        if p.isEmpty || p == "index.html" {
            return base.appendingPathComponent("index.html")
        }
        if p == "webllm.mjs" {
            return base.appendingPathComponent("webllm.mjs")
        }
        let pairs: [(String, String)] = [
            ("m/3b/resolve/main/", "models/3b"),
            ("m/15b/resolve/main/", "models/15b"),
        ]
        for (prefix, dir) in pairs where p.hasPrefix(prefix) {
            let rest = String(p.dropFirst(prefix.count))
            if rest.isEmpty || rest.contains("..") { return nil }
            return base.appendingPathComponent(dir).appendingPathComponent(rest)
        }
        return nil
    }

    private func contentType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "wasm": return "application/wasm"
        case "css": return "text/css; charset=utf-8"
        case "txt": return "text/plain; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        default: return "application/octet-stream"
        }
    }
}

// MARK: - SwiftUI

struct ContentView: View {
    var body: some View {
        WebViewContainer()
            .ignoresSafeArea()
    }
}

struct WebViewContainer: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.allowsInlineMediaPlayback = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator

        LocalHTTPServer.shared.start { port in
            DispatchQueue.main.async {
                if port > 0, let url = URL(string: "http://127.0.0.1:\(port)/") {
                    webView.load(URLRequest(url: url))
                } else {
                    webView.loadHTMLString(
                        "<h1>本地服务启动失败</h1><p>请重新打开 App 再试。</p>",
                        baseURL: nil
                    )
                }
            }
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        // 网页里的 alert()
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
            present(alert)
        }

        // 网页里的 confirm()
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
            present(alert)
        }

        // 网页里的 prompt() —— 对应 Python 的 input()
        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
            let alert = UIAlertController(title: prompt, message: nil, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText ?? "" }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                completionHandler(alert.textFields?.first?.text ?? "")
            })
            present(alert)
        }

        private func present(_ alert: UIAlertController) {
            if let top = Self.topViewController() {
                top.present(alert, animated: true)
            }
        }

        private static func topViewController(_ base: UIViewController? = nil) -> UIViewController? {
            let b = base ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first(where: { $0.isKeyWindow })?
                .rootViewController
            if let nav = b as? UINavigationController { return topViewController(nav.visibleViewController) }
            if let tab = b as? UITabBarController { return topViewController(tab.selectedViewController) }
            if let presented = b?.presentedViewController { return topViewController(presented) }
            return b
        }
    }
}
