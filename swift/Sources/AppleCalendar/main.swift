import AppleToolsStyle
import AppleToolsVersion
import ArgumentParser
import CalendarSyncLibrary
import EventKit
import Foundation
import TCCResponsibility

let store = EKEventStore()

// MARK: - Access

private let settingsPath = AccessPrompt.settings("Calendars")

/// Takes ownership of this process's TCC identity, unless Calendar already
/// works.
///
/// Without this, macOS attributes the request to whichever terminal launched
/// us, so the grant lands on the terminal app rather than this binary and the
/// tool is denied under any terminal that has not itself been granted. Re-
/// executing disclaimed keys the grant here instead. It also sidesteps the
/// "Add Only" trap: writeOnly is a state of the *terminal's* grant, and this
/// binary's own grant starts fresh at notDetermined, so macOS will prompt.
///
/// Skipped when access already works, so an existing grant is untouched. Does
/// not return when it re-executes.
func claimOwnTCCIdentity() {
    let status = EKEventStore.authorizationStatus(for: .event)
    TCCResponsibility.claimOwnIdentity(
        unless: status == .fullAccess || status == .authorized)
}

/// Returns when Calendar can be read, and exits 77 when it cannot. Called at the
/// top of each command rather than at startup, so `--help` works without a TCC
/// grant. `explicit` is `request-access`; see `AccessPrompt`.
func requireCalendarAccess(explicit: Bool = false) throws {
    claimOwnTCCIdentity()

    // macOS only shows a prompt when the status is notDetermined. Once it is
    // anything else — including writeOnly ("Add Only"), which cannot read
    // events — requestFullAccessToEvents returns false without any dialog, so
    // report what is actually wrong instead of asking for a grant that will
    // never be offered.
    let status = EKEventStore.authorizationStatus(for: .event)
    switch status {
    case .fullAccess, .authorized:
        return
    case .writeOnly:
        AccessPrompt.stop(
            """
            calendar access is set to "Add Only", which cannot read events.
            macOS will not prompt to upgrade this, so set it to "Full Access" in:
            \(settingsPath)
            """)
    case .denied:
        AccessPrompt.stop(
            """
            calendar access was denied. macOS will not prompt again, so re-enable it in:
            \(settingsPath)
            """)
    case .restricted:
        AccessPrompt.stop(
            "calendar access is restricted by a device policy or parental controls.")
    case .notDetermined:
        break  // fall through and ask, if a person is there
    @unknown default:
        break
    }

    AccessPrompt.require("Calendars", explicit: explicit) {
        store.requestFullAccessToEvents(completion: $0)
    }
}

// MARK: - Date parsing

/// A date argument accepting natural language ("tomorrow 9am", "next friday")
/// as well as ISO-ish forms ("2026-07-27", "2026-07-27 14:30").
struct DateArg: ExpressibleByArgument {
    let date: Date

    /// 🛑 **A bare time is a date too, and it means TODAY.** NSDataDetector reads
    /// "20:30" as 20:30 this evening, so `edit <series> --series --end "20:30"`
    /// silently moved a series anchored in 2023 to today. Nothing errored.
    ///
    /// So the time is kept alongside the resolved date, and `edit` re-hangs it
    /// on the event's own day rather than on today. `add` does not: a new event
    /// has no day to hang it on, and today is the right reading there.
    let timeOfDay: DateComponents?

    init?(argument: String) {
        guard let parsed = DateArg.parse(argument) else { return nil }
        self.date = parsed
        self.timeOfDay = DateArg.timeOnly(argument)
    }

    /// The hour and minute, when the argument named a time and no date at all.
    /// Deliberately an explicit format list rather than NSDataDetector: the
    /// question here is "did the caller omit the date", and a lenient parser
    /// cannot answer it.
    static func timeOnly(_ string: String) -> DateComponents? {
        let trimmed = string.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let formats = ["HH:mm", "H:mm", "h:mma", "h:mm a", "ha", "h a", "hh:mma", "hh:mm a"]
        for format in formats {
            let formatter = DateFormatter()
            formatter.dateFormat = format
            formatter.locale = Locale(identifier: "en_US_POSIX")
            guard let date = formatter.date(from: trimmed) else { continue }
            // The formatter anchors a time-only parse to 1 Jan 2000, which is
            // exactly why only the hour and minute are kept.
            return Foundation.Calendar.current.dateComponents([.hour, .minute], from: date)
        }
        return nil
    }

    /// True when the argument named a clock time at all — a bare time, or a
    /// date with an hour on it.
    ///
    /// 🛑 **Midnight reads as "no time given".** A date alone parses to 00:00
    /// and nothing afterwards can tell `2026-09-25` from `2026-09-25 00:00`.
    /// So an event that really starts at midnight needs an explicit `--timed`.
    var hasClockTime: Bool {
        if timeOfDay != nil { return true }
        let parts = Foundation.Calendar.current.dateComponents(
            [.hour, .minute, .second], from: date)
        return (parts.hour ?? 0) != 0 || (parts.minute ?? 0) != 0 || (parts.second ?? 0) != 0
    }

    /// The same clock time, moved onto `day`. Used by `edit` so a bare `--start`
    /// or `--end` changes the time of the event in front of the caller rather
    /// than moving it to today.
    func on(_ day: Date) -> Date {
        guard let timeOfDay, let hour = timeOfDay.hour, let minute = timeOfDay.minute
        else { return date }
        let calendar = Foundation.Calendar.current
        var parts = calendar.dateComponents([.year, .month, .day], from: day)
        parts.hour = hour
        parts.minute = minute
        parts.second = 0
        return calendar.date(from: parts) ?? date
    }

    static func parse(_ string: String) -> Date? {
        let trimmed = string.trimmingCharacters(in: .whitespaces)

        // Explicit formats first — NSDataDetector is lenient in ways that surprise.
        let explicit = ["yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd"]
        for format in explicit {
            let formatter = DateFormatter()
            formatter.dateFormat = format
            formatter.locale = Locale(identifier: "en_US_POSIX")
            if let date = formatter.date(from: trimmed) { return date }
        }

        guard let detector = try? NSDataDetector(
            types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let matches = detector.matches(in: trimmed, options: .anchored, range: range)
        return matches.first?.date
    }
}

private let iso8601: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = .current
    return formatter
}()

private let humanFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "EEE MMM d, h:mm a"
    return formatter
}()

private let humanDayFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "EEE MMM d"
    return formatter
}()

// MARK: - Output

struct CalendarInfo: Encodable {
    let title: String
    let identifier: String
    let allowsModification: Bool
    let source: String
    /// The backend behind this calendar: exchange, calDAV, local, subscribed,
    /// birthdays. Behaviour genuinely differs between them — recurrence spans,
    /// what the server rewrites, whether invitations are sent — so anything
    /// testing or reporting on a calendar needs to know which one it is.
    let type: String
    /// Which `--availability` values this calendar can carry. A value outside
    /// the set is dropped on save while the save still reports success, so this
    /// is what a refusal names.
    let availabilities: [String]
}

/// The map pin behind a location string.
///
/// `EKEvent.location` is plain text. The coordinate lives on a separate
/// `EKStructuredLocation`, and only that coordinate gives a client a map pin or
/// a travel-time alert. Reporting it is the only way to tell a geocoded
/// location from a typed one — they read identically through `location`.
struct GeoInfo: Encodable {
    let title: String?
    let latitude: Double?
    let longitude: Double?
    /// Metres. Non-zero on a location saved as a geofence.
    let radius: Double?
    /// True when a coordinate is present, so a reader never has to infer it
    /// from two nullable numbers.
    let hasCoordinate: Bool

    enum CodingKeys: String, CodingKey {
        case title, latitude, longitude, radius
        case hasCoordinate = "has_coordinate"
    }

    init?(_ event: EKEvent) {
        guard let structured = event.structuredLocation else { return nil }
        let coordinate = structured.geoLocation
        title = structured.title
        latitude = coordinate?.coordinate.latitude
        longitude = coordinate?.coordinate.longitude
        radius = structured.radius == 0 ? nil : structured.radius
        hasCoordinate = coordinate != nil
    }
}

struct EventInfo: Encodable {
    let id: String
    let title: String
    let calendar: String
    let start: String
    let end: String
    let allDay: Bool
    let location: String?
    /// Present only when the event carries a structured location. `location`
    /// alone cannot say whether a client has a pin to drop.
    let geo: GeoInfo?
    let notes: String?
    let url: String?
    /// How the event marks the user's time: busy, free, tentative or
    /// unavailable. Absent when the calendar carries no availability at all,
    /// which EventKit reports as `.notSupported`.
    let availability: String?
    let recurring: Bool
    /// Only set for recurring events: the value to pass back as --occurrence so
    /// show/edit/delete act on this instance rather than the series master.
    let occurrence: String?
    /// How the series repeats. `recurring: true` never said *how*.
    let recurrence: RecurrenceInfo?
    /// ⚠️ Objects, not bare names, since 26.812.0 — each carries `email`,
    /// `status`, `role`, `organizer` and `is_me`. Reading `.attendees[]` as a
    /// string used to work and no longer does; read `.attendees[].name`.
    let attendees: [AttendeeInfo]?
    let organizer: AttendeeInfo?
    /// The current user's own response, when they are an invitee.
    let myStatus: String?
    /// Whether the write reached the server.
    ///
    /// 🛑 Set by `add` and `edit` only, and absent everywhere else. EventKit
    /// saving is local and the push to the server happens afterwards, so a
    /// populated event record is not evidence the server took it. Measured
    /// 2026-08-18: `add` returned this whole structure, exit 0, for a write
    /// Google CalDAV refused with HTTP 403.
    ///
    /// `events --json` deliberately does NOT carry it — the answer costs a
    /// SQLite lookup per event, and the question only matters right after a
    /// write. Ask `sync-status` for one event, or `unsynced` for all of them.
    let sync: SyncStore.Status?

    enum CodingKeys: String, CodingKey {
        case id, title, calendar, start, end, allDay, location, geo, notes, url
        case availability
        case recurring, occurrence, recurrence, attendees, organizer, sync
        case myStatus = "my_status"
    }
}

private func info(_ event: EKEvent, sync: SyncStore.Status? = nil) -> EventInfo {
    EventInfo(
        id: event.eventIdentifier ?? "",
        title: event.title ?? "<untitled>",
        calendar: event.calendar?.title ?? "<unknown>",
        start: event.startDate.map { iso8601.string(from: $0) } ?? "",
        end: event.endDate.map { iso8601.string(from: $0) } ?? "",
        allDay: event.isAllDay,
        location: event.location,
        geo: GeoInfo(event),
        notes: event.notes,
        url: event.url?.absoluteString,
        availability: Availability(reading: event.availability)?.rawValue,
        recurring: event.hasRecurrenceRules,
        occurrence: event.hasRecurrenceRules
            ? event.startDate.map { iso8601.string(from: $0) }
            : nil,
        recurrence: RecurrenceInfo(event.recurrenceRules?.first),
        attendees: Attendees.list(event),
        organizer: Attendees.organizer(event),
        myStatus: Attendees.myStatus(event),
        sync: sync
    )
}

func printJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(value),
          let string = String(data: data, encoding: .utf8) else {
        print("error: failed to encode JSON")
        exit(1)
    }
    print(string)
}

private func describe(_ event: EKEvent) -> String {
    let title = event.title ?? "<untitled>"
    let calendarName = event.calendar?.title ?? "<unknown>"

    let when: String
    if event.isAllDay {
        when = event.startDate.map { humanDayFormatter.string(from: $0) + " (all day)" } ?? "?"
    } else if let start = event.startDate, let end = event.endDate {
        let endFormatter = DateFormatter()
        endFormatter.dateFormat = "h:mm a"
        when = "\(humanFormatter.string(from: start))–\(endFormatter.string(from: end))"
    } else {
        when = "?"
    }

    let location = event.location.map { " @ \($0)" } ?? ""
    return "\(Style.time(when))  \(Style.title(title))\(Style.dim(location))  "
        + Style.dim("[\(calendarName)]")
}

// MARK: - Shell completion

/// Completion source for --calendar. Returns nothing rather than prompting when
/// access is missing, so pressing TAB can never pop a permission dialog.
func calendarNameCompletion(_ arguments: [String]) -> [String] {
    switch EKEventStore.authorizationStatus(for: .event) {
    case .fullAccess, .authorized:
        // ':' separates the value from its description in zsh completion lists.
        return store.calendars(for: .event)
            .map { $0.title.replacingOccurrences(of: ":", with: "\\:") }
    default:
        return []
    }
}

func writableCalendarNameCompletion(_ arguments: [String]) -> [String] {
    switch EKEventStore.authorizationStatus(for: .event) {
    case .fullAccess, .authorized:
        return store.calendars(for: .event)
            .filter { $0.allowsContentModifications }
            .map { $0.title.replacingOccurrences(of: ":", with: "\\:") }
    default:
        return []
    }
}

// MARK: - Calendar lookup

func calendars(named names: [String]) throws -> [EKCalendar] {
    let all = store.calendars(for: .event)
    guard !names.isEmpty else { return all }

    // Titles are not unique — a subscribed "Birthdays" and a writable one can
    // coexist. Return every match rather than the first, so a read of that name
    // covers both instead of silently showing half the events.
    return try names.flatMap { name -> [EKCalendar] in
        let matches = all.filter { $0.title.lowercased() == name.lowercased() }
        guard !matches.isEmpty else {
            throw ValidationError(
                "no calendar named '\(name)'. Available: \(all.map { $0.title }.joined(separator: ", "))")
        }
        return matches
    }
}

private func writableCalendar(named name: String?) throws -> EKCalendar {
    if let name {
        // Calendar titles are not unique. A subscribed read-only "Birthdays"
        // can sit alongside a writable one of the same name, and taking the
        // first match rejected the write as read-only even though `calendars
        // --writable` had just offered that name. Prefer a match that actually
        // accepts writes.
        let matches = store.calendars(for: .event)
            .filter { $0.title.lowercased() == name.lowercased() }
        guard !matches.isEmpty else {
            _ = try calendars(named: [name])  // reuse its "no calendar named" error
            throw ValidationError("no calendar named '\(name)'")
        }
        guard let writable = matches.first(where: { $0.allowsContentModifications }) else {
            throw ValidationError("calendar '\(matches[0].title)' is read-only")
        }
        return writable
    }
    guard let fallback = store.defaultCalendarForNewEvents else {
        throw ValidationError("no default calendar; pass --calendar")
    }
    return fallback
}

/// Look up an event by identifier.
///
/// For a recurring event, `EKEventStore.event(withIdentifier:)` returns the
/// *series master* — the first occurrence, which can be years before the one
/// the caller actually saw in `events`. Passing `occurrence` resolves the
/// specific instance instead by scanning the day it falls on.
func event(withId id: String, occurrence: Date? = nil) throws -> EKEvent {
    guard let master = store.event(withIdentifier: id) else {
        throw ValidationError("no event with id '\(id)'")
    }

    guard let occurrence else { return master }

    guard master.hasRecurrenceRules else {
        // Harmless to pass --occurrence for a one-off; just don't go searching.
        return master
    }

    let calendar = Foundation.Calendar.current
    let dayStart = calendar.startOfDay(for: occurrence)
    guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
        throw ValidationError("could not build a search window around the occurrence date")
    }

    let predicate = store.predicateForEvents(
        withStart: dayStart, end: dayEnd,
        calendars: master.calendar.map { [$0] })

    // Compare base identifiers, not whole ones. Moving a single occurrence
    // *detaches* it, and a detached instance carries a "/RID=<seconds>" suffix
    // — so an exact match stops finding the very instance the caller just
    // moved, and `--occurrence <its new date>` fails with "no occurrence on
    // that day" for an event plainly visible in `events`.
    let base = id.components(separatedBy: "/RID=").first ?? id
    let instances = store.events(matching: predicate)
        .filter { ($0.eventIdentifier?.components(separatedBy: "/RID=").first ?? "") == base }

    guard !instances.isEmpty else {
        throw ValidationError(
            "no occurrence of '\(master.title ?? id)' on "
            + "\(humanDayFormatter.string(from: occurrence)). "
            + "Use `events --json` to list real occurrences.")
    }

    // A day can hold more than one instance; take the closest start.
    return instances.min {
        abs($0.startDate.timeIntervalSince(occurrence))
            < abs($1.startDate.timeIntervalSince(occurrence))
    } ?? master
}

/// Guard the write paths against silently editing the wrong instance.
private func resolveForWrite(
    id: String, occurrence: DateArg?, series: Bool, verb: String
) throws -> EKEvent {
    // 🛑 An identifier gains a "/RID=<seconds>" suffix once that occurrence has
    // been *detached* (any single-occurrence edit does it), and it then resolves
    // to the detached instance rather than the series master. A detached
    // instance carries no recurrence rule of its own, so `--series --repeat`
    // against one fails with "The repeat field cannot be changed" — while
    // reporting the event's title, so it reads as the right event refusing.
    // --series means the master, so ask for the master.
    if series, let base = id.components(separatedBy: "/RID=").first, base != id,
       let seriesMaster = try? event(withId: base) {
        return seriesMaster
    }

    let master = try event(withId: id)

    guard master.hasRecurrenceRules else { return master }

    if series {
        return master
    }

    guard let occurrence else {
        throw ValidationError(
            """
            '\(master.title ?? id)' is a recurring event, and this id refers to the \
            whole series (first occurrence \
            \(master.startDate.map { humanDayFormatter.string(from: $0) } ?? "unknown")).
            Pass --occurrence with the instance you mean — `events --json` reports it \
            as "occurrence" — or --series to \(verb) the series itself.
            """)
    }

    return try event(withId: id, occurrence: occurrence.date)
}

// MARK: - Commands

struct AppleCalendar: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "apple-calendar",
        abstract: "Read and write macOS Calendar events via EventKit",
        discussion: """
          Examples:
            apple-calendar status                         # permission state
            apple-calendar calendars --writable           # what accepts writes
            apple-calendar events --days 7 --json         # next week
            apple-calendar events --search "swim" --days 30
            apple-calendar add "Dentist" --start "tomorrow 2pm" --duration 45
            apple-calendar edit <id> --occurrence <occurrence> --start "3pm"
            apple-calendar unsynced                       # writes the server never took
            apple-calendar sync-errors                    # what Calendar recorded and hid
          """,
        version: appleToolsVersion,
        subcommands: [Calendars.self, Events.self, Show.self, Add.self, Edit.self,
                      Invitees.self, Invite.self, Delete.self,
                      SyncStatusCommand.self, SyncErrors.self, Unsynced.self,
                      Resync.self,
                      Status.self, RequestAccess.self],
        defaultSubcommand: Events.self
    )
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Report Calendar permission state without requesting it")

    @Flag(name: .long, help: "Output as JSON")
    var json = false

    func run() {
        // Re-exec too, so this reports the identity the other commands actually
        // use. Disclaiming never prompts on its own.
        claimOwnTCCIdentity()

        let status = EKEventStore.authorizationStatus(for: .event)
        let (name, usable, advice): (String, Bool, String?) = {
            switch status {
            case .fullAccess:    return ("fullAccess", true, nil)
            case .authorized:    return ("authorized", true, nil)
            case .writeOnly:     return ("writeOnly", false,
                "Set to \"Full Access\" in \(settingsPath); \"Add Only\" cannot read events.")
            case .denied:        return ("denied", false, "Re-enable in \(settingsPath).")
            case .restricted:    return ("restricted", false, "Blocked by device policy.")
            case .notDetermined: return ("notDetermined", false,
                AccessPrompt.howToAsk)
            @unknown default:    return ("unknown", false, nil)
            }
        }()

        if json {
            var payload: [String: Any] = ["status": name, "usable": usable]
            payload["advice"] = advice
            let data = try? JSONSerialization.data(
                withJSONObject: payload.compactMapValues { $0 },
                options: [.prettyPrinted, .sortedKeys])
            print(data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
        } else {
            print("Calendar access: \(name)\(usable ? "" : "  (cannot read events)")")
            if let advice { print(advice) }
        }
    }
}

struct RequestAccess: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Ask macOS for Calendar permission. Opens a window a person must answer")

    func run() throws {
        try requireCalendarAccess(explicit: true)
        print("Calendar access: granted")
    }
}

struct Calendars: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List available calendars")

    @Flag(name: .long, help: "Output as JSON")
    var json = false

    @Flag(name: .long, help: "Only calendars that can be written to")
    var writable = false

    func run() throws {
        try requireCalendarAccess()
        var all = store.calendars(for: .event)
        if writable {
            all = all.filter { $0.allowsContentModifications }
        }
        let sorted = all.sorted { $0.title.lowercased() < $1.title.lowercased() }

        if json {
            printJSON(sorted.map {
                CalendarInfo(
                    title: $0.title,
                    identifier: $0.calendarIdentifier,
                    allowsModification: $0.allowsContentModifications,
                    source: $0.source?.title ?? "<unknown>",
                    type: $0.source?.sourceType.label ?? "unknown",
                    availabilities: Availability.supported(by: $0).map(\.rawValue)
                )
            })
        } else {
            for calendar in sorted {
                let readonly = calendar.allowsContentModifications
                    ? "" : Style.warning(" (read-only)")
                print("\(Style.title(calendar.title))\(readonly)")
            }
        }
    }
}

/// Fetch events over a range of any length, in windows EventKit will honour.
///
/// 🛑 **`predicateForEvents` CLAMPS the end to exactly four years after the
/// start, and says nothing.** It does not error, does not warn, and returns a
/// result that looks complete. Measured on 26.819.0:
///
/// | asked | returned |
/// |---|---|
/// | 2022-01-01 → 2026-01-01 | 2022-01-01 → 2025-12-31 (full, exactly 4y) |
/// | 2021-12-31 → 2026-01-01 | 2021-12-31 → **2025-12-30** |
/// | 2021-06-01 → 2026-01-01 | 2021-06-01 → **2025-05-31** |
/// | 2008-01-01 → 2026-12-31 | 2008-01-05 → **2011-12-31** |
///
/// The last row is how this was found: an 18-year search for a wedding returned
/// 1,138 events, stopped in 2011, and read as "no such event exists".
///
/// ⚠️ **A caller cannot detect the clamp from the result.** An empty tail is
/// indistinguishable from a quiet stretch of calendar, which is exactly why this
/// pages rather than warns.
///
/// The window is four years minus a day, so no single query can sit on the
/// boundary whatever Apple does with leap years.
private func eventsSpanning(
    from start: Date, to end: Date, calendars: [EKCalendar]?, in store: EKEventStore
) -> (events: [EKEvent], windows: Int) {
    let cal = Foundation.Calendar.current
    var collected: [EKEvent] = []
    // 🛑 Windows overlap at their edges and a multi-day event is returned by
    // every window it touches, so the same occurrence arrives more than once.
    //
    // ⚠️ **`eventIdentifier` alone is NOT unique**, twice over. Every occurrence
    // of a recurring series shares it, so the start date is needed to separate
    // them. And one event visible through two calendars is returned once per
    // calendar with the SAME identifier and start — measured here on a shared
    // birthday that sits on both "Family" and "Steph's calendar".
    //
    // 🛑 The calendar therefore belongs in the key. Without it this dropped 6 of
    // 4,755 events on a range that needed no paging at all, which would have
    // made the fix worse than the bug it repairs.
    var seen = Set<String>()
    var windows = 0
    var cursor = start

    while cursor < end {
        let fourYears = cal.date(byAdding: .year, value: 4, to: cursor) ?? end
        let limit = cal.date(byAdding: .day, value: -1, to: fourYears) ?? end
        let stop = min(limit, end)
        windows += 1

        for event in store.events(matching: store.predicateForEvents(
            withStart: cursor, end: stop, calendars: calendars))
        {
            let key = (event.eventIdentifier ?? "-")
                + "|" + String(event.startDate?.timeIntervalSinceReferenceDate ?? 0)
                + "|" + (event.calendar?.calendarIdentifier ?? "-")
            if seen.insert(key).inserted { collected.append(event) }
        }

        guard stop > cursor else { break }   // never loop on a zero-width window
        cursor = stop
    }
    return (collected, windows)
}

struct Events: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List events in a date range (defaults to the next 7 days)",
        discussion: """
          Recurring events carry an "occurrence" field in --json. Pass it back as
          --occurrence to act on that instance rather than the series.

          Examples:
            apple-calendar events                          # next 7 days
            apple-calendar events --days 1 --json          # today
            apple-calendar events --from 2026-08-01 --to 2026-08-31
            apple-calendar events --calendar Family --search "piano"
          """)

    @Option(name: .long, help: "Start of range, e.g. 'today', '2026-07-27'")
    var from: DateArg?

    @Option(name: .long, help: "End of range (exclusive of --days)")
    var to: DateArg?

    @Option(name: .long, help: "Number of days from --from (default 7)")
    var days: Int?

    @Option(
        name: .long,
        help: "Limit to these calendars (repeatable)",
        completion: .custom(calendarNameCompletion))
    var calendar: [String] = []

    @Option(name: .long, help: "Only events whose title, location, or notes match")
    var search: String?

    @Flag(name: .long, help: "Output as JSON")
    var json = false

    func run() throws {
        try requireCalendarAccess()
        let start = from?.date ?? Foundation.Calendar.current.startOfDay(for: Date())

        let end: Date
        if let to {
            end = to.date
        } else {
            let span = days ?? 7
            guard let computed = Foundation.Calendar.current.date(
                byAdding: .day, value: span, to: start) else {
                throw ValidationError("could not compute end date from --days \(span)")
            }
            end = computed
        }

        guard end > start else {
            throw ValidationError("end of range must be after the start")
        }

        let targets = try calendars(named: calendar)
        let fetched = eventsSpanning(
            from: start, to: end,
            calendars: targets.isEmpty ? nil : targets, in: store)
        // Say so, the way `mail search` reports its scan depth. A multi-year
        // range is slower for a reason the caller should be able to see.
        if fetched.windows > 1 {
            FileHandle.standardError.write(Data(
                ("note: EventKit caps one fetch at 4 years; this range was read in "
                 + "\(fetched.windows) windows\n").utf8))
        }
        var found = fetched.events
        if let search {
            let needle = search.lowercased()
            found = found.filter { event in
                [event.title, event.location, event.notes]
                    .compactMap { $0?.lowercased() }
                    .contains { $0.contains(needle) }
            }
        }
        found.sort { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }

        if json {
            printJSON(found.map { info($0) })
        } else if found.isEmpty {
            print("No events found")
        } else {
            for event in found {
                print(describe(event))
            }
        }
    }
}

struct Show: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show a single event by id")

    @Argument(help: "Event identifier, from `events --json`")
    var id: String

    @Option(name: .long, help: "Which occurrence of a recurring event (its \"occurrence\" field)")
    var occurrence: DateArg?

    @Flag(name: .long, help: "Output as JSON")
    var json = false

    func run() throws {
        try requireCalendarAccess()
        let match = try event(withId: id, occurrence: occurrence?.date)

        // Reads can't do damage, so surface the ambiguity instead of refusing.
        if match.hasRecurrenceRules && occurrence == nil {
            FileHandle.standardError.write(Data("""
                note: this is a recurring series; showing its first occurrence. \
                Pass --occurrence to see a specific instance.

                """.utf8))
        }

        if json {
            printJSON(info(match))
        } else {
            print(describe(match))
            // Only when it is not the default, so an ordinary event stays one
            // line. An absent value means the calendar carries no availability.
            if let availability = Availability(reading: match.availability), availability != .busy {
                print("Shows as: \(availability.rawValue)")
            }
            if let list = Attendees.list(match) {
                print("Invitees:")
                for attendee in list { print(Attendees.describe(attendee)) }
            }
            if let notes = match.notes, !notes.isEmpty {
                print("\n\(notes)")
            }
        }
    }
}

/// A requested change to `EKEvent.url`.
///
/// `--url ""` clears the field, anything else sets it, and an absent flag means
/// the URL is not part of the request at all. The three states have to stay
/// distinct: a cleared URL and an untouched one look identical afterwards, so a
/// write confirmation that could not tell them apart would report either as
/// success.
enum URLChange {
    case set(URL)
    case clear

    /// `nil` when the flag was not passed. Throws on a string that is not a URL,
    /// rather than storing nothing and reporting success — `URL(string:)`
    /// returns nil for a bad value, and `add --url` used to drop it silently.
    static func parse(_ raw: String?) throws -> URLChange? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .clear }
        guard let url = URL(string: trimmed), url.scheme != nil else {
            throw ValidationError("""
                '\(raw)' is not a URL. Pass a full one with a scheme, such as \
                'https://example.com', or --url "" to clear the field.
                """)
        }
        return .set(url)
    }

    /// What `EKEvent.url` should hold afterwards. `.clear` really is `nil`, not
    /// an empty URL.
    var value: URL? {
        switch self {
        case .set(let url): return url
        case .clear: return nil
        }
    }
}

/// How an event marks the user's time — `EKEvent.availability`, the control
/// Calendar.app calls "Show As".
///
/// 🛑 **A calendar does not carry every value, and EventKit accepts one it does
/// not carry.** `EKCalendar.supportedEventAvailabilities` is a mask. Measured
/// 2026-09-02 on a Google calDAV calendar advertising `busy, free`: writing
/// `tentative` reported success and read back as `tentative` from the local
/// store. The account does not hold that state, so the value would look right
/// on this Mac and mean nothing anywhere else. So `add` and `edit` refuse a
/// value outside the mask.
///
/// Measured on this machine: calDAV carries `busy, free`; Exchange carries all
/// four; a birthday or subscribed calendar carries none.
enum Availability: String, ExpressibleByArgument, CaseIterable {
    case busy
    case free
    case tentative
    case unavailable

    /// `nil` for `.notSupported`, which is what a calendar carrying no
    /// availability reports. An absent key beats a value the store does not
    /// hold.
    init?(reading value: EKEventAvailability) {
        switch value {
        case .busy: self = .busy
        case .free: self = .free
        case .tentative: self = .tentative
        case .unavailable: self = .unavailable
        default: return nil
        }
    }

    var eventValue: EKEventAvailability {
        switch self {
        case .busy: return .busy
        case .free: return .free
        case .tentative: return .tentative
        case .unavailable: return .unavailable
        }
    }

    var mask: EKCalendarEventAvailabilityMask {
        switch self {
        case .busy: return .busy
        case .free: return .free
        case .tentative: return .tentative
        case .unavailable: return .unavailable
        }
    }

    static var flagHelp: String {
        "Show the time as " + allCases.map(\.rawValue).joined(separator: ", ")
            + ". Not every calendar carries every value."
    }

    /// What this calendar can carry, in flag order.
    static func supported(by calendar: EKCalendar?) -> [Availability] {
        guard let calendar else { return [] }
        let mask = calendar.supportedEventAvailabilities
        return allCases.filter { mask.contains($0.mask) }
    }

    /// Refuses a value the calendar cannot carry, naming the ones it can.
    ///
    /// Without this the save reports success and the event keeps the
    /// availability it already had, which reads as a lost write.
    static func check(_ wanted: Availability, on calendar: EKCalendar?) throws {
        let supported = supported(by: calendar)
        guard !supported.contains(wanted) else { return }
        let name = calendar?.title ?? "this calendar"
        guard !supported.isEmpty else {
            throw ValidationError("""
                '\(name)' carries no availability at all. EventKit would store \
                --availability \(wanted.rawValue) locally and report success, and no \
                other device would see it.
                """)
        }
        throw ValidationError("""
            '\(name)' does not carry --availability \(wanted.rawValue). It carries: \
            \(supported.map(\.rawValue).joined(separator: ", ")). EventKit stores an \
            unsupported value locally and reports success, so it would read back \
            correctly here and mean nothing on the account.
            """)
    }
}

struct Add: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Create an event",
        discussion: """
          Dates take natural language or YYYY-MM-DD [HH:MM]. Default length is
          1 hour. --calendar must match `calendars --writable`.

          Examples:
            apple-calendar add "Dentist" --start "tomorrow 2pm" --duration 45
            apple-calendar add "Standup" --start "2026-08-03 09:00" --end "09:15"
            apple-calendar add "Holiday" --start 2026-08-10 --all-day --calendar Family
          """)

    @Argument(parsing: .remaining, help: "Event title")
    var title: [String]

    @Option(
        name: .long,
        help: "Calendar to add to (defaults to your default calendar)",
        completion: .custom(writableCalendarNameCompletion))
    var calendar: String?

    @Option(name: .long, help: "Start time, e.g. 'tomorrow 9am'")
    var start: DateArg

    @Option(name: .long, help: "End time (default: 1 hour after start)")
    var end: DateArg?

    @Option(name: .long, help: "Duration in minutes (alternative to --end)")
    var duration: Int?

    @Flag(name: .long, help: "Create as an all-day event")
    var allDay = false

    @Option(name: .long, help: "Location text, written verbatim and never geocoded")
    var location: String?

    @OptionGroup var pin: PinnedLocationOptions

    @Option(name: .long, help: "Notes body")
    var notes: String?

    @Option(name: .long, help: "URL to attach, e.g. a meeting link")
    var url: String?

    @Option(name: .long, help: ArgumentHelp(Availability.flagHelp))
    var availability: Availability?

    @Option(
        name: .long,
        help: "Invite someone: 'a@b.com' or 'Name <a@b.com>'. Repeatable. Sends a real invitation.")
    var invitee: [String] = []

    @OptionGroup var recurrence: RecurrenceOptions

    @Flag(name: .long, help: "Output the created event as JSON")
    var json = false

    @OptionGroup var sync: SyncConfirmationOptions

    func validate() throws {
        try recurrence.validate()
        _ = try URLChange.parse(url)
    }

    func run() throws {
        try requireCalendarAccess()
        let name = title.joined(separator: " ")
        guard !name.isEmpty else {
            throw ValidationError("event title is required")
        }
        if end != nil && duration != nil {
            throw ValidationError("pass either --end or --duration, not both")
        }

        try pin.validate()
        // Geocode before creating anything, for the same reason the invitees
        // are parsed first: a failed lookup must leave nothing behind.
        let resolvedPin = try pin.resolve()

        // Parse and check the invitees before creating anything, so a typo
        // cannot leave a half-built event behind that then has to be cleaned up.
        let guests = try invitee.map { spec -> (name: String?, email: String) in
            guard let parsed = AttendeeAddress.parse(spec) else {
                throw ValidationError(
                    "'\(spec)' is not an address. Use 'a@b.com' or 'Name <a@b.com>'.")
            }
            return parsed
        }
        if !guests.isEmpty && !AttendeeAPI.isAvailable {
            throw ValidationError(AttendeeAPI.unavailableMessage)
        }

        let event = EKEvent(eventStore: store)
        event.title = name
        event.calendar = try writableCalendar(named: calendar)
        event.startDate = start.date
        event.isAllDay = allDay

        if let end {
            event.endDate = end.date
        } else if let duration {
            event.endDate = start.date.addingTimeInterval(TimeInterval(duration * 60))
        } else {
            event.endDate = start.date.addingTimeInterval(3600)
        }

        guard let endDate = event.endDate, endDate >= start.date else {
            throw ValidationError("end time must be at or after the start time")
        }

        event.location = location
        // Resolved before the save, so a failed lookup creates nothing.
        pin.apply(resolvedPin, to: event)
        event.notes = notes
        if let change = try URLChange.parse(url) {
            event.url = change.value
        }
        if let availability {
            // Checked before the save, not after: a value this calendar cannot
            // carry is dropped silently rather than refused.
            try Availability.check(availability, on: event.calendar)
            event.availability = availability.eventValue
        }

        if let rule = try recurrence.rule() {
            event.recurrenceRules = [rule]
            if let warning = recurrence.startDateWarning(start: start.date) {
                FileHandle.standardError.write(Data((warning + "\n").utf8))
            }
            // 🛑 An invitation to a series invites the person to every
            // occurrence, and the mail goes out on save like any other.
            if !guests.isEmpty {
                FileHandle.standardError.write(Data("""
                    note: \(guests.count) invitee\(guests.count == 1 ? "" : "s") on a recurring \
                    event — the invitation covers the whole series, not one occurrence.

                    """.utf8))
            }
        }

        for guest in guests {
            guard let attendee = AttendeeAPI.make(name: guest.name, email: guest.email) else {
                throw ValidationError(
                    "could not build an invitee for '\(guest.email)'. \(AttendeeAPI.unavailableMessage)")
            }
            AttendeeAPI.add(attendee, to: event)
        }

        // 🛑 Snapshot the Error table BEFORE the save. Anything already in it
        // belongs to another write, and reading one as this event's refusal is
        // how a healthy `add` reported failure on a calendar carrying one stale
        // row.
        let errorsBefore = SyncConfirmation.errorSnapshot()

        // .thisEvent on a brand-new event creates the series; there is no
        // earlier occurrence for a span to be relative to.
        try store.save(event, span: .thisEvent, commit: true)

        // 🛑 Confirm the SERVER took it, before printing anything that reads as
        // success. `store.save` returning is only a local write.
        let syncStatus = try SyncConfirmation.check(event: event, options: sync,
                                                    since: errorsBefore)

        // 🛑 **Report the STORE, not the object that was saved.** Waiting for the
        // server invalidates the saved event's recurrence rule: the daemon
        // replaces the rule object once the round trip lands, and the old one
        // stops resolving. The in-memory `EKEvent` then answers from a dead
        // reference and reports `FREQ=DAILY;INTERVAL=0` for every recurring
        // event, with `EKCADErrorDomain 1010 "Object not found. It may have been
        // deleted."` on stderr as the only hint.
        //
        // Measured on 26.818.1, which shipped it: `add --repeat monthly --on-the
        // "4th monday" --json` printed `{"frequency": "daily", "interval": 0}`
        // while a fresh read of the same event gave `{"frequency": "monthly",
        // "interval": 1, "on_the": "the 4th Monday"}`. The event was always
        // written correctly; only the answer was wrong.
        //
        // ⚠️ A non-recurring `add` was never affected, which is why this survived
        // — every field but the recurrence rule reads back fine.
        //
        // `edit` has re-read a fresh store since 26.812.x for exactly this class
        // of failure. `add` did not, because it had nothing to compare against.
        // It still has nothing to compare against; it just must not answer from
        // a stale object.
        let created = freshStore().event(withIdentifier: event.eventIdentifier ?? "") ?? event

        if json {
            printJSON(info(created, sync: syncStatus))
        } else {
            print("Created '\(name)' — \(describe(created))")
            if let pattern = RecurrenceInfo(created.recurrenceRules?.first) {
                print("Repeats: \(pattern.describe)")
            }
            // EventKit adds the organizer and a self-attendee of its own accord
            // on the first save of an event that has invitees, so report what
            // the event ended up with rather than what was asked for.
            if let list = Attendees.list(event) {
                print("Invitees:")
                for attendee in list { print(Attendees.describe(attendee)) }
                print(Style.warning("Invitations are sent by the server — this is not undoable."))
            }
        }

        // 🛑 AFTER printing. An unconfirmed write still has to hand the caller
        // the event, or there is no id to check with.
        try SyncConfirmation.finish(syncStatus)
    }
}

/// Which way `edit` moves an event across the all-day boundary.
///
/// 🛑 **`--start` alone cannot cross it.** EventKit keeps `isAllDay` and pins
/// the dates back to midnight and 23:59:59, so the save reports success, the
/// read-back reports a start mismatch, and nothing names the real cause.
enum DayMode: String, EnumerableFlag {
    case allDay
    case timed

    static func name(for value: DayMode) -> NameSpecification {
        switch value {
        case .allDay: return .customLong("all-day")
        case .timed: return .customLong("timed")
        }
    }

    static func help(for value: DayMode) -> ArgumentHelp? {
        switch value {
        case .allDay:
            return "Make this an all-day event, keeping the day it is on"
        case .timed:
            return "Make an all-day event a timed one. Needs --start with a time."
        }
    }
}

struct Edit: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Edit an existing event")

    @Argument(help: "Event identifier, from `events --json`")
    var id: String

    @Option(name: .long, help: "New title")
    var title: String?

    @Option(name: .long, help: """
        New start time. A bare time like '18:30' keeps the event's own day, \
        so with --series it moves the anchor occurrence's time and nothing else.
        """)
    var start: DateArg?

    @Option(name: .long, help: "New end time. A bare time like '20:30' keeps the event's own day.")
    var end: DateArg?

    /// Absent means "leave it as it is". `--start` with a clock time on an
    /// all-day event implies `--timed`, since it can mean nothing else.
    @Flag var dayMode: DayMode?

    @Option(name: .long, help: "New location text, written verbatim and never geocoded")
    var location: String?

    @OptionGroup var pin: PinnedLocationOptions

    @Option(name: .long, help: "New notes body (replaces existing notes)")
    var notes: String?

    @Option(name: .long, help: "New URL, or \"\" to clear it (a stale meeting link, say)")
    var url: String?

    @Option(name: .long, help: ArgumentHelp(Availability.flagHelp))
    var availability: Availability?

    @Option(name: .long, help: "Which occurrence to edit (its \"occurrence\" field from `events --json`)")
    var occurrence: DateArg?

    @Flag(name: .long, help: """
        Target the recurring series itself rather than one occurrence. \
        --start/--end here are measured against the SERIES ANCHOR — the first \
        occurrence, often years back — not against the next one you can see. \
        Pass a bare time to change the time and leave the anchor day alone.
        """)
    var series = false

    @Flag(name: .long, help: "Apply to this and all future occurrences of a recurring event")
    var future = false

    @OptionGroup var recurrence: RecurrenceOptions

    @Flag(
        name: .long,
        help: "Allow a --series change that returns moved occurrences to their original slots")
    var resetExceptions = false

    @Flag(
        name: .long,
        help: "Change an invitation you received anyway, which the server will likely undo")
    var force = false

    @Flag(name: .long, help: "Output the updated event as JSON")
    var json = false

    @OptionGroup var sync: SyncConfirmationOptions

    func validate() throws {
        try recurrence.validate()
        _ = try URLChange.parse(url)
    }

    func run() throws {
        try requireCalendarAccess()
        let urlChange = try URLChange.parse(url)

        // 🛑 A recurrence rule belongs to the series, never to one occurrence —
        // there is no such thing as "this Tuesday repeats weekly". Applying it
        // to a single instance would detach that instance and leave the series
        // unchanged, which looks like success and does nothing.
        if recurrence.wasSpecified && !series {
            throw ValidationError("""
                changing how an event repeats applies to the whole series, so it needs --series. \
                (--occurrence targets one instance, which cannot carry a recurrence rule of its own.)
                """)
        }

        let match = try resolveForWrite(
            id: id, occurrence: occurrence, series: series, verb: "edit")

        // 🛑 An invitation belongs to whoever organized it. A change here is
        // reverted or refused by the server, silently — the same failure
        // `invite` has always refused, which `edit` used to walk straight into.
        if !force, let refusal = Attendees.editRefusal(match) {
            throw ValidationError(refusal)
        }

        if series {
            try refuseIfSeriesWriteWouldResetExceptions(
                match, resetExceptions: resetExceptions, verb: "edit")
        }

        guard title != nil || start != nil || end != nil || location != nil || notes != nil
            || urlChange != nil || recurrence.wasSpecified || pin.wasSpecified
            || dayMode != nil || availability != nil else {
            throw ValidationError(
                "nothing to change; pass at least one of "
                + "--title/--start/--end/--all-day/--timed/--location/--at/--notes/--url/"
                + "--availability/--repeat")
        }

        if let availability {
            try Availability.check(availability, on: match.calendar)
        }

        // Geocode once, before the first save attempt, so the retry below
        // applies exactly the same change rather than asking Maps twice.
        let resolvedPin = try pin.resolve()

        // Built once for the same reason: the retry has to apply the identical
        // rule, and `apply` below is non-throwing.
        let resolvedRule = try recurrence.rule()

        // 🛑 A bare `--start`/`--end` time is re-hung on THIS event's own day.
        //
        // `--series` resolves to the series *master* — the first occurrence,
        // often years back — so its dates are the anchor a rule is measured
        // from. Passing an upcoming occurrence's date there moves the whole
        // series to that date. Passing a bare time is worse: it silently means
        // today. Measured in the field on a series anchored 2023-06-12, where
        // `--end "20:30"` would have moved the anchor forward three years.
        //
        // The date is redundant when only the time is changing, and it is the
        // part callers get wrong, so a bare time is taken as "same day, new
        // time" and the day it landed on is reported.
        let resolvedStart = start.map { $0.on(match.startDate ?? $0.date) }
        let resolvedEnd = end.map { $0.on(match.endDate ?? $0.date) }
        for (flag, arg, resolved) in [("--start", start, resolvedStart), ("--end", end, resolvedEnd)] {
            guard let arg, arg.timeOfDay != nil, let resolved else { continue }
            let note = "note: \(flag) named a time and no date, so it is read as "
                + "\(humanFormatter.string(from: resolved))"
                + (series ? ", the series anchor day." : ".")
            FileHandle.standardError.write(Data((note + "\n").utf8))
        }

        // 🛑 AN ALL-DAY EVENT CANNOT BE GIVEN A TIME BY --start ALONE, and the
        // failure names the wrong thing. EventKit keeps `isAllDay` and pins the
        // dates back to midnight and 23:59:59, so `save` reports success and
        // the read-back reports "start is 00:00, expected 18:30" — a symptom
        // that reads like a lost write. Measured 2026-08-31 on a real event.
        //
        // A --start carrying a clock time on an all-day event can only mean
        // "give it that time", so it converts, and says so. --all-day and
        // --timed state it outright.
        var targetAllDay = dayMode.map { $0 == .allDay }
        if targetAllDay == nil, match.isAllDay,
           start?.hasClockTime == true || end?.hasClockTime == true {
            targetAllDay = false
            FileHandle.standardError.write(Data((
                "note: this is an all-day event and --start named a time, "
                + "so it becomes a timed event. Pass --all-day to keep it all day.\n").utf8))
        }

        // An all-day event's start is midnight, so there is no clock time to
        // keep. Refused rather than turned into a midnight event nobody asked
        // for.
        if targetAllDay == false, match.isAllDay, start?.hasClockTime != true {
            throw ValidationError("""
                --timed needs a start time. This event is all day, so it carries no \
                clock time to keep. Pass --start '18:30', or a full date and time.
                """)
        }

        // ⚠️ An all-day event's end is 23:59:59, which is not an end time — it
        // is the end of the day. Carrying it over would make a 5-hour event out
        // of a 6:30 start. So a conversion with no --end takes `add`'s default.
        var effectiveEnd = resolvedEnd
        if targetAllDay == false, match.isAllDay, resolvedEnd == nil, let began = resolvedStart {
            effectiveEnd = began.addingTimeInterval(3600)
            FileHandle.standardError.write(Data((
                "note: no --end given, so the event is 1 hour long — the same "
                + "default `add` uses.\n").utf8))
        } else if resolvedEnd == nil, let began = resolvedStart,
                  let wasStart = match.startDate, let wasEnd = match.endDate {
            // 🛑 --start ALONE USED TO BE AN ERROR whenever it moved an event
            // later, because the old end stayed put and ended up before the new
            // start: "end time must be at or after the start time", for a
            // request that named no end at all. Moving an all-day event to the
            // next day failed every time.
            //
            // Moving an event keeps its length, which is what dragging one in
            // any calendar app does. The end is only reported when it moves.
            let length = wasEnd.timeIntervalSince(wasStart)
            let moved = began.addingTimeInterval(length)
            if abs(moved.timeIntervalSince(wasEnd)) >= 1 {
                effectiveEnd = moved
                let shown = match.isAllDay
                    ? humanDayFormatter.string(from: moved)
                    : humanFormatter.string(from: moved)
                FileHandle.standardError.write(Data((
                    "note: --start moved the event, so it keeps its length and now "
                    + "ends \(shown). Pass --end to set the end yourself.\n").utf8))
            }
        }

        // Applied to the retry target too, so both attempts are identical.
        func apply(to event: EKEvent, warn: Bool) {
            if let title { event.title = title }
            // 🛑 Before the dates, never after. EventKit snaps a date it is
            // handed while `isAllDay` is still true, so setting the flag second
            // discards the very time this conversion exists to set.
            if let targetAllDay { event.isAllDay = targetAllDay }
            if let resolvedStart { event.startDate = resolvedStart }
            if let effectiveEnd { event.endDate = effectiveEnd }
            if let location { event.location = location }
            pin.apply(resolvedPin, to: event)
            if let notes { event.notes = notes }
            if let urlChange { event.url = urlChange.value }
            if let availability { event.availability = availability.eventValue }

            guard recurrence.wasSpecified else { return }
            if let rule = resolvedRule {
                event.recurrenceRules = [rule]
                let effectiveStart = resolvedStart ?? event.startDate
                if warn, let effectiveStart,
                   let warning = recurrence.startDateWarning(start: effectiveStart) {
                    FileHandle.standardError.write(Data((warning + "\n").utf8))
                }
            } else {
                // --repeat none: collapse the series to a single event.
                event.recurrenceRules = nil
            }
        }
        // 🛑 Snapshot BEFORE the save. An edit is confirmed by what changed,
        // and `external_id` was already set by the create, so there is nothing
        // to compare against afterwards.
        let syncBaseline = SyncConfirmation.baseline(for: match)
        let errorsBefore = SyncConfirmation.errorSnapshot()

        apply(to: match, warn: true)

        if let startDate = match.startDate, let endDate = match.endDate, endDate < startDate {
            throw ValidationError("end time must be at or after the start time")
        }

        // 🛑 A recurrence-rule change MUST be saved with .futureEvents.
        // Saving a changed rule on the series master with .thisEvent silently
        // rewrites it to FREQ=DAILY;INTERVAL=1 — no error, and `save` reports
        // success. Measured: a monthly BYDAY=4MO series became daily, turning
        // 4 occurrences a year into 365. .futureEvents round-trips correctly.
        // Since a rule change already requires --series, the master is the
        // first occurrence and .futureEvents means exactly "the whole series".
        // 🛑 --series means the whole series, and that requires .futureEvents.
        // With .thisEvent it *detached the first occurrence*, applied the change
        // to that alone and left the series untouched — while reporting success.
        // Measured: `edit --series --location X` produced one detached instance
        // carrying X and five unchanged occurrences. Same root cause as the
        // recurrence-rule corruption above; --series is simply never .thisEvent.
        let span: EKSpan = (series || future || recurrence.wasSpecified)
            ? .futureEvents : .thisEvent
        if !simulatingLostWrite {
            try store.save(match, span: span, commit: true)
        }

        // 🛑 Everything below exists because `save` reporting success is not
        // evidence the change persisted. Reporting `match` here — the object we
        // just mutated — describes the *request*, so it can never fail. The
        // answer has to come from the store.
        let want = IntendedChange(
            start: resolvedStart, end: effectiveEnd, title: title,
            location: location, notes: notes, url: urlChange,
            availability: availability,
            recurs: recurrence.wasSpecified ? recurrence.isRecurring : nil,
            allDay: targetAllDay)
        let intendedStart = resolvedStart ?? match.startDate

        func readBack() -> EKEvent? {
            WriteConfirmation.locate(
                identifier: match.eventIdentifier ?? id, fallbackID: id,
                near: intendedStart, allowDetachedScan: occurrence != nil && !series,
                in: freshStore())
        }

        var persisted = readBack()
        var problems = WriteConfirmation.mismatches(persisted, want: want)

        // Observed intermittently on a recurring series: the first save takes
        // no effect at all and an identical retry works. Retrying is safe only
        // because nothing landed — a partial write re-resolves to a different
        // occurrence and is reported rather than retried.
        if !problems.isEmpty, !want.isEmpty {
            store.refreshSourcesIfNecessary()
            if let retry = try? resolveForWrite(
                id: id, occurrence: occurrence, series: series, verb: "edit") {
                apply(to: retry, warn: false)
                if simulatingLostWrite || (try? store.save(retry, span: span, commit: true)) != nil {
                    persisted = WriteConfirmation.locate(
                        identifier: retry.eventIdentifier ?? id, fallbackID: id,
                        near: intendedStart, allowDetachedScan: occurrence != nil && !series,
                        in: freshStore())
                    let after = WriteConfirmation.mismatches(persisted, want: want)
                    if after.isEmpty {
                        FileHandle.standardError.write(Data(
                            "note: the first save did not take and was retried.\n".utf8))
                    }
                    problems = after
                }
            }
        }

        guard problems.isEmpty, let saved = persisted else {
            throw ValidationError("""
                the save reported success but the store does not hold the change:
                  \(problems.joined(separator: "\n  "))
                Nothing here is reported as done unless it was read back.
                """)
        }

        // 🛑 The local read-back above proves the change is in EventKit. It
        // says nothing about the server, which is a separate failure with a
        // separate signal.
        let syncStatus = try SyncConfirmation.check(
            event: saved, options: sync, against: syncBaseline, since: errorsBefore)

        if json {
            printJSON(info(saved, sync: syncStatus))
        } else {
            print("Updated '\(saved.title ?? "<untitled>")' — \(describe(saved))")
            if let pattern = RecurrenceInfo(saved.recurrenceRules?.first) {
                print("Repeats: \(pattern.describe)")
            } else if recurrence.wasSpecified {
                print("Repeats: no longer repeats")
            }
        }

        try SyncConfirmation.finish(syncStatus)
    }
}

// MARK: - Confirming a write actually landed

/// What an `edit` asked for, so it can be checked against what the store holds.
struct IntendedChange {
    var start: Date?
    var end: Date?
    var title: String?
    var location: String?
    var notes: String?
    /// `.set` when a URL should be there afterwards, `.clear` when it should be
    /// gone, nil when the URL was not part of the request.
    var url: URLChange?
    /// What the event should show the time as afterwards, nil when availability
    /// was not part of the request.
    var availability: Availability?
    /// True when a recurrence rule should exist afterwards, false when it
    /// should not, nil when recurrence was not part of the request.
    var recurs: Bool?
    /// True when the event should be all-day afterwards, false when it should
    /// be timed, nil when neither was asked for.
    ///
    /// 🛑 Checked because EventKit refuses the conversion in silence. Without
    /// this the only sign is a start/end mismatch, which names the symptom.
    var allDay: Bool?

    var isEmpty: Bool {
        start == nil && end == nil && title == nil && location == nil && notes == nil
            && url == nil && availability == nil && recurs == nil && allDay == nil
    }
}

/// 🛑 **`EKEventStore.save` returning true does not mean the change persisted.**
/// Measured in the field: moving one occurrence of a monthly series returned
/// exit 0 and a JSON body describing the moved, detached occurrence, while a
/// re-read still showed the *original* date and an intact series. An identical
/// retry then worked. So the value a write command reports must come from the
/// store, never from the in-memory object it just mutated — that object always
/// reflects the request and is therefore always "successful".
///
/// Finding the event again is the fiddly part: moving an occurrence **detaches**
/// it, which mints a new identifier ending in `/RID=<seconds>`. So this looks up
/// by identifier first, then falls back to scanning the day around the intended
/// start for anything sharing the same base identifier.
enum WriteConfirmation {
    /// `allowDetachedScan` must be false for a whole-series write. A series edit
    /// that wrongly detached one occurrence leaves that instance carrying the
    /// change, so scanning the day would *find* it and report success for
    /// precisely the bug worth catching.
    static func locate(
        identifier: String, fallbackID: String, near date: Date?,
        allowDetachedScan: Bool, in store: EKEventStore
    ) -> EKEvent? {
        if let direct = store.event(withIdentifier: identifier) { return direct }
        if identifier != fallbackID, let direct = store.event(withIdentifier: fallbackID) {
            return direct
        }
        guard allowDetachedScan, let date else { return nil }

        let base = identifier.components(separatedBy: "/RID=").first ?? identifier
        let calendar = Foundation.Calendar.current
        let dayStart = calendar.startOfDay(for: date)
        guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return nil }
        return store.events(matching: store.predicateForEvents(
            withStart: dayStart, end: dayEnd, calendars: nil))
            .first { ($0.eventIdentifier?.components(separatedBy: "/RID=").first ?? "") == base }
    }

    /// Field-by-field, naming everything that did not take.
    static func mismatches(_ event: EKEvent?, want: IntendedChange) -> [String] {
        guard let event else { return ["the event could not be found after the save"] }
        var problems: [String] = []

        func compare(_ label: String, _ actual: Date?, _ expected: Date?) {
            guard let expected else { return }
            // ⚠️ An all-day event is checked to the DAY, not the second.
            // EventKit normalises the pair to midnight and 23:59:59 itself, so
            // an exact check would fail every correct conversion.
            let same: Bool
            if want.allDay == true, let actual {
                same = Foundation.Calendar.current.isDate(
                    actual, inSameDayAs: expected)
            } else {
                // Second granularity: stores round sub-second components.
                same = actual.map { abs($0.timeIntervalSince(expected)) < 1 } ?? false
            }
            guard same else {
                problems.append(
                    "\(label) is \(actual.map { iso8601.string(from: $0) } ?? "unset"), "
                    + "expected \(iso8601.string(from: expected))")
                return
            }
        }
        compare("start", event.startDate, want.start)
        compare("end", event.endDate, want.end)

        if let allDay = want.allDay, allDay != event.isAllDay {
            problems.append(
                allDay
                    ? "the event is still timed, but --all-day was asked for"
                    : "the event is still all-day, but a timed one was asked for")
        }

        func compareText(_ label: String, _ actual: String?, _ expected: String?) {
            guard let expected, (actual ?? "") != expected else { return }
            problems.append("\(label) is \(actual.map { "'\($0)'" } ?? "unset"), expected '\(expected)'")
        }
        compareText("title", event.title, want.title)
        compareText("location", event.location, want.location)
        compareText("notes", event.notes, want.notes)

        // A cleared URL has to be checked as "absent", not as "equal to an empty
        // string": EKEvent.url is a URL?, and the whole point of --url "" is to
        // reach nil rather than an empty URL.
        switch want.url {
        case .none:
            break
        case .some(.clear):
            if let actual = event.url {
                problems.append("url is '\(actual.absoluteString)', expected it to be cleared")
            }
        case .some(.set(let expected)):
            if event.url?.absoluteString != expected.absoluteString {
                problems.append(
                    "url is \(event.url.map { "'\($0.absoluteString)'" } ?? "unset"), "
                    + "expected '\(expected.absoluteString)'")
            }
        }

        if let wanted = want.availability {
            let actual = Availability(reading: event.availability)
            if actual != wanted {
                problems.append(
                    "availability is \(actual?.rawValue ?? "not supported"), "
                    + "expected \(wanted.rawValue)")
            }
        }

        if let recurs = want.recurs, recurs != event.hasRecurrenceRules {
            problems.append(
                recurs
                    ? "the event has no recurrence rule, but one was set"
                    : "the event still repeats, but recurrence was removed")
        }
        return problems
    }
}

/// Test seam: makes every `save` in `edit` a no-op, so the confirmation path
/// can be exercised deliberately.
///
/// The failure it stands in for is real but **intermittent** — a save that
/// reports success and changes nothing — and there is no way to provoke it on
/// demand. Without this the read-back logic would only ever be tested on the
/// happy path, which is exactly how it came to be missing. It can only turn a
/// silent no-op into a loud one, never the reverse.
private var simulatingLostWrite: Bool {
    ProcessInfo.processInfo.environment["APPLE_CALENDAR_SIMULATE_LOST_WRITE"] == "1"
}

/// A fresh store, so a write can be confirmed against what was persisted rather
/// than against the object we just mutated in memory.
private func freshStore() -> EKEventStore {
    let fresh = EKEventStore()
    let semaphore = DispatchSemaphore(value: 0)
    fresh.requestFullAccessToEvents { _, _ in semaphore.signal() }
    semaphore.wait()
    return fresh
}

struct InviteeChange: Encodable {
    let email: String
    let action: String
    let changed: Bool
    let confirmed: Bool?
}

/// Occurrences that have been moved or otherwise detached from `master`'s
/// series. Scans two years forward, which covers any series worth editing.
private func detachedInstances(of master: EKEvent) -> [EKEvent] {
    guard master.hasRecurrenceRules, let start = master.startDate else { return [] }
    let calendar = Foundation.Calendar.current
    guard let end = calendar.date(byAdding: .year, value: 2, to: start) else { return [] }

    let base = (master.eventIdentifier ?? "").components(separatedBy: "/RID=").first ?? ""
    guard !base.isEmpty else { return [] }

    let fresh = freshStore()
    return fresh.events(matching: fresh.predicateForEvents(
        withStart: start, end: end, calendars: master.calendar.map { [$0] }))
        .filter { instance in
            guard let identifier = instance.eventIdentifier else { return false }
            return identifier.hasPrefix(base) && identifier.contains("/RID=")
        }
        .sorted { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }
}

/// 🛑 **A `--series` write destroys every detached occurrence in the series.**
///
/// `--series` saves with `EKSpan.futureEvents`, and EventKit re-generates the
/// series from the rule — so an occurrence someone had moved is *reverted to
/// its original slot*, silently and with no error.
///
/// Measured: a monthly series with its November instance moved a week early to
/// clear a holiday. After `invite --series`, the November instance was back on
/// its original date and nothing was detached any more. The move was simply
/// gone, and the only sign was the date.
///
/// This is the worst-consequence bug in the whole surface — the exceptions are
/// deliberate human decisions ("move it off Thanksgiving week"), and reverting
/// them is invisible until someone fails to show up. So it refuses, names every
/// occurrence at risk, and makes the caller opt in.
private func refuseIfSeriesWriteWouldResetExceptions(
    _ master: EKEvent, resetExceptions: Bool, verb: String
) throws {
    guard !resetExceptions else { return }
    let detached = detachedInstances(of: master)
    guard !detached.isEmpty else { return }

    let lines = detached.map { instance -> String in
        "  \(instance.startDate.map { humanFormatter.string(from: $0) } ?? "?")"
    }
    let one = detached.count == 1
    let noun = one ? "occurrence that was" : "occurrences that were"
    let pronoun = one ? "it" : "them"
    let returns = one
        ? "this moved occurrence returns to its original slot"
        : "these moved occurrences return to their original slots"

    throw ValidationError("""
        '\(master.title ?? "this event")' has \(detached.count) \(noun) moved out of the series:
        \(lines.joined(separator: "\n"))
        A --series \(verb) rebuilds the series from its recurrence rule, which would move \
        \(pronoun) back and lose that change — silently, with no error.

        Either \(verb) each occurrence separately with --occurrence, or pass \
        --reset-exceptions to accept that \(returns).

        Note: per-occurrence detaches every occurrence you touch, so a series handled \
        that way ends up as all exceptions and every later --series operation lands here \
        again.
        """)
}

/// How long to wait before re-checking that an invitee change survived.
///
/// The reversion is a server round trip, so it lands seconds after the local
/// save. 12s caught it in testing; `APPLE_CALENDAR_INVITE_SETTLE=0` skips the
/// wait for tests and for callers who will verify themselves.
private var inviteSettleSeconds: TimeInterval {
    if let raw = ProcessInfo.processInfo.environment["APPLE_CALENDAR_INVITE_SETTLE"],
       let seconds = Double(raw) {
        return max(0, seconds)
    }
    return 12
}

/// Waits for the server round trip, then checks the change is still there.
private func settleAndRecheck(
    identifier: String, fallbackID: String, expecting changes: [InviteeChange],
    near date: Date?, allowDetachedScan: Bool
) -> (event: EKEvent?, changes: [InviteeChange], revertedAddresses: [String]?) {
    let wait = inviteSettleSeconds
    guard wait > 0, changes.contains(where: { $0.changed }) else {
        return (nil, changes, nil)
    }

    FileHandle.standardError.write(Data(
        "note: waiting \(Int(wait))s to confirm the server kept the change…\n".utf8))
    Thread.sleep(forTimeInterval: wait)

    guard let after = WriteConfirmation.locate(
        identifier: identifier, fallbackID: fallbackID, near: date,
        allowDetachedScan: allowDetachedScan, in: freshStore())
    else {
        return (nil, changes, ["the event could not be re-read"])
    }

    let present = after.attendees ?? []
    var reverted: [String] = []
    let rechecked = changes.map { change -> InviteeChange in
        guard change.changed else { return change }
        let here = present.contains { AttendeeAddress.matches($0, change.email) }
        let wanted = change.action == "add"
        if here != wanted { reverted.append(change.email) }
        return .init(
            email: change.email, action: change.action, changed: change.changed,
            confirmed: here == wanted)
    }
    return (after, rechecked, reverted.isEmpty ? nil : reverted)
}

struct Invitees: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "invitees",
        abstract: "Show who is invited to an event. Read-only — sends nothing.",
        discussion: """
          Reading the guest list must never require changing it. `invite` is the
          write path and always mails somebody; this is the read path.

          🛑 It reports "no invitees" as a positive answer, not as a missing
          field. `events --json` omits `attendees` entirely when an event has
          none, which reads as "this build does not report invitees" and has
          already been misdiagnosed that way.

          Examples:
            apple-calendar invitees <id>
            apple-calendar invitees <id> --occurrence 2026-08-26 --json
          """)

    @Argument(help: "Event identifier, from `events --json`")
    var id: String

    @Option(name: .long, help: "Which occurrence of a recurring event")
    var occurrence: DateArg?

    @Flag(name: .long, help: "Report the series master rather than an occurrence")
    var series = false

    @Flag(name: .long, help: "Output as JSON")
    var json = false

    struct Payload: Encodable {
        let id: String
        let title: String
        let calendar: String
        let start: String
        /// Always present, `[]` when there are none — never omitted, so a
        /// caller never has to infer emptiness from an absent key.
        let attendees: [AttendeeInfo]
        let count: Int
        let organizer: AttendeeInfo?
        let myStatus: String?
        let recurring: Bool

        enum CodingKeys: String, CodingKey {
            case id, title, calendar, start, attendees, count, organizer, recurring
            case myStatus = "my_status"
        }
    }

    func run() throws {
        try requireCalendarAccess()

        // A read, so resolve leniently: --series is honoured, but an ambiguous
        // recurring id shows the master with a note rather than refusing.
        let target: EKEvent
        if series {
            let base = id.components(separatedBy: "/RID=").first ?? id
            if let master = try? event(withId: base) {
                target = master
            } else {
                target = try event(withId: id)
            }
        } else {
            target = try event(withId: id, occurrence: occurrence?.date)
        }

        if target.hasRecurrenceRules && occurrence == nil && !series {
            FileHandle.standardError.write(Data("""
                note: this is a recurring series; showing its first occurrence. \
                Pass --occurrence for a specific instance.

                """.utf8))
        }

        let list = Attendees.list(target) ?? []

        if json {
            printJSON(Payload(
                id: target.eventIdentifier ?? id,
                title: target.title ?? "<untitled>",
                calendar: target.calendar?.title ?? "<unknown>",
                start: target.startDate.map { iso8601.string(from: $0) } ?? "",
                attendees: list,
                count: list.count,
                organizer: Attendees.organizer(target),
                myStatus: Attendees.myStatus(target),
                recurring: target.hasRecurrenceRules))
            return
        }

        print(describe(target))
        guard !list.isEmpty else {
            // Stated, not implied. "No invitees" and "invitees not reported" are
            // different answers and only one of them is true here.
            print(Style.dim("No invitees — this event has an empty attendee list."))
            if let organizer = Attendees.organizer(target) {
                print("Organizer: \(Attendees.describe(organizer).trimmingCharacters(in: .whitespaces))")
            }
            return
        }
        print("Invitees (\(list.count)):")
        for attendee in list { print(Attendees.describe(attendee)) }
        if let organizer = Attendees.organizer(target),
           !list.contains(where: { $0.isOrganizer }) {
            // The organizer is usually not in the attendee list.
            print("Organizer: \(Attendees.describe(organizer).trimmingCharacters(in: .whitespaces))")
        }
        if let mine = Attendees.myStatus(target) {
            print("Your status: \(mine)")
        }
    }
}

struct Invite: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "invite",
        abstract: "Add or remove invitees on an existing event",
        discussion: """
          🛑 Saving an invitee change makes the server send a real invitation, and
          removing one sends a cancellation. Neither is undoable. Run --dry-run
          first.

          Only the organizer can change who is invited. For an event someone else
          created this refuses, because a local change would be silently reverted
          by the server.

          Examples:
            apple-calendar invite <id> --add a@b.com --dry-run
            apple-calendar invite <id> --add "Dana White <d@x.com>" --add b@c.com
            apple-calendar invite <id> --remove a@b.com --occurrence 2026-08-20
          """)

    @Argument(help: "Event identifier, from `events --json`")
    var id: String

    @Option(name: .long, help: "Invite this address: 'a@b.com' or 'Name <a@b.com>'. Repeatable.")
    var add: [String] = []

    @Option(name: .long, help: "Uninvite this address. Repeatable.")
    var remove: [String] = []

    @Option(name: .long, help: "Which occurrence to change (its \"occurrence\" field from `events --json`)")
    var occurrence: DateArg?

    @Flag(name: .long, help: "Target the recurring series itself rather than one occurrence")
    var series = false

    @Flag(name: .long, help: "Apply to this and all future occurrences of a recurring event")
    var future = false

    @Flag(name: .long, help: "Show what would change without sending anything")
    var dryRun = false

    @Flag(
        name: .long,
        help: "Allow a --series change that returns moved occurrences to their original slots")
    var resetExceptions = false

    @Flag(name: .long, help: "Output as JSON")
    var json = false

    func run() throws {
        try requireCalendarAccess()

        guard !add.isEmpty || !remove.isEmpty else {
            throw ValidationError(
                "nothing to do; pass --add and/or --remove. To *see* who is invited without "
                + "changing anything, use `apple-calendar invitees \(id)`.")
        }
        guard AttendeeAPI.isAvailable else {
            throw ValidationError(AttendeeAPI.unavailableMessage)
        }

        func parse(_ specs: [String], flag: String) throws -> [(name: String?, email: String)] {
            try specs.map { spec in
                guard let parsed = AttendeeAddress.parse(spec) else {
                    throw ValidationError(
                        "\(flag) '\(spec)' is not an address. Use 'a@b.com' or 'Name <a@b.com>'.")
                }
                return parsed
            }
        }
        let additions = try parse(add, flag: "--add")
        let removals = try parse(remove, flag: "--remove")

        if let clash = additions.first(where: { addition in
            removals.contains { $0.email.compare(addition.email, options: .caseInsensitive) == .orderedSame }
        }) {
            throw ValidationError("'\(clash.email)' is in both --add and --remove.")
        }

        let match = try resolveForWrite(
            id: id, occurrence: occurrence, series: series, verb: "change invitees on")

        if let refusal = Attendees.modificationRefusal(match) {
            throw ValidationError(refusal)
        }
        if series {
            try refuseIfSeriesWriteWouldResetExceptions(
                match, resetExceptions: resetExceptions, verb: "invite")
        }

        let existing = match.attendees ?? []
        var changes: [InviteeChange] = []
        var pendingAdds: [(name: String?, email: String)] = []
        var pendingRemovals: [EKParticipant] = []

        for addition in additions {
            if existing.contains(where: { AttendeeAddress.matches($0, addition.email) }) {
                changes.append(.init(
                    email: addition.email, action: "already-invited", changed: false, confirmed: nil))
            } else {
                pendingAdds.append(addition)
                changes.append(.init(
                    email: addition.email, action: "add", changed: true, confirmed: nil))
            }
        }
        for removal in removals {
            if let found = existing.first(where: { AttendeeAddress.matches($0, removal.email) }) {
                pendingRemovals.append(found)
                changes.append(.init(
                    email: removal.email, action: "remove", changed: true, confirmed: nil))
            } else {
                changes.append(.init(
                    email: removal.email, action: "not-invited", changed: false, confirmed: nil))
            }
        }

        if dryRun {
            report(event: match, changes: changes, dryRun: true)
            return
        }

        guard !pendingAdds.isEmpty || !pendingRemovals.isEmpty else {
            report(event: match, changes: changes, dryRun: false)
            return
        }

        for addition in pendingAdds {
            guard let attendee = AttendeeAPI.make(name: addition.name, email: addition.email) else {
                throw ValidationError(
                    "could not build an invitee for '\(addition.email)'. \(AttendeeAPI.unavailableMessage)")
            }
            AttendeeAPI.add(attendee, to: match)
        }
        for participant in pendingRemovals {
            AttendeeAPI.remove(participant, from: match)
        }

        // 🛑 Same rule as edit and delete: --series is never .thisEvent. With it,
        // saving an invitee change on the master detaches the first occurrence
        // and invites people to that alone, leaving the rest of the series
        // uninvited — while reporting success. Missed when edit and delete were
        // fixed in 26.812.3; found by a field report on a live committee series.
        try store.save(
            match, span: (series || future) ? .futureEvents : .thisEvent, commit: true)

        // 🛑 Confirm against the store, and treat "cannot re-read it" as failure.
        //
        // This block previously fell back to reporting `match` — the in-memory
        // object — whenever the event could not be located, and left every
        // change's `confirmed` as nil, which the exit check reads as "not
        // failed". A rejected save therefore printed a full `Invitees now:`
        // roster and exited 0. That happened to a real committee: eight names
        // were reported invited and the server held none.
        //
        // A lost calendar edit is recoverable. A caller who believes people were
        // invited stops telling them any other way, so this fails loudly.
        guard let persisted = WriteConfirmation.locate(
            identifier: match.eventIdentifier ?? id, fallbackID: id,
            near: match.startDate, allowDetachedScan: occurrence != nil && !series,
            in: freshStore())
        else {
            throw ValidationError("""
                the invitee change reported success but the event could not be read back, \
                so nothing here can be trusted as sent. Check the event in your calendar \
                app before assuming anyone was invited.
                """)
        }

        let after = persisted.attendees ?? []
        let confirmed = changes.map { change -> InviteeChange in
            guard change.changed else { return change }
            let present = after.contains { AttendeeAddress.matches($0, change.email) }
            let wanted = change.action == "add"
            return .init(
                email: change.email, action: change.action, changed: change.changed,
                confirmed: present == wanted)
        }

        // 🛑 An immediate read-back is not enough for an invitee change.
        //
        // Measured on Exchange: `invite` saves, a fresh-store read confirms the
        // attendees are there, and the server then **discards the change** —
        // the attendees vanish tens of seconds later. The confirmation above is
        // reading state that is locally committed but not yet server-accepted,
        // and those are different things for the one operation whose entire
        // purpose is server-side mail.
        //
        // It is intermittent: of nine per-occurrence invites on one series,
        // five survived and three reverted; in isolated pairs here one reverted
        // and one held. So a single check at any instant can be wrong — the
        // only honest thing is to let it settle and look again.
        let settled = settleAndRecheck(
            identifier: persisted.eventIdentifier ?? id, fallbackID: id,
            expecting: confirmed, near: persisted.startDate,
            allowDetachedScan: occurrence != nil && !series)

        report(event: settled.event ?? persisted, changes: settled.changes, dryRun: false)

        if let reverted = settled.revertedAddresses, !reverted.isEmpty {
            throw ValidationError("""
                the server discarded this change after accepting it locally. \
                \(reverted.joined(separator: ", ")) \(reverted.count == 1 ? "is" : "are") no longer \
                on the event.
                ⚠️ Invitation mail may still have gone out — the two are independent, so do not \
                assume nobody was notified. Check the event in your calendar app, and re-run this \
                command if it really is missing.
                """)
        }

        if confirmed.contains(where: { $0.confirmed == false }) {
            throw ExitCode(1)
        }
    }

    private func report(event: EKEvent, changes: [InviteeChange], dryRun: Bool) {
        if json {
            struct Payload: Encodable {
                let id: String
                let title: String
                let dryRun: Bool
                let changes: [InviteeChange]
                let attendees: [AttendeeInfo]?
                enum CodingKeys: String, CodingKey {
                    case id, title, changes, attendees
                    case dryRun = "dry_run"
                }
            }
            printJSON(Payload(
                id: event.eventIdentifier ?? id,
                title: event.title ?? "<untitled>",
                dryRun: dryRun,
                changes: changes,
                attendees: Attendees.list(event)))
            return
        }

        print(describe(event))
        for change in changes {
            let verb: String
            switch (change.action, dryRun) {
            case ("add", true):     verb = "would invite"
            case ("add", false):    verb = change.confirmed == false ? "FAILED to invite" : "invited"
            case ("remove", true):  verb = "would uninvite"
            case ("remove", false): verb = change.confirmed == false ? "FAILED to uninvite" : "uninvited"
            case ("already-invited", _): verb = "already invited, unchanged"
            default:                verb = "was not invited, unchanged"
            }
            let line = "  \(verb): \(change.email)"
            print(change.confirmed == false ? Style.warning(line) : line)
        }

        if let list = Attendees.list(event) {
            print("\nInvitees now:")
            for attendee in list { print(Attendees.describe(attendee)) }
        }

        if dryRun {
            print("")
            print(Style.warning("--dry-run: nothing was sent. Re-run without it to apply."))
        } else if changes.contains(where: { $0.changed }) {
            print("")
            print(Style.warning(
                "The server sends the invitations and cancellations. This is not undoable."))
        }
    }
}

struct Delete: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Delete an event")

    @Argument(help: "Event identifier, from `events --json`")
    var id: String

    @Option(name: .long, help: "Which occurrence to delete (its \"occurrence\" field from `events --json`)")
    var occurrence: DateArg?

    @Flag(name: .long, help: "Target the recurring series itself rather than one occurrence")
    var series = false

    @Flag(name: .long, help: "Delete this and all future occurrences of a recurring event")
    var future = false

    func run() throws {
        try requireCalendarAccess()
        let match = try resolveForWrite(
            id: id, occurrence: occurrence, series: series, verb: "delete")
        let title = match.title ?? "<untitled>"
        // Same rule as edit: --series is the whole series, never one occurrence.
        // With .thisEvent, `delete --series` removed only the first occurrence
        // and reported the series deleted.
        try store.remove(
            match, span: (series || future) ? .futureEvents : .thisEvent, commit: true)
        print("Deleted '\(title)'")
    }
}

// MARK: - Entry point

// ArgumentParser has no coloured help, so generate it, style it, and print
// it here rather than letting .main() emit the plain version.
if let help = HelpColor.requested(root: AppleCalendar.self, arguments: CommandLine.arguments) {
    print(help)
    exit(0)
}

AppleCalendar.main()
