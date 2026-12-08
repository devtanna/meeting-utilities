import AppKit
import Combine
import MeetingCore
import SwiftUI

/// A dark pop-up in the middle of the screen one minute before a meeting starts, with Join, Open notes and Dismiss.
/// One timer for the next pop-up; re-planned on calendar and settings changes, wake, and clock/time-zone changes.
/// The panel never takes keyboard focus, so typing in another app is not interrupted.
@MainActor
final class MeetingAlertController {
    private unowned let services: AppServices
    private let model = MeetingAlertModel()
    private var panel: NSPanel?
    private var timer: Timer?
    private var shown = Set<String>()
    private var cancellables = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []

    init(services: AppServices) {
        self.services = services
    }

    private var settings: AppSettings { services.settings }
    private var calendar: CalendarEngine { services.calendar }

    func start() {
        settings.objectWillChange.debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] in self?.replan() }.store(in: &cancellables)
        calendar.objectWillChange.debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] in self?.replan() }.store(in: &cancellables)
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.replan() }
            })
        }
        for name in [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.replan() }
            })
        }
        replan()
    }

    /// Same meetings the agenda, reminders and sounds use.
    private var meetingItems: [AgendaItem] {
        AgendaBuilder.applyFilters(calendar.plannerItems, filters: settings.filters)
    }

    func replan() {
        timer?.invalidate()
        timer = nil
        let now = Date()
        let items = meetingItems
        refreshShown(items, now: now)
        guard settings.meetingPopupEnabled else { return }
        if !MeetingAlertPlanner.due(items, now: now, alreadyShown: shown).isEmpty {
            fire()
            return
        }
        // Next pop-up, or the moment a shown one has ended and should go away.
        let ends = model.items.map(\.event.end).filter { $0 > now }
        guard let next = [MeetingAlertPlanner.nextFire(items, now: now, alreadyShown: shown), ends.min()].compactMap({ $0 }).min() else { return }
        timer = Timer.scheduledTimer(withTimeInterval: max(0.05, next.timeIntervalSinceNow), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.replan() }
        }
        timer?.tolerance = 0.5
    }

    /// Keeps shown cards in step with the calendar: moved, cancelled, declined, dismissed or ended meetings go away.
    private func refreshShown(_ items: [AgendaItem], now: Date) {
        guard !model.items.isEmpty else { return }
        guard settings.meetingPopupEnabled else { return close() }
        let current = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let kept = model.items.compactMap { old -> AgendaItem? in
            guard let new = current[old.id], MeetingAlertPlanner.eligible(new), new.event.start == old.event.start, new.event.end > now else { return nil }
            return new
        }
        if kept != model.items { set(kept) }
    }

    private func fire() {
        let now = Date()
        let due = MeetingAlertPlanner.due(meetingItems, now: now, alreadyShown: shown)
        for item in due { shown.insert(MeetingAlertPlanner.key(item)) }
        if shown.count > 500 { shown = Set(due.map(MeetingAlertPlanner.key)) }
        // Not for a meeting that is already being transcribed (joined early).
        let capturing = services.coordinator.active?.occurrenceID
        let fresh = due.filter { item in
            !model.items.contains { $0.id == item.id } && (capturing == nil || calendar.occurrenceID(for: item) != capturing)
        }
        if !fresh.isEmpty { set(Array((model.items + fresh).suffix(3))) }
        replan()
    }

    // MARK: Actions

    private func join(_ item: AgendaItem) {
        remove(item)
        Task { _ = await services.coordinator.join(item, source: .notification) }
    }

    private func openNotes(_ item: AgendaItem) {
        remove(item)
        services.windows.openNotebook(for: item)
    }

    private func remove(_ item: AgendaItem) {
        set(model.items.filter { $0.id != item.id })
    }

    // MARK: Panel

    private func set(_ items: [AgendaItem]) {
        model.items = items
        if items.isEmpty { return close() }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        layout(panel)
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.18; panel.animator().alphaValue = 1 }
        }
    }

    private func close() {
        model.items = []
        guard let panel, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; panel.animator().alphaValue = 0 }, completionHandler: {
            MainActor.assumeIsolated { if self.model.items.isEmpty { panel.orderOut(nil) } }
        })
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false               // the card draws its own
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = true
        // Shown on every Space and over full-screen apps: it is a heads-up, so it should be seen.
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.setAccessibilityLabel("Upcoming meeting")
        p.contentView = NSHostingView(rootView: MeetingAlertStack(model: model, timeFormat: { [weak self] in self?.settings.timeFormat ?? .system },
                                                                  onJoin: { [weak self] in self?.join($0) },
                                                                  onNotes: { [weak self] in self?.openNotes($0) },
                                                                  onDismiss: { [weak self] in self?.remove($0) }))
        return p
    }

    /// Centred on the screen with the pointer (where the person is looking), falling back to the main screen.
    private func layout(_ panel: NSPanel) {
        guard let host = panel.contentView else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let vf = screen?.visibleFrame else { return }
        let origin = NSPoint(x: (vf.midX - size.width / 2).rounded(), y: (vf.midY - size.height / 2).rounded())
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }
}

@MainActor
final class MeetingAlertModel: ObservableObject {
    @Published var items: [AgendaItem] = []
}

struct MeetingAlertStack: View {
    @ObservedObject var model: MeetingAlertModel
    var timeFormat: () -> TimeFormatPreference
    var onJoin: (AgendaItem) -> Void
    var onNotes: (AgendaItem) -> Void
    var onDismiss: (AgendaItem) -> Void

    var body: some View {
        VStack(spacing: 12) {
            ForEach(model.items) { item in
                MeetingAlertCard(item: item, timeFormat: timeFormat(), onJoin: { onJoin(item) }, onNotes: { onNotes(item) }, onDismiss: { onDismiss(item) })
            }
        }
        .padding(30)   // room for the shadow
        .fixedSize()
    }
}

struct MeetingAlertCard: View {
    var item: AgendaItem
    var timeFormat: TimeFormatPreference
    var onJoin: () -> Void
    var onNotes: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Circle().fill(calendarColor).frame(width: 7, height: 7)
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(countdown(ctx.date)).monospacedDigit()
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
                Spacer(minLength: 12)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(width: 22, height: 22)
                        .background(.white.opacity(0.08), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Close")
                .accessibilityLabel("Close")
            }
            Text(item.event.title.isEmpty ? "Untitled meeting" : item.event.title)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 14)
            Text(subtitle)
                .font(.system(size: 12.5))
                .foregroundStyle(.white.opacity(0.45))
                .lineLimit(1)
                .padding(.top, 4)
            HStack(spacing: 8) {
                AlertButton(title: "Dismiss", style: .quiet, action: onDismiss)
                AlertButton(title: "Open notes", style: .quiet, action: onNotes)
                if item.primaryLink != nil {
                    AlertButton(title: "Join", style: .primary, action: onJoin)
                }
            }
            .padding(.top, 20)
        }
        .padding(20)
        .frame(width: 380, alignment: .leading)
        .background(Color(white: 0.04), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.1)))
        .shadow(color: .black.opacity(0.45), radius: 24, y: 10)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }

    private var calendarColor: Color {
        let c = item.event.calendarColor
        return Color(red: c.red, green: c.green, blue: c.blue)
    }

    private func countdown(_ now: Date) -> String {
        let s = Int(item.event.start.timeIntervalSince(now).rounded(.up))
        if s > 59 { return "Starts in 1 min" }
        if s > 0 { return "Starts in \(s)s" }
        let m = -s / 60
        return m < 1 ? "Starting now" : "Started \(m) min ago"
    }

    private var subtitle: String {
        let f = DateFormatter()
        switch timeFormat {
        case .system: f.timeStyle = .short; f.dateStyle = .none
        case .twelveHour: f.dateFormat = "h:mm a"
        case .twentyFourHour: f.dateFormat = "HH:mm"
        }
        let time = "\(f.string(from: item.event.start)) – \(f.string(from: item.event.end))"
        return item.primaryLink.map { "\(time)  ·  \($0.provider.displayName)" } ?? time
    }
}

private struct AlertButton: View {
    enum Style { case quiet, primary }
    var title: String
    var style: Style
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: style == .primary ? .semibold : .medium))
                .foregroundStyle(style == .primary ? Color.black : Color.white.opacity(0.9))
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }

    private var background: Color {
        switch style {
        case .primary: hover ? Color(white: 0.86) : .white
        case .quiet: .white.opacity(hover ? 0.14 : 0.08)
        }
    }
}
