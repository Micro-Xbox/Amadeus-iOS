import SwiftUI
import UIKit
import WebKit

/// Opaque background container matching WebScene's `#131313` procedural backdrop (`BACKGROUND_COLOR`)
/// that reparents ``Live2DController``'s single warm ``WKWebView`` across chat sessions without
/// recreating WebGL state or reloading `.moc3` assets.
final class Live2DStageHostView: UIView {
    static let stageBackgroundColor = UIColor(white: 19.0 / 255.0, alpha: 1.0)

    weak var hostedWebView: WKWebView?
    var onWindowAttach: ((Live2DStageHostView) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Self.stageBackgroundColor
        isOpaque = true
        // Background Live2D stage is display-only behind AIChatView and must never steal gestures.
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func mount(webView: WKWebView) {
        if webView.superview !== self {
            webView.removeFromSuperview()
            webView.frame = bounds
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(webView)
        } else if webView.frame != bounds {
            webView.frame = bounds
        }
        if webView.scrollView.contentOffset != .zero {
            webView.scrollView.setContentOffset(.zero, animated: false)
        }
        hostedWebView = webView
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let webView = hostedWebView, webView.superview === self else { return }
        if webView.frame != bounds {
            webView.frame = bounds
        }
        if webView.scrollView.contentOffset != .zero {
            webView.scrollView.setContentOffset(.zero, animated: false)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            onWindowAttach?(self)
        }
    }
}

/// Non-interactive SwiftUI host wrapping ``Live2DController``'s warm reusable ``WKWebView``.
struct Live2DWebView: UIViewRepresentable {
    let controller: Live2DController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> Live2DStageHostView {
        let host = Live2DStageHostView(frame: .zero)
        let coordinator = context.coordinator
        host.onWindowAttach = { [weak coordinator] view in
            coordinator?.attachSharedWebView(to: view)
        }
        coordinator.attachSharedWebView(to: host)
        return host
    }

    func updateUIView(_ uiView: Live2DStageHostView, context: Context) {
        context.coordinator.controller = controller
        if uiView.window != nil,
           controller.currentHost !== uiView,
           controller.lastError != Live2DController.webProcessTerminatedLoopError {
            context.coordinator.attachSharedWebView(to: uiView)
        }
    }

    static func dismantleUIView(_ uiView: Live2DStageHostView, coordinator: Coordinator) {
        uiView.onWindowAttach = nil
        coordinator.controller.detachHost(uiView)
    }

    // MARK: - Host Coordinator & Persistent Shared WebView Delegate

    @MainActor
    final class Coordinator {
        var controller: Live2DController

        init(controller: Live2DController) {
            self.controller = controller
        }

        func attachSharedWebView(to host: Live2DStageHostView) {
            let target = controller.attachHost(host) { [controller] in
                Self.makeSharedWebView(controller: controller, initialFrame: host.bounds)
            }
            if let webView = target as? WKWebView {
                host.mount(webView: webView)
            }
        }

        private static func makeSharedWebView(
            controller: Live2DController,
            initialFrame: CGRect
        ) -> (target: any Live2DWebTarget, teardown: (any Live2DWebTarget) -> Void) {
            let delegate = SharedWebViewDelegate(controller: controller)
            let localResources = LocalWebResources(
                live2DLease: AmadeusPackStore.shared.acquireActiveLease(for: .live2d)
            )
            controller.onRefreshLive2DPack = { [weak localResources] in
                let nextLease = AmadeusPackStore.shared.acquireActiveLease(for: .live2d)
                localResources?.replaceLive2DPack(lease: nextLease)
            }

            let configuration = WKWebViewConfiguration()
            configuration.setURLSchemeHandler(localResources, forURLScheme: LocalWebResources.scheme)
            configuration.userContentController.add(
                WeakScriptMessageHandler(delegate: delegate),
                name: Live2DController.messageHandlerName
            )
            configuration.allowsInlineMediaPlayback = true
            configuration.defaultWebpagePreferences.allowsContentJavaScript = true

            let webView = WKWebView(frame: initialFrame, configuration: configuration)
            webView.navigationDelegate = delegate
            webView.isOpaque = true
            webView.backgroundColor = Live2DStageHostView.stageBackgroundColor
            webView.scrollView.isOpaque = true
            webView.scrollView.backgroundColor = Live2DStageHostView.stageBackgroundColor
            webView.scrollView.isScrollEnabled = false
            webView.scrollView.bounces = false
            webView.scrollView.contentInsetAdjustmentBehavior = .never
            webView.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
            webView.allowsBackForwardNavigationGestures = false
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            // Background Live2D stage is display-only behind AIChatView and must never steal gestures.
            webView.isUserInteractionEnabled = false

            let teardown: (any Live2DWebTarget) -> Void = { [weak controller] target in
                // Retain `delegate` and `localResources` for the lifetime of the shared WKWebView
                // until explicit teardown.
                _ = delegate
                controller?.onRefreshLive2DPack = nil
                localResources.releaseLease()
                guard let wv = target as? WKWebView else { return }
                wv.evaluateJavaScript("window.amadeus?.dispatch({type: 'dispose'});", completionHandler: nil)
                wv.stopLoading()
                wv.navigationDelegate = nil
                wv.configuration.userContentController.removeScriptMessageHandler(
                    forName: Live2DController.messageHandlerName
                )
                wv.removeFromSuperview()
            }
            return (webView, teardown)
        }
    }

    @MainActor
    private final class SharedWebViewDelegate: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var controller: Live2DController?

        init(controller: Live2DController) {
            self.controller = controller
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == Live2DController.messageHandlerName,
                  let url = message.frameInfo.request.url,
                  LocalWebResources.isLocal(url) else { return }
            controller?.handleMessage(message.body)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(LocalWebResources.isLocal(url) ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            controller?.handleNavigationFailure(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            controller?.handleNavigationFailure(error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            controller?.handleWebProcessTerminated()
        }
    }

    private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
        weak var delegate: (any WKScriptMessageHandler)?

        init(delegate: any WKScriptMessageHandler) {
            self.delegate = delegate
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            delegate?.userContentController(userContentController, didReceive: message)
        }
    }
}
