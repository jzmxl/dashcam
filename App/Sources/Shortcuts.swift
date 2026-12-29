import AppIntents
import DashKit
import SwiftUI

struct SaveLastIntent: AppIntent {
    static var title: LocalizedStringResource = "Save the last 30 seconds"
    static var description = IntentDescription("Marks the last 30 seconds of dashcam footage to save.")
    static var openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let e = Engine.shared; e.hub.start(); e.saver.saveLast(30, side: .front); e.door.tab = 3
        return .result(dialog: "Marked. It saves once the camera finishes this minute.")
    }
}
struct SaveEventsIntent: AppIntent {
    static var title: LocalizedStringResource = "Save new dashcam events"
    static var description = IntentDescription("Saves every new emergency and parking clip to your iPhone.")
    static var openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let e = Engine.shared; e.hub.start()
        for _ in 0..<40 where e.hub.link != .ready || e.hub.loading { try? await Task.sleep(nanoseconds: 300_000_000) }
        guard e.hub.link == .ready else { return .result(dialog: "The camera isn't in reach.") }
        let n = e.hub.events.filter { e.hub.isNew($0) && !e.saver.saved($0) }
        n.reversed().forEach { e.saver.save($0, title: $0.title); e.hub.markSeen($0) }
        e.door.tab = 3
        return .result(dialog: n.isEmpty ? "No new events." : "Saving \(n.count) new events.")
    }
}
struct OpenLiveIntent: AppIntent {
    static var title: LocalizedStringResource = "Open the live view"
    static var openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult { Engine.shared.door.tab = 2; return .result() }
}
struct BackUpIntent: AppIntent {
    static var title: LocalizedStringResource = "Back up dashcam clips"
    static var description = IntentDescription("Copies saved clips to your NAS.")
    static var openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let b = Engine.shared.backup, n = b.waiting.count
        guard b.details.ready else { return .result(dialog: "Set up your NAS in the app first.") }
        b.run(byHand: true); return .result(dialog: n == 0 ? "Everything is already backed up." : "Backing up \(n) clips.")
    }
}
struct DashShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SaveLastIntent(), phrases: ["Save the last 30 seconds in \(.applicationName)", "\(.applicationName) save that"], shortTitle: "Save last 30 seconds", systemImageName: "bookmark.fill")
        AppShortcut(intent: SaveEventsIntent(), phrases: ["Save new events in \(.applicationName)"], shortTitle: "Save new events", systemImageName: "exclamationmark.triangle")
        AppShortcut(intent: OpenLiveIntent(), phrases: ["Open live view in \(.applicationName)"], shortTitle: "Live view", systemImageName: "dot.radiowaves.left.and.right")
        AppShortcut(intent: BackUpIntent(), phrases: ["Back up \(.applicationName)"], shortTitle: "Back up clips", systemImageName: "externaldrive")
    }
}
