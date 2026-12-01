// SPDX-License-Identifier: MPL-2.0
//
// The share extension of Warp Core (dev). Third-party, Warpinator-compatible.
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
            self?.extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
        }
        model.onCancel = { [weak self] error in
            self?.extensionContext?.cancelRequest(withError: error)
        }
        // A send from the sheet settles the share either way; it is not swiped away meanwhile.
        model.onBusy = { [weak self] busy in
            self?.isModalInPresentation = busy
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
        let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        model.start(with: items)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        for observer in hostObservers { NotificationCenter.default.removeObserver(observer) }
        hostObservers = []
        // Swiped down rather than Cancel or Done: clean up the same way.
        model.sheetDismissed()
    }

    /// The extension may be suspended once its host resigns active (a call, Control Center, a
    /// lock). Staging carries on under the expiring activity; these are logged for spike S3.
    private func observeHost() {
        let events: [(Notification.Name, String)] = [
            (.NSExtensionHostWillResignActive, "will resign active"),
            (.NSExtensionHostDidEnterBackground, "did enter background"),
            (.NSExtensionHostWillEnterForeground, "will enter foreground"),
            (.NSExtensionHostDidBecomeActive, "did become active"),
        ]
        hostObservers = events.map { name, label in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Diagnostics.hostEvent(label)
            }
        }
    }
}
