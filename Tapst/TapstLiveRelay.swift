//
//  TapstLiveRelay.swift
//  Tapst (MemoTap)
//
//  Keeps the Lock Screen card alive all day. ActivityKit ends a Live Activity
//  8 hours after it starts, and only the foreground app (or a push) can start a
//  new one. So the app registers its push-to-start token with a small relay
//  server (server/live-relay), which sends a "start" push about every 7.5 hours
//  (and just after midnight in timetable mode). The system starts a fresh card
//  and wakes the app, and `TapstLiveActivity.refresh()` fills it with the real
//  memos and ends the old card. Memo contents never leave the device — the
//  server only knows the token, time zone, card mode, and language.
//
//  App target only (not the widget).
//

import Foundation
import ActivityKit
import UIKit

enum TapstLiveRelay {
    /// Lambda Function URL of the relay server. Empty = relay off, and the app
    /// behaves exactly as before. Not a secret (it ships inside the app binary);
    /// the server validates every request instead.
    private static let endpoint = "https://zihyhpvm3hc5hvjdgvsacn5esa0fjvpr.lambda-url.ap-northeast-2.on.aws/"

    private static let tokenKey = "tapst.relay.token"
    private static let installIDKey = "tapst.relay.installID"
    private static let lastSyncKey = "tapst.relay.lastSync"

    private static var started = false
    private static var defaults: UserDefaults { TapstStorage.defaults }

    /// Call once at launch — including background launches, since that's when the
    /// system wakes the app after starting a relay card.
    static func start() {
        guard !started, let url = URL(string: endpoint), !endpoint.isEmpty else { return }
        started = true

        TapstLiveActivity.syncHook = { Task { await sync(to: url) } }

        // The token can change over time; always keep the server's copy current.
        Task {
            for await data in Activity<TapstActivityAttributes>.pushToStartTokenUpdates {
                defaults.set(data.map { String(format: "%02x", $0) }.joined(), forKey: tokenKey)
                await sync(to: url)
            }
        }

        // A card the relay just started: fill it with real content and end the
        // old one (refresh() adopts it via its `relayStartedAt` marker).
        Task {
            for await _ in Activity<TapstActivityAttributes>.activityUpdates {
                await TapstLiveActivity.refresh()
            }
        }

        // Whenever the app comes forward, quietly swap an aging card for a fresh
        // one. People who open the app at least every few hours then never see
        // the relay's push hand-off (which iOS shows as a banner).
        Task {
            for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) {
                await TapstLiveActivity.renewIfOlder(than: renewAfter)
            }
        }
    }

    /// Card age after which opening the app silently replaces it.
    private static let renewAfter: TimeInterval = 2 * 60 * 60

    /// Tells the server what to do for this install: keep relaying (a card is
    /// live) or stop (no card — e.g. '할 일이 없으면 숨기기' ended it). Skips the
    /// request when nothing changed since the last successful sync.
    private static func sync(to url: URL) async {
        guard let token = defaults.string(forKey: tokenKey) else { return }

        let hasLiveCard = Activity<TapstActivityAttributes>.activities.contains {
            $0.activityState == .active || $0.activityState == .stale
        }
        var body: [String: Any] = ["id": installID]
        if hasLiveCard && ActivityAuthorizationInfo().areActivitiesEnabled {
            // A card started before this version has no recorded start; count
            // from now (worst case the first hand-off comes after it already ended,
            // and the next app open starts a fresh, tracked card).
            let startedAt = TapstStorage.activityStartedAt ?? {
                TapstStorage.activityStartedAt = Date()
                return Date()
            }()
            body["token"] = token
            body["startedAt"] = Int(startedAt.timeIntervalSince1970)
            body["tz"] = TimeZone.current.identifier
            body["mode"] = TapstStorage.lockScreenCardMode
            body["lang"] = Bundle.main.preferredLocalizations.first == "ko" ? "ko" : "en"
            #if DEBUG
            body["env"] = "sandbox"     // Xcode builds use the development APNs
            #else
            body["env"] = "production"  // TestFlight / App Store
            #endif
        } else {
            body["delete"] = true
        }

        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
              let signature = String(data: data, encoding: .utf8),
              signature != defaults.string(forKey: lastSyncKey) else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        request.timeoutInterval = 15
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            // Only remember a successful sync, so a failure retries next time.
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                defaults.set(signature, forKey: lastSyncKey)
            } else {
                print("TAPST_RELAY: sync rejected \((response as? HTTPURLResponse)?.statusCode ?? -1)")
            }
        } catch {
            print("TAPST_RELAY: sync failed: \(error)")
        }
    }

    /// Random per-install id (not tied to the user or device) naming this
    /// install's schedule on the server.
    private static var installID: String {
        if let id = defaults.string(forKey: installIDKey) { return id }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: installIDKey)
        return id
    }
}
