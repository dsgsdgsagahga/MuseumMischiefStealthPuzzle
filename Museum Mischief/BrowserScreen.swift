import SwiftUI
import WebKit

struct BrowserScreen: View {
    static let privacyURL = URL(string: "https://parcelpanic-factory.top/privacy.php")!
    let url: URL
    let manual: Bool
    let exit: () -> Void
    @State private var status = BrowserStatus.loading
    @State private var attempt = 0

    var body: some View {
        ZStack {
            MuseumBackdrop()
            BrowserFrame(url: url, status: $status)
                .id(attempt)
                .ignoresSafeArea(.container)
            if status == .loading {
                ProgressView().padding().background(.regularMaterial, in: Capsule())
            } else if status == .failed {
                MuseumBackdrop()
                VStack(spacing: 16) {
                    Image(systemName: "wifi.exclamationmark").font(.largeTitle)
                    Text("Unable to open this page")
                        .font(.system(.title2, design: .serif).bold())
                        .multilineTextAlignment(.center)
                    Button("Retry") {
                        status = .loading
                        attempt += 1
                    }.buttonStyle(PrimaryStyle())
                    Button("Open game", action: exit).frame(minHeight: 44)
                }.padding(24).frame(maxWidth: 380)
            }
        }
        .overlay(alignment: .topTrailing) {
            if manual {
                Button("Close", action: exit)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).frame(minHeight: 44)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                    .accessibilityIdentifier("closePolicy")
            }
        }
        .statusBarHidden(true)
        .preferredColorScheme(.dark)
    }
}

private enum BrowserStatus { case loading, ready, failed }

private struct BrowserFrame: UIViewRepresentable {
    let url: URL
    @Binding var status: BrowserStatus

    func makeCoordinator() -> Coordinator { Coordinator(status: $status) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = ContentSession.shared.dataStore
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        web.allowsBackForwardNavigationGestures = true
        web.accessibilityIdentifier = url == BrowserScreen.privacyURL ? url.absoluteString : "entryBrowser"
        context.coordinator.initialLoad = Task { @MainActor in
            await ContentSession.shared.prepare()
            guard !Task.isCancelled else { return }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-local-browser-page") {
                web.loadHTMLString("<html><body>Browser test page</body></html>", baseURL: nil)
                return
            }
            #endif
            web.load(RequestPolicy.fresh(URLRequest(url: url)))
        }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.initialLoad?.cancel()
        web.navigationDelegate = nil
        web.uiDelegate = nil
        web.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        @Binding var status: BrowserStatus
        var initialLoad: Task<Void, Never>?
        private var hasDisplayedPage = false
        init(status: Binding<BrowserStatus>) { _status = status }

        func webView(_ web: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if !hasDisplayedPage, response.isForMainFrame,
               let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
                status = .failed
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }

        func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
            hasDisplayedPage = true
            status = .ready
        }

        func webView(_ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handle(error)
        }

        func webView(_ web: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handle(error)
        }

        private func handle(_ error: Error) {
            let failure = error as NSError
            if !hasDisplayedPage && !(failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled) {
                status = .failed
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { status = .failed }

        func webView(_ web: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { web.load(navigationAction.request) }
            return nil
        }
    }
}
