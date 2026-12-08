//
//  ReviewPrompter.swift
//  Tapst (MemoTap)
//
//  Decides when the system App Store review prompt may be requested, following
//  Apple's HIG / App Review Guideline 5.6.1:
//  - only the system prompt (`requestReview`), no custom "Do you like us?" gate
//  - never on first launch / onboarding, never from a button tap
//  - only after sustained engagement, at a natural pause (after completing a memo)
//  - at most once per app version, with long spacing between attempts
//  The system additionally caps the prompt at 3 displays per 365 days.
//

import Foundation

enum ReviewPrompter {
    /// Used the app for at least a week (not a first-day impression).
    static let minDaysSinceFirstUse = 7
    /// Came back on several different days (habit, not a one-day burst).
    static let minActiveDays = 5
    /// Actually relies on the core feature.
    static let minMemosAdded = 10
    /// Our own spacing on top of the system's 3-per-year cap.
    static let minDaysBetweenPrompts = 120

    private static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    static func isEligible(now: Date = Date()) -> Bool {
        guard TapstEngagement.lastPromptVersion != currentVersion else { return false }
        guard let firstUse = TapstEngagement.firstUseDate,
              days(from: firstUse, to: now) >= minDaysSinceFirstUse else { return false }
        guard TapstEngagement.activeDays >= minActiveDays,
              TapstEngagement.memosAdded >= minMemosAdded else { return false }
        if let last = TapstEngagement.lastPromptDate,
           days(from: last, to: now) < minDaysBetweenPrompts { return false }
        return true
    }

    /// Recorded when we ask, since StoreKit doesn't report whether the alert appeared.
    static func markPrompted(now: Date = Date()) {
        TapstEngagement.lastPromptDate = now
        TapstEngagement.lastPromptVersion = currentVersion
    }

    private static func days(from start: Date, to end: Date) -> Int {
        Calendar.current.dateComponents([.day], from: start, to: end).day ?? 0
    }
}
