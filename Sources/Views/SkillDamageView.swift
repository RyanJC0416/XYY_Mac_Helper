import SwiftUI
import WebKit
import AppKit

/// 内嵌 WKWebView：承载全彩交互式技能数值调参台，原生支持 JS alert/confirm 弹窗。
struct SkillDamageWebView: NSViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")
        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.uiDelegate = context.coordinator
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        if #available(macOS 13.3, *) {
            webView.isInspectable = true
        }
        context.coordinator.loadedURL = url
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.loadedURL != url {
            context.coordinator.loadedURL = url
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate {
        var loadedURL: URL? = nil

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let msg = error.localizedDescription.replacingOccurrences(of: "<", with: "&lt;")
            webView.loadHTMLString("<body style='font-family:-apple-system;padding:24px;color:#dc2626;'><h3>加载调参台失败</h3><p>\(msg)</p></body>", baseURL: nil)
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping () -> Void
        ) {
            let alert = NSAlert()
            alert.messageText = "技能数值调参台"
            alert.informativeText = message
            alert.alertStyle = .informational
            alert.addButton(withTitle: "确定")
            if let win = webView.window {
                alert.beginSheetModal(for: win) { _ in completionHandler() }
            } else {
                alert.runModal()
                completionHandler()
            }
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptConfirmPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping (Bool) -> Void
        ) {
            let alert = NSAlert()
            alert.messageText = "确认操作"
            alert.informativeText = message
            alert.alertStyle = .warning
            alert.addButton(withTitle: "确定")
            alert.addButton(withTitle: "取消")
            if let win = webView.window {
                alert.beginSheetModal(for: win) { resp in
                    completionHandler(resp == .alertFirstButtonReturn)
                }
            } else {
                completionHandler(alert.runModal() == .alertFirstButtonReturn)
            }
        }
    }
}

struct SkillDamageView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var store: SkillDamageStore

    var body: some View {
        VStack(spacing: 0) {
            if let url = store.serverURL, store.isRunning {
                SkillDamageWebView(url: url)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.isStarting {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("正在启动技能数值调参台（加载 Global_法宝战斗_技能.xlsx）…")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text("技能数值调参台未就绪")
                        .font(.system(size: 15, weight: .semibold))
                    if let err = store.lastError, !err.isEmpty {
                        Text(err)
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 460)
                    }
                    HStack(spacing: 10) {
                        Button("重新启动") {
                            store.restart(unityProjectPath: state.unityProjectPath)
                        }
                        .controlSize(.regular)
                        Button("打开设置") {
                            state.activeSection = .settings
                        }
                        .controlSize(.regular)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            store.ensureStarted(unityProjectPath: state.unityProjectPath)
        }
        .onChange(of: state.unityProjectPath) { _, newPath in
            store.ensureStarted(unityProjectPath: newPath)
        }
    }
}
