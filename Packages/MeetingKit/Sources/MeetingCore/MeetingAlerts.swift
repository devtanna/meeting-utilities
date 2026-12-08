import Foundation

/// Timing for the on-screen pop-up shown shortly before a meeting starts. One next-fire instant at a time; no polling.
public enum MeetingAlertPlanner {
    /// Seconds before start that the pop-up appears.
    public static let lead: TimeInterval = 60

    /// Stable per occurrence + start, so a moved meeting pops up again but the same one never twice.
    public static func key(_ item: AgendaItem) -> String {
        "\(item.event.id)|\(Int(item.event.start.timeIntervalSince1970))"
    }

    /// Meetings that may pop up at all: timed, not cancelled, not declined, not dismissed.
    public static func eligible(_ item: AgendaItem) -> Bool {
        let e = item.event
        return !e.isAllDay && !e.isCancelled && e.rsvp != .declined && !item.isDismissed
    }

    /// Meetings whose pop-up is due now: inside the lead window and not started yet. A Mac that wakes or launches
    /// within that minute still gets the pop-up; once the meeting has started it is never shown late.
    public static func due(_ items: [AgendaItem], now: Date, alreadyShown: Set<String>) -> [AgendaItem] {
        AgendaBuilder.sort(items.filter { i in
            eligible(i) && !alreadyShown.contains(key(i)) && i.event.start.addingTimeInterval(-lead) <= now && now < i.event.start
        })
    }

    /// The next instant a pop-up becomes due, strictly after `now`.
    public static func nextFire(_ items: [AgendaItem], now: Date, alreadyShown: Set<String>) -> Date? {
        items.lazy.filter { eligible($0) && !alreadyShown.contains(key($0)) }
            .map { $0.event.start.addingTimeInterval(-lead) }
            .filter { $0 > now }
            .min()
    }
}
