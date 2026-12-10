// SPDX-License-Identifier: MPL-2.0
//
// The share extension of Warp Transfer. Third-party, Warpinator-compatible.
// Not affiliated with Linux Mint or the Warpinator developers.

import SwiftUI
import UIKit

/// The principal class (NSExtensionPrincipalClass): hosts the SwiftUI sheet, with no storyboard.
///
/// An extension must launch well under a second, so nothing is read until the sheet is on screen.
final class ShareViewController: UIViewController {
    private let model = ShareModel()
    private let metrics = MetricsWatcher()
    private var started = false
    private var hostObservers: [any NSObjectProtocol] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        model.onComplete = { [weak self] in
            self?.removeHostObservers()
            self?.extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
        }
        model.onCancel = { [weak self] error in
            self?.removeHostObservers()
            self?.extensionContext?.cancelRequest(withError: error)
        }
        // A send from the sheet settles the share either way; it is not swiped away meanwhile.
        model.onBusy = { [weak self] busy in
            self?.isModalInPresentation = busy
        }
        model.openApp = { [weak self] url, completion in
            guard let self else { return completion(false) }
            self.openThroughHost(url, completion: completion)
        }

        let host = UIHostingController(rootView: ShareView(model: model))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        observeHost()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Diagnostics.log.notice("first frame \(Diagnostics.sinceLaunch(), privacy: .public) after launch")
        metrics.start()
        model.canOpenApp = hostApplication() != nil
        let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        model.start(with: items)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Swiped down rather than Cancel or Done: clean up the same way.
        model.sheetDismissed()
        #if DEBUG
        // Gone mid-send: no closing phase has saved the log yet.
        if !model.isClosed { Diagnostics.saveOwnLog() }
        #endif
        // A send of files goes on after a swipe-down until its share is settled, and still hands
        // the share off if the host leaves meanwhile: the host's events go only once the model has
        // closed (`onComplete`, `onCancel`).
        if model.isClosed { removeHostObservers() }
    }

    /// The host's UIApplication, found up the responder chain: `NSExtensionContext.open` fails for
    /// share extensions, and `UIApplication.shared` is unavailable in extensions.
    private func hostApplication() -> UIApplication? {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication { return application }
            responder = current.next
        }
        return nil
    }

    /// Opens `url` with the host's -openURL:options:completionHandler:, called through the runtime
    /// (the Swift method is unavailable in extensions). Spike, iOS 27.2 Simulator: the app opens in
    /// about 60 ms warm, 2.8 s cold, and the completion says true.
    private func openThroughHost(_ url: URL, completion: @escaping @Sendable (Bool) -> Void) {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        guard let application = hostApplication(), application.responds(to: selector),
              let imp = application.method(for: selector) else {
            Diagnostics.log.error("open app: no UIApplication that opens URLs")
            return completion(false)
        }
        typealias OpenURL = @convention(c) (AnyObject, Selector, NSURL, NSDictionary,
                                            (@convention(block) (Bool) -> Void)?) -> Void
        let open = unsafeBitCast(imp, to: OpenURL.self)
        let block: @convention(block) (Bool) -> Void = { success in completion(success) }
        open(application, selector, url as NSURL, NSDictionary(), block)
    }

    private func removeHostObservers() {
        for observer in hostObservers { NotificationCenter.default.removeObserver(observer) }
        hostObservers = []
    }

    /// The extension may be suspended once its host resigns active (a call, Control Center, a
    /// lock). Staging carries on under the expiring activity. The model logs each event, and a
    /// share of files the sheet is sending itself acts on them (hands off, or finishes).
    private func observeHost() {
        let events: [(Notification.Name, ShareModel.HostEvent)] = [
            (.NSExtensionHostWillResignActive, .willResignActive),
            (.NSExtensionHostDidEnterBackground, .didEnterBackground),
            (.NSExtensionHostWillEnterForeground, .willEnterForeground),
            (.NSExtensionHostDidBecomeActive, .didBecomeActive),
        ]
        hostObservers = events.map { name, event in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.hostEvent(event) }
            }
        }
    }
}
