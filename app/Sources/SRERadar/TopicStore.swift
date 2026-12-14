import Foundation
import SwiftUI
import ServiceManagement
import UserNotifications

enum AppInfo {
    /// The name shown in the window, hints and notifications. To rename the app, change it
    /// here and in scripts/bundle.sh (DISPLAY_NAME). File and folder names stay as they are.
    static let name = "Sidechannel"
}

/// One channel from the collector's saved list, for the settings screen.
struct ChannelInfo: Hashable, Identifiable {
    let name: String
    let isPrivate: Bool
    var id: String { name }
}

/// The part of config.json that the settings screen edits. Other keys are left alone.
struct CollectorSettings {
    var myNames = ""
    var mySlackID = ""
    var slackWorkspace = ""
    var jiraSite = ""
    var jiraServer = ""
    /// "claude": the Claude Slack connector reads Slack. "slack_api": the collector does, with your token.
    var source = "claude"
    /// "claude", or "openai_compatible" for any other model, also a local one.
    var modelProvider = "claude"
    var modelBaseURL = ""
    var modelName = ""
    var groupChats = ""
    var privateChannels: Set<String> = []
    var muted: Set<String> = []
    var categories: [CategoryInfo] = CategoryInfo.builtin
    /// Fetch only on these days (1 = Monday) between these local times. Off: always.
    var workingHoursOnly = true
    var activeDays: Set<Int> = [1, 2, 3, 4, 5]
    var activeFrom = "08:00"
    var activeTo = "19:00"
    /// Channels with no topic for a week are only checked once a day.
    var sleepQuietChannels = true
    /// Where investigations read logs: "", "gcloud", "aws" or "azure".
    var investigateCloud = ""
    var neverSleep: Set<String> = []

    static func minutes(_ text: String) -> Int? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":").map { Int($0) }
        guard parts.count == 2, let h = parts[0], let m = parts[1], (0...23).contains(h), (0...59).contains(m)
        else { return nil }
        return h * 60 + m
    }

    /// The same rule as `is_active_time` in collect.py.
    func isActive(at date: Date = Date()) -> Bool {
        guard workingHoursOnly else { return true }
        let cal = Calendar.current
        let weekday = (cal.component(.weekday, from: date) + 5) % 7 + 1  // 1 = Monday
        if !activeDays.isEmpty && !activeDays.contains(weekday) { return false }
        guard let start = Self.minutes(activeFrom), let end = Self.minutes(activeTo), start != end else { return true }
        let now = cal.component(.hour, from: date) * 60 + cal.component(.minute, from: date)
        return start < end ? (start <= now && now < end) : (now >= start || now < end)
    }
}

/// macOS notifications. Does nothing in a snapshot run or without an app bundle.
enum Notifier {
    static var available: Bool { Bundle.main.bundleIdentifier != nil && !TopicStore.isSnapshot }

    static func enable(_ done: @escaping (Bool) -> Void) {
        guard available else { done(false); return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
            DispatchQueue.main.async { done(ok) }
        }
    }

    static func send(title: String, body: String, id: String) {
        guard available else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
}

final class TopicStore: ObservableObject {
    static let isSnapshot = CommandLine.arguments.contains("--snapshot")

    @Published var topics: [Topic] = []
    @Published var updatedAt: Date?
    @Published var coverage: Coverage?
    @Published var jiraBase: String?
    @Published var jiraStatus: [String: JiraInfo] = [:]
    /// Ticket drafts and investigations, by topic id (see Actions.swift).
    @Published var actions: [String: TopicActions] = [:]
    var actionFiles: [String: URL] = [:]
    /// The action that is running for a topic right now: ticket, create, comment or investigate.
    @Published var runningActions: [String: String] = [:]
    /// The cloud provider that holds the logs, and whether its command line tool is signed in.
    @Published var cloud: CloudProvider?
    @Published var cloudLogin: CloudLogin = .unknown
    var cloudProcess: Process?
    @Published var ticketsSetUp = false
    @Published var investigateSetUp = false
    var dataFolder: URL { fileURL.deletingLastPathComponent() }
    /// The user's Slack display names, from config.json. Drives the "Me" filter.
    @Published var myNames: [String] = []
    /// Topics put away by the user, by topic id.
    @Published var hidden: [String: HiddenTopic] = TopicStore.savedHidden() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(hidden), forKey: "hidden") }
    }
    /// Notify about new SRE topics, and about ones still raised after an hour.
    @Published var notify: Bool = UserDefaults.standard.bool(forKey: "notify")
    /// Topic ids of the previous load. nil until the first load, so a start never notifies.
    private var knownIDs: Set<String>?
    private var staleNotified = Set(UserDefaults.standard.stringArray(forKey: "staleNotified") ?? [])

    private static func savedHidden() -> [String: HiddenTopic] {
        guard !isSnapshot, let data = UserDefaults.standard.data(forKey: "hidden"),
              let saved = try? JSONDecoder().decode([String: HiddenTopic].self, from: data) else { return [:] }
        return saved
    }
    @Published var lastError: String?
    @Published var lastSeen: Date
    @Published var launchAtLogin: Bool = false
    @Published var refreshing = false
    /// true while a collector run is reading Slack (its lock file exists and its process lives).
    @Published var collecting = false
    /// User zoom on top of the automatic window scaling. 1.0 = 100%.
    @Published var zoom: Double = TopicStore.savedZoom() {
        didSet { UserDefaults.standard.set(zoom, forKey: "zoom") }
    }
    static let zoomRange: ClosedRange<Double> = 0.7...1.8
    /// Name of the colour theme in use.
    @Published var themeName: String = Theme.current.name {
        didSet {
            Theme.current = Theme.named(themeName)
            UserDefaults.standard.set(themeName, forKey: "theme")
            AppDelegate.shared?.applyTheme()
        }
    }

    static func savedThemeName() -> String? {
        // SRE_RADAR_THEME is for `make snapshot` style checks only.
        ProcessInfo.processInfo.environment["SRE_RADAR_THEME"] ?? UserDefaults.standard.string(forKey: "theme")
    }
    /// Folder keywords, for example "billing". Inside each section, topics that mention one
    /// are collected in a small folder.
    @Published var folders: [String] = TopicStore.savedFolders() {
        didSet { UserDefaults.standard.set(folders, forKey: "folders") }
    }

    private static func savedFolders() -> [String] {
        // SRE_RADAR_FOLDERS="a,b" is for `make snapshot` style checks only.
        if let env = ProcessInfo.processInfo.environment["SRE_RADAR_FOLDERS"] { return splitWords(env) }
        return UserDefaults.standard.stringArray(forKey: "folders") ?? []
    }

    /// Splits a section's topics into folders (two or more topics each) and the rest.
    func foldered(_ items: [Topic]) -> (folders: [(name: String, topics: [Topic])], rest: [Topic]) {
        var rest = items
        var out: [(name: String, topics: [Topic])] = []
        for word in folders {
            let hits = rest.filter { $0.mentions(any: [word]) }
            guard hits.count >= 2 else { continue }
            out.append((word, hits))
            rest.removeAll { t in hits.contains { $0.id == t.id } }
        }
        return (out, rest)
    }

    /// true when a tab marked "Only here" claims this topic.
    func isClaimed(_ t: Topic) -> Bool {
        tabs.contains { $0.exclusive && $0.matches(t) }
    }

    /// What a tab shows. nil is the All tab.
    func shows(_ tab: RadarTab?, _ t: Topic) -> Bool {
        guard let tab else { return true }
        return tab.matches(t) && !(tab.yieldsToExclusiveTabs && isClaimed(t))
    }

    /// The tabs, in display order. Kept in tabs.json next to topics.json, saved on every
    /// change, and reloaded when that file is edited by hand.
    @Published var tabs: [RadarTab] = [] {
        didSet { if !loadingTabs { saveTabs() } }
    }
    private var loadingTabs = false
    private var tabsMTime: Date?

    private static func savedZoom() -> Double {
        let z = UserDefaults.standard.double(forKey: "zoom")  // 0 when never set
        return zoomRange.contains(z) ? z : 1.0
    }
    /// Window is pinned to every desktop (Space) instead of living on one.
    @Published var allDesktops: Bool = UserDefaults.standard.bool(forKey: "allDesktops")

    private let fileURL: URL
    private var tabsURL: URL { fileURL.deletingLastPathComponent().appendingPathComponent("tabs.json") }
    private var configURL: URL { fileURL.deletingLastPathComponent().appendingPathComponent("config.json") }
    private var stateURL: URL { fileURL.deletingLastPathComponent().appendingPathComponent("state.json") }
    private var lockURL: URL { fileURL.deletingLastPathComponent().appendingPathComponent("collector.lock") }
    private var runTimer: Timer?
    private var lastMTime: Date?
    private var timer: Timer?
    private static let seenKey = "lastSeen"

    static let shared = TopicStore()

    init() {
        // Same override as the collector, so a test data folder can be used.
        if let custom = ProcessInfo.processInfo.environment["SRE_RADAR_DATA"], !custom.isEmpty {
            fileURL = URL(fileURLWithPath: custom).appendingPathComponent("topics.json")
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            fileURL = base.appendingPathComponent("SRERadar/topics.json")
        }
        if let saved = UserDefaults.standard.object(forKey: Self.seenKey) as? Date {
            lastSeen = saved
        } else {
            // First launch: everything from today counts as new. Saved at once, so a
            // restart of the app does not silently mark everything as seen.
            lastSeen = Calendar.current.startOfDay(for: Date())
            UserDefaults.standard.set(lastSeen, forKey: Self.seenKey)
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
        SelfInstall.installCollector()
        checkBackgroundFetch()
        load()
        schedule = loadSettings()
        loadTabs()
        let t = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.reloadIfChanged() }
        RunLoop.main.add(t, forMode: .common)  // keeps firing while the panel is tracking events
        timer = t
        let r = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.checkCollector() }
        RunLoop.main.add(r, forMode: .common)
        runTimer = r
        checkCollector()
        startLoginChecks()
        checkCloud()
    }

    // MARK: Claude sign-in

    /// The collector reads Slack through the `claude` command line tool, with your Claude login.
    /// That login has a fixed end date, and only a browser approval renews it.
    enum LoginState: Equatable {
        case unknown, signedOut, signingIn
        case signedIn(ends: Date?)
    }

    @Published private(set) var login: LoginState = .unknown
    private var loginProcess: Process?
    private var loginTimer: Timer?

    /// Days left on the sign-in when it ends within three days, otherwise nil.
    var loginDaysLeft: Int? {
        guard case .signedIn(let ends?) = login else { return nil }
        let days = Int(ends.timeIntervalSinceNow / 86_400)
        return days < 3 ? max(days, 0) : nil
    }

    private static var claudePath: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func claude(_ args: [String]) -> Process? {
        guard let path = claudePath else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = [(path as NSString).deletingLastPathComponent, "/opt/homebrew/bin", "/usr/local/bin",
                       "/usr/bin", "/bin"].joined(separator: ":")
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        return p
    }

    /// What `claude auth status` prints, read into a state. nil when the text is not understood.
    static func loginState(fromStatus data: Data) -> LoginState? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let loggedIn = o["loggedIn"] as? Bool else { return nil }
        guard loggedIn else { return .signedOut }
        var ends: Date?
        if let text = o["loginExpiresAt"] as? String {
            let f = ISO8601DateFormatter()
            ends = f.date(from: text)
            if ends == nil {
                f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                ends = f.date(from: text)
            }
        } else if let n = o["loginExpiresAt"] as? Double {
            ends = Date(timeIntervalSince1970: n > 1e11 ? n / 1000 : n)  // milliseconds or seconds
        }
        return .signedIn(ends: ends)
    }

    /// At startup and then every hour: is the login still valid? When the app starts signed
    /// out, the sign-in page opens by itself. Later on only the banner shows, so that a
    /// browser tab never appears in the middle of other work.
    private func startLoginChecks() {
        if let fake = ProcessInfo.processInfo.environment["SRE_RADAR_LOGIN"] {
            // For `make snapshot` style checks only: out, in, or soon.
            login = fake == "out" ? .signedOut
                : .signedIn(ends: fake == "soon" ? Date().addingTimeInterval(2.5 * 86_400) : nil)
            return
        }
        guard !Self.isSnapshot else { return }
        checkLogin(signInIfOut: true)
        let t = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in self?.checkLogin() }
        RunLoop.main.add(t, forMode: .common)
        loginTimer = t
    }

    /// false when the config uses neither Claude's Slack connector nor Claude as the model.
    /// Then the Claude login does not matter, and the app does not ask about it.
    var usesClaude: Bool {
        let c = jsonObject(configURL)
        let jira = !((c["jira_server"] as? String) ?? "").isEmpty
        return (c["source"] as? String ?? "claude") == "claude"
            || (c["model_provider"] as? String ?? "claude") == "claude" || jira
    }

    func checkLogin(signInIfOut: Bool = false, then done: ((LoginState) -> Void)? = nil) {
        guard usesClaude else { login = .unknown; return }
        guard login != .signingIn, let p = Self.claude(["auth", "status"]) else { return }
        DispatchQueue.global().async {
            let out = Pipe()
            p.standardOutput = out
            guard (try? p.run()) != nil else { return }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let state = Self.loginState(fromStatus: data) else { return }
            DispatchQueue.main.async {
                guard self.login != .signingIn else { return }
                self.login = state
                done?(state)
                if state == .signedOut && signInIfOut { self.signIn() }
            }
        }
    }

    /// Opens the Claude sign-in page in the browser and waits for you to approve it there.
    /// The app never sees a password or a token: the `claude` tool stores the login itself.
    func signIn() {
        guard login != .signingIn, let p = Self.claude(["auth", "login", "--claudeai"]) else { return }
        p.standardOutput = FileHandle.nullDevice
        p.terminationHandler = { _ in
            DispatchQueue.main.async {
                self.loginProcess = nil
                self.login = .unknown
                self.checkLogin { state in
                    if case .signedIn = state { self.refreshNow() }  // fetch at once after a sign-in
                }
            }
        }
        guard (try? p.run()) != nil else { return }
        loginProcess = p
        login = .signingIn
        // Not approved within five minutes: stop waiting. The banner offers it again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak p] in
            if let p, p.isRunning { p.terminate() }
        }
    }

    func cancelSignIn() { loginProcess?.terminate() }

    /// The collector writes its process id into collector.lock while it runs.
    private func checkCollector() {
        var running = false
        if let text = try? String(contentsOf: lockURL, encoding: .utf8),
           let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 {
            running = kill(pid, 0) == 0 || errno == EPERM
        }
        if running != collecting {
            collecting = running
            if !running { load() }  // a run just ended: show its result at once
        }
    }

    // MARK: Loading

    private func reloadIfChanged() {
        let m = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if m != lastMTime { load() }
        notifyStale()
        if mtime(tabsURL) != tabsMTime { loadTabs() }
    }

    private func mtime(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// Always called on the main thread (init and the main run loop timer).
    func load() {
        lastMTime = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        loadActions()
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        do {
            let file = try decoder.decode(TopicsFile.self, from: data)
            topics = file.topics.filter { !$0.isNoise }
            if let list = file.categories, !list.isEmpty { categories = list }
            updatedAt = file.updatedAt
            coverage = file.coverage
            jiraBase = file.jiraBaseUrl
            jiraStatus = file.jiraStatus ?? [:]
            myNames = file.myNames ?? []
            // Forget put-away entries of topics that no longer exist.
            let ids = Set(file.topics.map(\.id))
            if hidden.keys.contains(where: { !ids.contains($0) }) { hidden = hidden.filter { ids.contains($0.key) } }
            notifyNew(ids: Set(topics.map(\.id)))
            lastError = file.lastError?.message
        } catch {
            lastError = "Cannot read topics.json: \(error.localizedDescription)"
        }
    }

    // MARK: Derived

    /// Topics that are not hidden or snoozed.
    var visible: [Topic] { topics.filter { !isHidden($0) } }
    var activeCount: Int { visible.filter { $0.kind.isActive }.count }
    /// New means: the collector recorded a change after you last pressed "Mark seen".
    func isNew(_ t: Topic) -> Bool { (t.changedAt ?? t.lastActivity) > lastSeen }
    var newCount: Int { visible.filter(isNew).count }
    /// true when you were tagged or named in the topic. Needs your name in the settings.
    func isMine(_ t: Topic) -> Bool { t.involvesMe == true || t.involves(any: myNames) }

    // MARK: Background schedule

    /// true when the collector runs by itself every 20 minutes (a launchd job).
    @Published private(set) var backgroundFetch = false

    private func checkBackgroundFetch() {
        guard !Self.isSnapshot else { return }
        DispatchQueue.global().async {
            let on = SelfInstall.isScheduled
            DispatchQueue.main.async { self.backgroundFetch = on }
        }
    }

    func setBackgroundFetch(_ on: Bool) {
        backgroundFetch = on
        DispatchQueue.global().async {
            let error = SelfInstall.schedule(on)
            let now = SelfInstall.isScheduled
            DispatchQueue.main.async {
                self.backgroundFetch = now
                if let error { self.lastError = error }
            }
        }
    }

    // MARK: Working hours

    /// The collector settings as last read, for the "paused" note in the footer.
    @Published private(set) var schedule = CollectorSettings()
    /// true when scheduled fetches are paused right now. The refresh button still works.
    var pausedNow: Bool { !schedule.isActive() }

    // MARK: Categories

    /// The categories in use, as last written by the collector (or saved in the settings).
    @Published private(set) var categories: [CategoryInfo] = CategoryInfo.builtin

    /// true when the topic's category is marked urgent (SRE by default).
    func isUrgent(_ t: Topic) -> Bool { categories.contains { $0.name == t.category && $0.urgent == true } }

    // MARK: Today list

    /// Topics you ticked off in the Today list, and when. Kept apart from hiding:
    /// a ticked topic stays in its tabs, and it comes back to Today when it changes.
    @Published private(set) var doneToday: [String: Double] =
        (UserDefaults.standard.dictionary(forKey: "doneToday") as? [String: Double]) ?? [:]

    func isDone(_ t: Topic) -> Bool {
        guard let at = doneToday[t.id] else { return false }
        return (t.changedAt ?? t.lastActivity).timeIntervalSince1970 <= at
    }

    func markDone(_ t: Topic) {
        let known = Set(topics.map(\.id))
        doneToday = doneToday.filter { known.contains($0.key) }  // forget topics that are gone
        doneToday[t.id] = Date().timeIntervalSince1970
        UserDefaults.standard.set(doneToday, forKey: "doneToday")
    }

    func clearDone() {
        doneToday = [:]
        UserDefaults.standard.removeObject(forKey: "doneToday")
    }

    // MARK: Hide and snooze

    func isHidden(_ t: Topic) -> Bool {
        guard let h = hidden[t.id] else { return false }
        if let until = h.until { return Date() < until }
        return (t.changedAt ?? t.lastActivity) <= h.at  // back as soon as it changes
    }

    var hiddenCount: Int { topics.filter(isHidden).count }

    /// until nil: hidden until the topic changes. Otherwise snoozed until that time.
    func hide(_ t: Topic, until: Date?) { hidden[t.id] = HiddenTopic(at: Date(), until: until) }
    func unhideAll() { hidden = [:] }

    // MARK: Notifications

    func setNotify(_ on: Bool) {
        guard on else { notify = false; UserDefaults.standard.set(false, forKey: "notify"); return }
        Notifier.enable { ok in
            self.notify = ok
            UserDefaults.standard.set(ok, forKey: "notify")
            if ok {
                // Do not report everything that is already old at the moment of switching on.
                self.rememberStale(self.staleTopics().map(\.id))
            } else {
                self.lastError = "Notifications are off for \(AppInfo.name) in System Settings, Notifications."
            }
        }
    }

    private func isAlertWorthy(_ t: Topic) -> Bool { isUrgent(t) && t.kind == .raised && !isHidden(t) }

    private func notifyNew(ids: Set<String>) {
        defer { knownIDs = ids }
        guard notify, let known = knownIDs else { return }
        for t in topics.filter({ isAlertWorthy($0) && !known.contains($0.id) }).prefix(3) {
            Notifier.send(title: "New SRE topic in #\(t.channel ?? "?")", body: t.title ?? "", id: t.id)
        }
    }

    /// SRE topics that are still raised more than an hour (and less than a day) after they appeared.
    private func staleTopics() -> [Topic] {
        topics.filter { t in
            guard isAlertWorthy(t), let first = t.firstSeen else { return false }
            let age = Date().timeIntervalSince(first)
            return age > 3600 && age < 86_400 && !staleNotified.contains(t.id)
        }
    }

    private func rememberStale(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        staleNotified.formUnion(ids)
        UserDefaults.standard.set(Array(staleNotified.suffix(300)), forKey: "staleNotified")
    }

    private func notifyStale() {
        guard notify else { return }
        let stale = staleTopics()
        for t in stale.prefix(3) {
            Notifier.send(title: "Still raised after an hour", body: t.title ?? "", id: "stale-" + t.id)
        }
        rememberStale(stale.map(\.id))
    }

    // MARK: Settings (config.json of the collector)

    var hasConfig: Bool { FileManager.default.fileExists(atPath: configURL.path) }

    private func jsonObject(_ url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    /// The channels the collector found in Slack. Empty before the first fetch. Group chats are left out.
    func slackChannels() -> [ChannelInfo] {
        let list = jsonObject(stateURL)["channels"] as? [[String: Any]] ?? []
        return list.compactMap { c in
            guard let name = c["name"] as? String, c["group"] as? Bool != true else { return nil }
            return ChannelInfo(name: name, isPrivate: c["private"] as? Bool ?? true)
        }
        .sorted { $0.name < $1.name }
    }

    /// The same rules as the collector: a short plain name, no doubles, no "Noise", at most 8.
    static func tidy(_ list: [CategoryInfo]) -> [CategoryInfo] {
        var seen: Set<String> = ["noise"]
        var out: [CategoryInfo] = []
        for var c in list {
            c.name = c.name.split(separator: " ").joined(separator: " ")
            guard c.name.range(of: "^[A-Za-z0-9][A-Za-z0-9 &/+-]{0,19}$", options: .regularExpression) != nil,
                  seen.insert(c.name.lowercased()).inserted else { continue }
            c.about = (c.about ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(c)
            if out.count == 8 { break }
        }
        return out
    }

    func loadSettings() -> CollectorSettings {
        let c = jsonObject(configURL)
        func words(_ key: String) -> [String] { c[key] as? [String] ?? [] }
        var s = CollectorSettings()
        s.myNames = words("my_names").joined(separator: ", ")
        s.mySlackID = c["my_slack_id"] as? String ?? ""
        s.slackWorkspace = c["slack_workspace"] as? String ?? ""
        s.jiraSite = c["jira_base_url"] as? String ?? ""
        s.jiraServer = c["jira_server"] as? String ?? ""
        s.source = c["source"] as? String ?? "claude"
        s.modelProvider = c["model_provider"] as? String ?? "claude"
        s.modelBaseURL = c["model_base_url"] as? String ?? ""
        s.modelName = c["model_name"] as? String ?? ""
        s.groupChats = words("group_chats").joined(separator: ", ")
        let custom = (c["categories"] as? [[String: Any]] ?? []).compactMap { d -> CategoryInfo? in
            guard let name = d["name"] as? String, !name.isEmpty else { return nil }
            return CategoryInfo(name: name, about: d["about"] as? String, urgent: d["urgent"] as? Bool ?? false)
        }
        if !custom.isEmpty { s.categories = custom }
        if let days = c["active_days"] as? [Int] { s.activeDays = Set(days.filter { (1...7).contains($0) }) }
        s.activeFrom = c["active_from"] as? String ?? s.activeFrom
        s.activeTo = c["active_to"] as? String ?? s.activeTo
        // "Always" is stored as: every day, and the same time twice.
        s.workingHoursOnly = !(s.activeDays.isEmpty && CollectorSettings.minutes(s.activeFrom) == CollectorSettings.minutes(s.activeTo))
        s.sleepQuietChannels = (c["sleep_after_days"] as? Int ?? 7) > 0
        s.neverSleep = Set(words("never_sleep"))
        s.investigateCloud = c["investigate_cloud"] as? String ?? ""
        s.privateChannels = Set(words("private_channels"))
        s.muted = Set(words("mute_channels"))
        return s
    }

    /// Writes the edited keys into config.json and keeps every other key. Returns false on failure.
    @discardableResult
    func saveSettings(_ s: CollectorSettings) -> Bool {
        var c = jsonObject(configURL)
        c["my_names"] = splitWords(s.myNames)
        c["my_slack_id"] = s.mySlackID.trimmingCharacters(in: .whitespaces)
        c["slack_workspace"] = s.slackWorkspace.trimmingCharacters(in: .whitespaces)
        c["jira_base_url"] = s.jiraSite.trimmingCharacters(in: .whitespaces)
        c["jira_server"] = s.jiraServer.trimmingCharacters(in: .whitespaces)
        c["model_provider"] = s.modelProvider
        // Another model cannot use Claude's Slack connector, so it always reads Slack directly.
        c["source"] = s.modelProvider == "claude" ? s.source : "slack_api"
        c["model_base_url"] = s.modelBaseURL.trimmingCharacters(in: .whitespaces)
        c["model_name"] = s.modelName.trimmingCharacters(in: .whitespaces)
        c["group_chats"] = splitWords(s.groupChats)
        c["private_channels"] = s.privateChannels.sorted()
        c["mute_channels"] = s.muted.sorted()
        if s.workingHoursOnly, CollectorSettings.minutes(s.activeFrom) != nil, CollectorSettings.minutes(s.activeTo) != nil {
            c["active_days"] = s.activeDays.sorted()
            c["active_from"] = s.activeFrom.trimmingCharacters(in: .whitespaces)
            c["active_to"] = s.activeTo.trimmingCharacters(in: .whitespaces)
        } else if !s.workingHoursOnly {
            c["active_days"] = [Int]()
            c["active_from"] = "00:00"
            c["active_to"] = "00:00"
        }
        let sleepDays = c["sleep_after_days"] as? Int ?? 7
        c["sleep_after_days"] = s.sleepQuietChannels ? (sleepDays > 0 ? sleepDays : 7) : 0
        c["never_sleep"] = s.neverSleep.sorted()
        c["investigate_cloud"] = s.investigateCloud
        let cats = Self.tidy(s.categories)
        // Unchanged defaults are stored as "none set", so they keep following the collector's own.
        c["categories"] = cats.isEmpty || CategoryInfo.sameSet(cats, CategoryInfo.builtin) ? [] : cats.map {
            ["name": $0.name, "about": $0.about ?? "", "urgent": $0.urgent == true] as [String: Any]
        }
        do {
            try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: c, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: configURL, options: .atomic)
            myNames = splitWords(s.myNames)  // the Me filter follows at once, the rest at the next fetch
            categories = cats.isEmpty ? CategoryInfo.builtin : cats
            schedule = loadSettings()
            if usesClaude { checkLogin() } else { login = .unknown }
            loadActions()
            checkCloud()
            return true
        } catch {
            lastError = "Cannot save config.json: \(error.localizedDescription)"
            return false
        }
    }

    /// Adds the tabs of a preset that do not exist yet (by name).
    func addTabs(_ preset: [RadarTab]) {
        let have = Set(tabs.map { $0.name.lowercased() })
        let fresh = preset.filter { !have.contains($0.name.lowercased()) }
        if !fresh.isEmpty { tabs += fresh }
    }

    /// One tab per channel family: channels that share the text before the first "-",
    /// for example team-announce and team-random give a "team" tab.
    static func familyTabs(_ channels: [String]) -> [RadarTab] {
        let families = Dictionary(grouping: channels.filter { $0.contains("-") }) {
            String($0.split(separator: "-")[0])
        }
        return families.filter { $0.value.count >= 2 }.keys.sorted().map { family in
            var tab = RadarTab()
            tab.name = family.capitalized
            tab.prefixes = [family + "-"]
            return tab
        }
    }

    func topics(in kind: [Topic.Kind], where belongs: (Topic) -> Bool, onlyNew: Bool) -> [Topic] {
        visible
            .filter { kind.contains($0.kind) }
            .filter(belongs)
            .filter { !onlyNew || isNew($0) }
            .sorted { $0.lastActivity > $1.lastActivity }
    }

    /// Channels that currently have topics, for the tab editor.
    var knownChannels: [String] {
        Array(Set(topics.compactMap(\.channel))).sorted()
    }

    // MARK: Custom tabs

    /// Tabs an older version kept in the app preferences.
    private static func legacyTabs() -> [RadarTab] {
        guard let data = UserDefaults.standard.data(forKey: "tabs"),
              let tabs = try? JSONDecoder().decode([RadarTab].self, from: data) else { return [] }
        return tabs
    }

    private func loadTabs() {
        loadingTabs = true
        defer { loadingTabs = false; tabsMTime = mtime(tabsURL) }
        guard let data = try? Data(contentsOf: tabsURL) else {
            // No file yet: start with the default tabs plus any from the older version.
            // The built-in set starts without Events, as before. Your own categories get a tab each.
            let cats = Self.tidy(loadSettings().categories)
            let custom = !cats.isEmpty && !CategoryInfo.sameSet(cats, CategoryInfo.builtin)
            tabs = RadarTab.perCategory(custom ? cats : CategoryInfo.builtin.filter { $0.name != "Events" })
                + Self.legacyTabs()
            saveTabs()
            return
        }
        do {
            tabs = try JSONDecoder().decode([RadarTab].self, from: data)
        } catch {
            // Keep the tabs in memory and leave the file alone, so a typo can be fixed.
            lastError = "Cannot read tabs.json: \(error.localizedDescription)"
        }
    }

    private func saveTabs() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: tabsURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try encoder.encode(tabs).write(to: tabsURL, options: .atomic)
            tabsMTime = mtime(tabsURL)
        } catch {
            lastError = "Cannot save tabs.json: \(error.localizedDescription)"
        }
    }

    /// Where a dragged tab lands: after every other tab whose centre is left of its own centre.
    static func dropIndex(draggedCenter: CGFloat, others: [CGFloat]) -> Int {
        others.filter { $0 < draggedCenter }.count
    }

    /// Moves a tab to a position counted among the other tabs (0 = first).
    func moveTab(_ id: UUID, toIndex index: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        var list = tabs
        let tab = list.remove(at: from)
        list.insert(tab, at: min(max(index, 0), list.count))
        if list != tabs { tabs = list }
    }

    /// Adds the tab, or replaces the one with the same id.
    func saveTab(_ tab: RadarTab) {
        if let i = tabs.firstIndex(where: { $0.id == tab.id }) { tabs[i] = tab } else { tabs.append(tab) }
    }

    func deleteTab(_ id: UUID) {
        tabs.removeAll { $0.id == id }
    }

    /// Moves a tab one place left (-1) or right (+1).
    func moveTab(_ id: UUID, by step: Int) {
        guard let i = tabs.firstIndex(where: { $0.id == id }), tabs.indices.contains(i + step) else { return }
        tabs.swapAt(i, i + step)
    }

    // MARK: Folders

    /// Adds a folder keyword. Empty names and duplicates are ignored.
    func addFolder(_ name: String) {
        let word = name.trimmingCharacters(in: .whitespaces)
        guard !word.isEmpty, !folders.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) else { return }
        folders.append(word)
    }

    func renameFolder(at index: Int, to name: String) {
        let word = name.trimmingCharacters(in: .whitespaces)
        guard folders.indices.contains(index), !word.isEmpty else { return }
        folders[index] = word
    }

    func deleteFolder(at index: Int) {
        guard folders.indices.contains(index) else { return }
        folders.remove(at: index)
    }

    // MARK: Actions

    func markSeen() {
        lastSeen = Date()
        UserDefaults.standard.set(lastSeen, forKey: Self.seenKey)
    }

    func refreshNow() {
        refreshing = true
        // Tells the collector that you asked for this run, so it also runs outside working hours.
        FileManager.default.createFile(atPath: fileURL.deletingLastPathComponent().appendingPathComponent("force_run").path,
                                       contents: Data())
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["kickstart", "gui/\(getuid())/com.sre-radar.collector"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            let started = (try? p.run()) != nil
            if started { p.waitUntilExit() }
            let scheduled = started && p.terminationStatus == 0
            DispatchQueue.main.async {
                if !scheduled {
                    // No scheduled job to trigger: say so instead of failing silently.
                    self.lastError = "Fetching from Slack is switched off. Switch it on in Settings."
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.refreshing = false }
        }
    }

    func toggleAllDesktops() {
        allDesktops.toggle()
        UserDefaults.standard.set(allDesktops, forKey: "allDesktops")
        AppDelegate.shared?.applySpaceBehavior()
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            lastError = "Launch at login failed: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}
