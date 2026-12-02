//
//  ContentView.swift
//  Python 学习工具 - iOS 壳
//
//  用法:在 Xcode 里新建一个 SwiftUI App 项目,把自动生成的 ContentView.swift
//  内容全部删掉,粘贴本文件内容即可。然后把 python学习工具-offline.html
//  (单文件离线版,已内置 Python 运行时 + 本地 AI 模型库)重命名为 index.html,
//  拖进 Xcode 左侧项目导航器,勾选 "Copy items if needed" 和你的 target。
//
//  说明:这个壳用 WKWebView 加载 index.html,并补齐了网页里 alert / confirm /
//  prompt(对应 Python 的 input())三个弹窗,否则它们在 iOS App 里默认不显示。
//  注意:本地 3B 代码 AI 需要 WebGPU(iOS 17+ / Safari 17+ 才支持);
//  内置 Python 与教程、项目、速查等全部离线可用。
//
import SwiftUI
import WebKit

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

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator

        // 方式一:加载打包进 App 的 index.html(离线可用;本地存储可能不持久)
        if let url = Bundle.main.url(forResource: "index", withExtension: "html") {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            webView.loadHTMLString(
                "<h1>找不到 index.html</h1><p>请把 python学习工具-offline.html 重命名为 index.html 并拖进项目。</p>",
                baseURL: nil
            )
        }

        // 方式二(推荐,可持久保存项目/进度):把 HTML 部署到一个 https 地址后,注释掉上面两段,改用:
        // if let url = URL(string: "https://你的域名/") {
        //     webView.load(URLRequest(url: url))
        // }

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
