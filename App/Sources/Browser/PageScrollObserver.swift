import WebKit

/// UIKit exposes the document offset. Overflow elements and frame documents
/// report their own touch-driven travel through a separate content world.
final class PageScrollObserver: NSObject, WKScriptMessageHandler {
    private static let name = "ipbPageScroll"
    private static let world = WKContentWorld.world(name: "app.ipbrowser.pageScroll")
    private weak var owner: BrowserController?

    static func install(in controller: WKUserContentController, owner: BrowserController) {
        controller.removeScriptMessageHandler(forName: name, contentWorld: world)
        controller.add(PageScrollObserver(owner: owner), contentWorld: world, name: name)
        if !controller.userScripts.contains(where: { $0.source == source }) {
            controller.addUserScript(WKUserScript(
                source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
        }
    }

    private init(owner: BrowserController) {
        self.owner = owner
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let web = message.webView, let data = message.body as? [String: Double],
            let travel = data["travel"], travel.isFinite, let start = data["start"]
        else { return }
        owner?.observeNestedScroll(travel: CGFloat(travel), touchStartedAt: start / 1000, in: web)
    }

    private static let source = """
    (() => {
      const handler = window.webkit.messageHandlers.ipbPageScroll;
      const inFrame = window !== window.top;
      let origins = new WeakMap();
      let start = 0, last = 0;

      function offset(element, range, reverse) {
        return reverse ? Math.max(-range, Math.min(0, element.scrollTop))
                       : Math.max(0, Math.min(range, element.scrollTop));
      }

      function remember(element) {
        const height = element.clientHeight;
        const range = element.scrollHeight - height;
        if (range < 8) return;
        const reverse = getComputedStyle(element).flexDirection === 'column-reverse';
        origins.set(element, {top: offset(element, range, reverse), height, reverse});
      }

      document.addEventListener('touchstart', event => {
        origins = new WeakMap();
        start = Date.now();
        last = 0;
        if (!event.isTrusted || event.touches.length !== 1) return;
        const root = document.scrollingElement;
        for (const element of event.composedPath()) {
          if (element.nodeType === 1 && element !== root) remember(element);
        }
        if (inFrame && root) remember(root);
      }, {capture: true, passive: true});

      document.addEventListener('scroll', event => {
        const target = event.target === document ? document.scrollingElement : event.target;
        const origin = origins.get(target);
        if (!event.isTrusted || !origin) return;
        const now = Date.now();
        if (now - start > 1600 || now - last < 24) return;
        const range = target.scrollHeight - target.clientHeight;
        if (range < 8) return;
        const top = offset(target, range, origin.reverse);
        if (target.clientHeight !== origin.height) {
          origins.set(target, {top, height: target.clientHeight, reverse: origin.reverse});
          return;
        }
        last = now;
        handler.postMessage({travel: top - origin.top, start});
      }, {capture: true, passive: true});
    })();
    """
}
