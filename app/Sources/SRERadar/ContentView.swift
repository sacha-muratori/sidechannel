import SwiftUI

// Colours and font style come from the theme in use.
private var ink: Color { Theme.current.ink }
private var dim: Color { Theme.current.dim }
private var card: Color { Theme.current.ink.opacity(Theme.current.isDark ? 0.06 : 0.07) }
private var textDesign: Font.Design { Theme.current.mono ? .monospaced : .rounded }

struct ContentView: View {
    @EnvironmentObject var store: TopicStore
    /// The Today list is the start screen. SRE_RADAR_TAB=all starts on All, for snapshots.
    @State private var today = ProcessInfo.processInfo.environment["SRE_RADAR_TAB"] != "all"
    /// How many Today items show before "Show more".
    @State private var todayAll = false
    /// The selected tab when Today is off. nil is the All tab.
    @State private var tabID: UUID? = nil
    /// The tab being created or edited in the popover.
    @State private var editing: RadarTab? = nil
    // SRE_RADAR_CATCHUP=1 starts in catch-up mode. Used to check the look with a snapshot.
    @State private var onlyNew = ProcessInfo.processInfo.environment["SRE_RADAR_CATCHUP"] != nil
    /// Sections folded shut. Quiet and Recovered start folded.
    @State private var foldedSections: Set<String> =
        // SRE_RADAR_UNFOLD=1 opens every section. Used to check the look with a snapshot.
        ProcessInfo.processInfo.environment["SRE_RADAR_UNFOLD"] != nil ? [] : ["Quiet", "Recovered"]
    /// Text typed in the search box.
    @State private var query = ProcessInfo.processInfo.environment["SRE_RADAR_QUERY"] ?? ""
    /// Show only topics where the user was tagged or named.
    @State private var onlyMine = false
    @State private var showSettings = false
    @State private var openFolders: Set<String> = []
    @State private var editingFolders = false
    /// Tab being dragged to a new place, how far, and where every tab chip sits.
    @State private var dragID: UUID? = nil
    @State private var dragOffset: CGFloat = 0
    @State private var tabFrames: [UUID: CGRect] = [:]

    /// What the selected tab lets through.
    private func belongs(_ t: Topic) -> Bool {
        let words = query.trimmingCharacters(in: .whitespaces)
        return store.shows(today ? nil : store.tabs.first { $0.id == tabID }, t)
            && (!onlyMine || store.isMine(t))
            && (words.isEmpty || t.searchText.localizedCaseInsensitiveContains(words))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            filters
            loginBanner
            cloudBanner
            Divider().opacity(0.3)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if today {
                        if store.topics.isEmpty { emptyState } else { todayList }
                    } else {
                        if onlyNew && !nothingToShow { catchUpBanner }
                        section("Reopened", [.reopened])
                        section("Active", [.raised, .debating])
                        section("Answered", [.answered])
                        section("Recovered", [.recovered])
                        section("Quiet", [.quiet])
                        if store.topics.isEmpty { emptyState } else if nothingToShow { nothingHere }
                        if store.hiddenCount > 0 { hiddenRow }
                    }
                }
                .padding(14)
                // In a wide or full screen window, keep the cards a readable width, centred.
                .frame(maxWidth: 860)
                .frame(maxWidth: .infinity)
            }
            Divider().opacity(0.3)
            footer
        }
        .background(
            LinearGradient(
                colors: [Theme.current.bgTop, Theme.current.bgBottom],
                startPoint: .top, endPoint: .bottom)
        )
        .onAppear {
            // First run: no config yet, so open the settings instead of asking for a file edit.
            if !store.hasConfig && !TopicStore.isSnapshot {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { showSettings = true }
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(AppInfo.name).font(.system(size: 17, weight: .bold, design: textDesign)).foregroundColor(ink)
                Text("\(store.activeCount) active  ·  \(store.newCount) new since last look")
                    .font(.system(size: 11, design: textDesign)).foregroundColor(dim)
            }
            Spacer()
            searchBox
            Button {
                store.markSeen()
                onlyNew = false
            } label: {
                Label("Mark seen", systemImage: "checkmark.circle")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain).foregroundColor(dim)
            .disabled(store.newCount == 0)
            .help("Clear the NEW markers. Topics count as new again only when they change after this")
        }
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 8)
    }

    private var searchBox: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").font(.system(size: 10))
            TextField("Search", text: $query).textFieldStyle(.plain)
                .font(.system(size: 11, design: textDesign)).frame(width: 90)
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 10)) }
                    .buttonStyle(.plain).help("Clear the search")
            }
        }
        .foregroundColor(dim)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(card))
        .help("Search titles, summaries, debate points, channel names and Jira keys")
    }

    // MARK: Today

    private static let todayLimit = 8

    /// One short list to read top to bottom: open topics that moved in the last 24 hours,
    /// plus anything that involves you. Ticked topics stay away until they change.
    private var todayItems: [Topic] {
        let dayAgo = Date().addingTimeInterval(-24 * 3600)
        return store.topics(in: Topic.Kind.allCases, where: belongs, onlyNew: onlyNew)
            .filter { !$0.isNoise && $0.lastActivity > dayAgo && !store.isDone($0) }
            .filter { store.isMine($0) || $0.kind.isActive }
            .sorted { (todayRank($0), $1.lastActivity) < (todayRank($1), $0.lastActivity) }
    }

    /// You first, then reopened, then live discussions, then open SRE issues, then the rest.
    private func todayRank(_ t: Topic) -> Int {
        if store.isMine(t) { return 0 }
        switch t.kind {
        case .reopened: return 1
        case .debating: return 2
        default: return store.isUrgent(t) ? 3 : 4
        }
    }

    @ViewBuilder
    private var todayList: some View {
        let items = todayItems
        let shown = todayAll ? items : Array(items.prefix(Self.todayLimit))
        if items.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "checkmark.circle").font(.system(size: 28)).foregroundColor(dim)
                Text("You are caught up").font(.system(size: 13, weight: .semibold)).foregroundColor(ink)
                Text("Nothing open moved in the last 24 hours that you have not ticked off.")
                    .font(.system(size: 11)).foregroundColor(dim).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity).padding(.top, 60).padding(.bottom, 20)
        } else {
            HStack(spacing: 6) {
                sectionTitle("Today", count: items.count, color: Theme.current.debating)
                Text("open and moving in the last 24 hours, you first")
                    .font(.system(size: 11, design: textDesign)).foregroundColor(dim).lineLimit(1)
            }
            ForEach(shown) { topic in
                HStack(alignment: .top, spacing: 8) {
                    Button { withAnimation(.easeInOut(duration: 0.18)) { store.markDone(topic) } } label: {
                        Image(systemName: "circle").font(.system(size: 15)).foregroundColor(dim)
                            .padding(.top, 10).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Got it: take this off Today until something new happens on it. It stays in its tabs")
                    TopicCard(topic: topic, brief: true)
                }
            }
            if items.count > shown.count {
                todayLink("Show \(items.count - shown.count) more", icon: "chevron.down") { todayAll = true }
            }
        }
        let rest = store.visible.count - shown.count
        if rest > 0 {
            todayLink("\(rest) other topics are in the tabs. Open All", icon: "square.stack") {
                today = false
                tabID = nil
            }
        }
        if !store.doneToday.isEmpty {
            todayLink("Bring back what you ticked off", icon: "arrow.uturn.backward") { store.clearDone() }
        }
    }

    private func todayLink(_ text: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(text, systemImage: icon).font(.system(size: 11, design: textDesign)).foregroundColor(dim)
                .frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Hidden and snoozed topics are not lost: this row brings them back.
    private var hiddenRow: some View {
        Button { store.unhideAll() } label: {
            Label("\(store.hiddenCount) hidden or snoozed. Click to show them again", systemImage: "eye.slash")
                .font(.system(size: 11, design: textDesign)).foregroundColor(dim)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .help("Topics you hid or snoozed from a card's right-click menu")
    }

    private var filters: some View {
        HStack(spacing: 6) {
            // The tabs scroll sideways when there are more than fit.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    chip("Today", selected: today, icon: "sun.max",
                         help: "A short list: what is open and moved in the last 24 hours, you first") {
                        today = true
                        tabID = nil
                    }
                    ForEach(store.tabs) { tab in
                        // Not a Button: a plain view can be clicked, dragged and dropped on.
                        chipLabel(tab.name, selected: !today && tabID == tab.id)
                            .contentShape(Capsule())
                            .onTapGesture {
                                tabID = (!today && tabID == tab.id ? nil : tab.id)
                                today = false
                            }
                            .help("Drag to reorder. Right-click to move, edit or delete")
                            .background(GeometryReader { geo in
                                Color.clear.preference(key: TabFrames.self,
                                                       value: [tab.id: geo.frame(in: .named("tabs"))])
                            })
                            .offset(x: dragID == tab.id ? dragOffset : 0)
                            .opacity(dragID == tab.id ? 0.8 : 1)
                            .zIndex(dragID == tab.id ? 1 : 0)
                            .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .named("tabs"))
                                .onChanged { value in
                                    dragID = tab.id
                                    dragOffset = value.translation.width
                                }
                                .onEnded { value in
                                    if let frame = tabFrames[tab.id] {
                                        store.moveTab(tab.id, toIndex: TopicStore.dropIndex(
                                            draggedCenter: frame.midX + value.translation.width,
                                            others: store.tabs.filter { $0.id != tab.id }
                                                .compactMap { tabFrames[$0.id]?.midX }))
                                    }
                                    dragID = nil
                                    dragOffset = 0
                                })
                            .contextMenu {
                                Button("Move left") { store.moveTab(tab.id, by: -1) }
                                    .disabled(store.tabs.first?.id == tab.id)
                                Button("Move right") { store.moveTab(tab.id, by: 1) }
                                    .disabled(store.tabs.last?.id == tab.id)
                                Divider()
                                Button("Edit…") { editing = tab }
                                Button("Delete", role: .destructive) {
                                    if tabID == tab.id { tabID = nil }
                                    store.deleteTab(tab.id)
                                }
                            }
                    }
                    chip("All", selected: !today && tabID == nil, help: "Show every topic, by status") {
                        today = false
                        tabID = nil
                    }
                    chip("", selected: false, icon: "plus",
                         help: "Add your own tab: pick a name, then channels and/or keywords") {
                        editing = RadarTab()
                    }
                    .popover(item: $editing, arrowEdge: .bottom) { tab in
                        TabEditor(tab: tab, channels: store.knownChannels,
                                  isNew: !store.tabs.contains { $0.id == tab.id },
                                  onSave: { saved in store.saveTab(saved); tabID = saved.id; today = false; editing = nil },
                                  onDelete: { if tabID == tab.id { tabID = nil }; store.deleteTab(tab.id); editing = nil },
                                  onCancel: { editing = nil })
                            .environmentObject(store)
                    }
                }
            }
            .coordinateSpace(name: "tabs")
            .onPreferenceChange(TabFrames.self) { tabFrames = $0 }
            if !store.myNames.isEmpty {
                let mine = store.visible.filter(store.isMine).count
                chip(mine > 0 ? "Me (\(mine))" : "Me", selected: onlyMine, icon: "at",
                     help: "Show only topics where you were tagged or named") { onlyMine.toggle() }
            }
            chip(store.newCount > 0 ? "Catch me up (\(store.newCount))" : "Catch me up", selected: onlyNew, icon: "sparkles",
                 help: "Show only topics that changed since you last pressed Mark seen. Click again to show all") {
                onlyNew.toggle()
            }
        }
        .padding(.horizontal, 14).padding(.bottom, 10)
    }

    private func chip(_ text: String, selected: Bool, icon: String? = nil, help: String,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) { chipLabel(text, selected: selected, icon: icon) }
            .buttonStyle(.plain)
            .help(help)
    }

    private func chipLabel(_ text: String, selected: Bool, icon: String? = nil) -> some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon).font(.system(size: 10, weight: .semibold)) }
            if !text.isEmpty {
                Text(text).font(.system(size: 11, weight: .semibold, design: textDesign)).lineLimit(1)
            }
        }
        .frame(minHeight: 14)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Capsule().fill(selected ? ink.opacity(0.2) : card))
        .foregroundColor(selected ? ink : dim)
    }

    // MARK: Sections

    /// One status section. Click its title to fold or unfold it.
    @ViewBuilder
    private func section(_ title: String, _ kinds: [Topic.Kind]) -> some View {
        let items = store.topics(in: kinds, where: belongs, onlyNew: onlyNew)
        if !items.isEmpty {
            let folded = foldedSections.contains(title)
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    if folded { foldedSections.remove(title) } else { foldedSections.insert(title) }
                } label: {
                    HStack {
                        sectionTitle(title, count: items.count, color: kinds[0].color)
                        Spacer()
                        Image(systemName: folded ? "chevron.down" : "chevron.up")
                            .font(.system(size: 10)).foregroundColor(dim)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(kinds.map(\.meaning).joined(separator: ". ") + ". Click to fold or unfold")
                if !folded { cards(items, section: title) }
            }
        }
    }

    /// A section's topics: keyword folders first (closed until clicked), then the rest.
    @ViewBuilder
    private func cards(_ items: [Topic], section: String) -> some View {
        let split = store.foldered(items)
        ForEach(split.folders, id: \.name) { folder in
            let key = section + "/" + folder.name
            let open = openFolders.contains(key)
            Button {
                if open { openFolders.remove(key) } else { openFolders.insert(key) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "folder.fill" : "folder").font(.system(size: 11))
                    Text(folder.name).font(.system(size: 12, weight: .semibold, design: textDesign))
                    Text("\(folder.topics.count)").font(.system(size: 11, design: textDesign)).foregroundColor(dim)
                    if folder.topics.contains(where: store.isNew) {
                        Circle().fill(Theme.current.debating).frame(width: 5, height: 5)
                    }
                    Spacer()
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 10)).foregroundColor(dim)
                }
                .foregroundColor(ink)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10).fill(card))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Topics in this section that mention \(folder.name). Click to open or close")
            if open {
                VStack(spacing: 8) { ForEach(folder.topics) { TopicCard(topic: $0, brief: onlyNew) } }
                    .padding(.leading, 12)
            }
        }
        ForEach(split.rest) { TopicCard(topic: $0, brief: onlyNew) }
    }

    private func sectionTitle(_ title: String, count: Int, color: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(title.uppercased()).font(.system(size: 11, weight: .bold, design: textDesign)).foregroundColor(ink)
            Text("\(count)").font(.system(size: 11, weight: .medium, design: textDesign)).foregroundColor(dim)
        }
    }

    /// true when there are topics, but the current tab and Catch me up leave none.
    private var nothingToShow: Bool {
        store.topics(in: Topic.Kind.allCases, where: belongs, onlyNew: onlyNew).isEmpty
    }

    /// Shown on top while Catch me up is on, so it is clear what the list is.
    private var catchUpBanner: some View {
        let count = store.topics(in: Topic.Kind.allCases, where: belongs, onlyNew: true).count
        return HStack(spacing: 8) {
            Image(systemName: "sparkles").foregroundColor(Theme.current.debating)
            VStack(alignment: .leading, spacing: 1) {
                Text("Catch-up: \(count) topic\(count == 1 ? "" : "s") changed since \(sinceText)")
                    .font(.system(size: 12, weight: .semibold, design: textDesign)).foregroundColor(ink)
                Text("Each one shows its summary. Unchanged topics are hidden.")
                    .font(.system(size: 10, design: textDesign)).foregroundColor(dim)
            }
            Spacer()
            Button("Mark seen") { store.markSeen() }
                .buttonStyle(.plain).font(.system(size: 11, weight: .semibold)).foregroundColor(ink)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Capsule().fill(ink.opacity(0.15)))
                .help("You have read these. They stop counting as new")
            Button { onlyNew = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundColor(dim).help("Leave catch-up and show everything")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.current.debating.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.current.debating.opacity(0.5), lineWidth: 1))
    }

    /// "09:15" for today, "Mon 09:15" for earlier days.
    private var sinceText: String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(store.lastSeen) ? "HH:mm" : "EEE HH:mm"
        return f.string(from: store.lastSeen)
    }

    private var nothingHere: some View {
        VStack(spacing: 6) {
            Image(systemName: onlyNew ? "checkmark.circle" : "tray").font(.system(size: 28)).foregroundColor(dim)
            Text(onlyNew ? "You are caught up" : "Nothing to show")
                .font(.system(size: 13, weight: .semibold)).foregroundColor(ink)
            Text(onlyNew ? "Nothing here changed since you last pressed Mark seen. Click Catch me up again to see everything."
                         : "No topic matches this tab, search and filter right now.")
                .font(.system(size: 11)).foregroundColor(dim).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.top, 60)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "antenna.radiowaves.left.and.right").font(.system(size: 28)).foregroundColor(dim)
            Text("No topics yet").font(.system(size: 13, weight: .semibold)).foregroundColor(ink)
            Text("The collector runs in the background. Open the settings (gear button below) to pick your channels, then press refresh.")
                .font(.system(size: 11)).foregroundColor(dim).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.top, 60)
    }

    // MARK: Claude sign-in

    /// Shown when the collector cannot work (signed out) or soon cannot (sign-in about to end).
    @ViewBuilder
    private var loginBanner: some View {
        switch store.login {
        case .signedOut:
            loginRow("Signed out of Claude, so topics are not updating.", icon: "person.crop.circle.badge.exclamationmark",
                     color: Topic.Kind.raised.color, button: "Sign in",
                     help: "Opens the Claude sign-in page in your browser. Approve it there") { store.signIn() }
        case .signingIn:
            loginRow("Waiting for you to approve the sign-in in your browser.", icon: "hourglass",
                     color: Theme.current.debating, button: "Cancel", help: "Stop waiting") { store.cancelSignIn() }
        default:
            if let days = store.loginDaysLeft {
                loginRow(days == 0 ? "Your Claude sign-in ends today. Topics stop updating after that."
                                   : "Your Claude sign-in ends in \(days) day\(days == 1 ? "" : "s"). Topics stop updating after that.",
                         icon: "clock.badge.exclamationmark", color: Theme.current.debating, button: "Sign in again",
                         help: "Opens the Claude sign-in page in your browser. Approve it there") { store.signIn() }
            }
        }
    }

    /// Only when investigations are set up with a cloud provider and its login has ended.
    @ViewBuilder private var cloudBanner: some View {
        if store.investigateSetUp, let cloud = store.cloud {
            switch store.cloudLogin {
            case .signedOut:
                loginRow("Signed out of \(cloud.name), so investigations cannot read logs.", icon: "icloud.slash",
                         color: Theme.current.debating, button: "Sign in",
                         help: "Opens the \(cloud.name) sign-in page in your browser. Finish it there") { store.cloudSignIn() }
            case .signingIn:
                loginRow("Waiting for you to finish the \(cloud.name) sign-in in your browser.", icon: "hourglass",
                         color: Theme.current.debating, button: "Cancel", help: "Stop waiting") { store.cancelCloudSignIn() }
            default:
                EmptyView()
            }
        }
    }

    private func loginRow(_ text: String, icon: String, color: Color, button: String, help: String,
                          action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 12)).foregroundColor(color)
            Text(text).font(.system(size: 11, design: textDesign)).foregroundColor(ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(action: action) {
                Text(button).font(.system(size: 11, weight: .semibold, design: textDesign))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(color.opacity(0.25))).foregroundColor(ink)
            }
            .buttonStyle(.plain).help(help)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(color.opacity(0.12)))
        .padding(.horizontal, 14).padding(.bottom, 10)
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 6) {
            // While signed out, the banner on top says it in plain words: skip the raw error.
            if let err = store.lastError,
               !((store.login == .signedOut || store.login == .signingIn) && err.contains("authenticate")) {
                Text(err).font(.system(size: 10)).foregroundColor(Topic.Kind.raised.color)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let capped = store.coverage?.capped, !capped.isEmpty {
                Label("Too many new messages to read in one go in " + capped.map { "#" + $0 }.joined(separator: ", ")
                      + ". Some may be missing.", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 10)).foregroundColor(Theme.current.debating)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            if store.collecting {
                // The collector does not report how far it is, so the bar only shows "working".
                ProgressView().progressViewStyle(.linear).controlSize(.small)
            }
            HStack(spacing: 6) {
                Text(store.collecting ? "Reading Slack now. New topics appear when it finishes" : updatedText)
                    .font(.system(size: 10, design: textDesign)).foregroundColor(store.collecting ? ink : dim)
                    .lineLimit(1)
                    .help(coverageHelp)
                Spacer()
                zoomControl
            }
            HStack {
                Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                    .buttonStyle(.plain).font(.system(size: 10)).foregroundColor(dim)
                    .help("Channels to read, your name, Jira, notifications and launch at login")
                    .popover(isPresented: $showSettings, arrowEdge: .top) {
                        SettingsView { showSettings = false }.environmentObject(store)
                    }
                Spacer()
                Button { editingFolders = true } label: {
                    Image(systemName: store.folders.isEmpty ? "folder" : "folder.fill")
                }
                .buttonStyle(.plain).foregroundColor(store.folders.isEmpty ? dim : ink)
                .help("Folders: group topics that mention a keyword, for example billing, inside each section")
                .popover(isPresented: $editingFolders, arrowEdge: .top) {
                    FolderEditor { editingFolders = false }.environmentObject(store)
                }
                Menu {
                    ForEach(Theme.all) { theme in
                        Button { store.themeName = theme.name } label: {
                            if theme.name == store.themeName { Label(theme.name, systemImage: "checkmark") }
                            else { Text(theme.name) }
                        }
                    }
                } label: { Image(systemName: "paintpalette") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .foregroundColor(dim)
                .help("Colour theme: \(store.themeName)")
                Button { store.toggleAllDesktops() } label: {
                    Image(systemName: store.allDesktops ? "pin.fill" : "pin")
                }
                .buttonStyle(.plain).foregroundColor(store.allDesktops ? ink : dim)
                .help(store.allDesktops ? "Shown on all desktops. Click to keep it on one"
                                        : "Show the window on all desktops")
                Button { store.refreshNow() } label: {
                    if store.collecting || store.refreshing {
                        ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.plain).foregroundColor(dim)
                .disabled(store.collecting || store.refreshing)
                .help(store.collecting ? "A fetch from Slack is running. It takes a minute or two"
                                       : "Fetch from Slack now instead of waiting for the next scheduled run")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    /// Zoom: minus, slider, plus, and the current value. Click the value to go back to 100%.
    private var zoomControl: some View {
        let range = TopicStore.zoomRange
        func step(_ by: Double) {
            store.zoom = min(max(((store.zoom + by) * 10).rounded() / 10, range.lowerBound), range.upperBound)
        }
        return HStack(spacing: 4) {
            Button { step(-0.1) } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(.plain).help("Zoom out")
            Slider(value: $store.zoom, in: range, step: 0.1)
                .controlSize(.mini).frame(width: 80)
                .help("Make everything in the panel bigger or smaller")
            Button { step(0.1) } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(.plain).help("Zoom in")
            Button { store.zoom = 1.0 } label: {
                Text("\(Int((store.zoom * 100).rounded()))%")
                    .font(.system(size: 10, design: textDesign)).monospacedDigit().frame(width: 32, alignment: .trailing)
            }
            .buttonStyle(.plain).help("Back to 100%")
        }
        .foregroundColor(dim)
    }

    private var updatedText: String {
        guard let d = store.updatedAt else { return "Never updated" }
        var text = "Updated " + RelativeDateTimeFormatter().localizedString(for: d, relativeTo: Date())
        if store.pausedNow { text += "  ·  paused outside working hours" }
        // Channels read in the last run, out of those that were due. A gap means a batch failed.
        if let c = store.coverage, let read = c.channelsRead, let due = c.channelsDue {
            text += "  ·  \(read)/\(due) channels"
            if let skipped = c.privateSkipped, !skipped.isEmpty { text += "  ·  \(skipped.count) private not read" }
        }
        return text
    }

    /// Hover text of the footer line: what is covered and what is left out on purpose.
    private var coverageHelp: String {
        guard let c = store.coverage else { return "No fetch has finished yet" }
        var lines = ["The last fetch read \(c.channelsRead ?? 0) of the \(c.channelsDue ?? 0) channels that were due."]
        if let all = c.channelsMember, let chosen = c.channelsSelected {
            lines.append("\(chosen) of your \(all) channels are covered.")
        }
        if let skipped = c.privateSkipped, !skipped.isEmpty {
            lines.append("Private, not ticked in the settings: " + skipped.joined(separator: ", ") + ".")
        }
        if let muted = c.muted, !muted.isEmpty { lines.append("Muted: " + muted.joined(separator: ", ") + ".") }
        if let asleep = c.asleep, !asleep.isEmpty {
            lines.append("Asleep (no topic for a week, checked once a day): " + asleep.joined(separator: ", ") + ".")
        }
        if store.pausedNow {
            lines.append("Scheduled fetches are paused outside your working hours. The refresh button still works.")
        }
        lines.append("1-on-1 messages are never read.")
        return lines.joined(separator: "\n")
    }
}

/// Collects where each tab chip is drawn, for drag to reorder.
private struct TabFrames: PreferenceKey {
    static var defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

// MARK: - Settings

/// Edits the collector's config.json, so nobody has to edit a file by hand.
struct SettingsView: View {
    @EnvironmentObject var store: TopicStore
    let onDone: () -> Void
    @State private var s = CollectorSettings()
    @State private var channels: [ChannelInfo] = []

    /// Channels the collector put to sleep, minus the ones you just chose to keep awake.
    private var asleep: Set<String> {
        guard s.sleepQuietChannels else { return [] }
        return Set(store.coverage?.asleep ?? []).subtracting(s.neverSleep)
    }

    private func isRead(_ c: ChannelInfo) -> Bool {
        c.isPrivate ? s.privateChannels.contains(c.name) : !s.muted.contains(c.name)
    }

    private func setRead(_ c: ChannelInfo, _ on: Bool) {
        if c.isPrivate {
            if on { s.privateChannels.insert(c.name) } else { s.privateChannels.remove(c.name) }
        } else {
            if on { s.muted.remove(c.name) } else { s.muted.insert(c.name) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Settings").font(.headline)
            field("Your name in Slack", "For the Me filter. Several names: use commas", $s.myNames)
            field("Your Slack member ID", "U... from your Slack profile, Copy member ID. Finds @-mentions of you", $s.mySlackID)
            field("Slack workspace", "acme for acme.slack.com: cards then open the exact message", $s.slackWorkspace)
            field("Jira site", "https://acme.atlassian.net: ticket keys become links", $s.jiraSite)
            field("Jira connector", "For ticket status, for example claude_ai_Atlassian_Rovo. Empty: off", $s.jiraServer)
            field("Group chats to read", "Exact names, with commas. Empty: none. 1-on-1 chats are never read", $s.groupChats)

            Picker("Model", selection: $s.modelProvider) {
                Text("Claude").tag("claude")
                Text("Another model, also a local one").tag("openai_compatible")
            }
            .font(.caption)
            if s.modelProvider == "claude" {
                Picker("Slack is read by", selection: $s.source) {
                    Text("Claude's Slack connector").tag("claude")
                    Text("This Mac, with my Slack token").tag("slack_api")
                }
                .font(.caption)
            } else {
                field("Model address", "For example http://localhost:11434/v1 (Ollama). Must be https, or http on localhost", $s.modelBaseURL)
                field("Model name", "For example llama3.1 or gpt-4o-mini", $s.modelName)
            }
            if s.modelProvider != "claude" || s.source == "slack_api" {
                Text("Slack is then read on this Mac with your own Slack token. Store it once with `make slack-token` in the project folder"
                     + (s.modelProvider != "claude" ? ", and a provider key, if it needs one, with `make model-key`." : ".")
                     + " The app never sees these: they stay in your Keychain.")
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            Text("Categories").font(.caption).bold()
            ForEach($s.categories) { $c in
                HStack(spacing: 6) {
                    TextField("Name", text: $c.name).font(.caption).frame(width: 90)
                    TextField("What belongs in it, in a few words",
                              text: Binding(get: { c.about ?? "" }, set: { c.about = $0 })).font(.caption)
                    Toggle("Urgent", isOn: Binding(get: { c.urgent == true }, set: { c.urgent = $0 })).font(.caption)
                        .help("Urgent categories drive the notifications and rank higher in Today")
                    Button { s.categories.removeAll { $0.id == c.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).help("Remove this category")
                }
            }
            HStack {
                Button("Add category") { s.categories.append(CategoryInfo(name: "", about: "", urgent: false)) }
                    .disabled(s.categories.count >= 8)
                Button("Back to the defaults") { s.categories = CategoryInfo.builtin }
                Spacer()
            }
            .controlSize(.small)
            Text("The collector sorts each new topic into one of these, by your description. A change applies to topics read from then on: older topics keep the category they had.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)

            Toggle("Fetch from Slack in the background, every 20 minutes",
                   isOn: Binding(get: { store.backgroundFetch }, set: store.setBackgroundFetch))
                .help("Off: nothing is read from Slack. On: the first fetch starts right away")
            Toggle("Fetch only during working hours", isOn: $s.workingHoursOnly)
            if s.workingHoursOnly {
                HStack(spacing: 4) {
                    ForEach(Array(["Mo", "Tu", "We", "Th", "Fr", "Sa", "Su"].enumerated()), id: \.offset) { i, day in
                        Toggle(day, isOn: Binding(get: { s.activeDays.contains(i + 1) },
                                                  set: { if $0 { s.activeDays.insert(i + 1) } else { s.activeDays.remove(i + 1) } }))
                            .toggleStyle(.button).controlSize(.small)
                    }
                    Spacer()
                    TextField("08:00", text: $s.activeFrom).font(.caption).frame(width: 52)
                    Text("to").font(.caption)
                    TextField("19:00", text: $s.activeTo).font(.caption).frame(width: 52)
                }
                Text("Outside these hours nothing is fetched and nothing is spent. The refresh button always works, and the first fetch of the day catches up on the night.")
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Picker("Logs for investigations", selection: $s.investigateCloud) {
                Text("None").tag("")
                ForEach(CloudProvider.all, id: \.id) { Text($0.name).tag($0.id) }
            }
            .help("Where the Investigate button may read logs, with the provider's own command line tool and your login. Read only")
            if let c = CloudProvider.all.first(where: { $0.id == s.investigateCloud }) {
                Text(c.path == nil
                     ? "The \(c.tool) tool is not installed on this Mac, so logs cannot be read."
                     : "Uses the \(c.tool) tool with your own login. The app checks the login when it starts and offers to sign in when it has ended.")
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Let quiet channels sleep", isOn: $s.sleepQuietChannels)
            Text("A channel with nothing new is read less and less often, up to every 4 hours. With no topic for a week it sleeps: checked once a day, and it wakes by itself when it has news.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)

            HStack {
                Text("Channels to read").font(.caption).bold()
                Spacer()
                if !asleep.isEmpty {
                    Text("\(asleep.count) asleep").font(.caption).foregroundColor(.secondary)
                    Button("Keep all awake") { s.neverSleep.formUnion(asleep) }.controlSize(.small)
                        .help("These channels are read normally again and never go to sleep")
                }
            }
            if channels.isEmpty {
                Text("The channel list appears here after the first fetch from Slack.")
                    .font(.caption).foregroundColor(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(channels) { c in
                            HStack(spacing: 6) {
                                Toggle(isOn: Binding(get: { isRead(c) }, set: { setRead(c, $0) })) {
                                    Label("#" + c.name, systemImage: c.isPrivate ? "lock" : "number").font(.caption)
                                }
                                if asleep.contains(c.name) {
                                    Label("asleep", systemImage: "moon.zzz").font(.caption2).foregroundColor(.secondary)
                                    Button("Keep awake") { s.neverSleep.insert(c.name) }
                                        .controlSize(.mini).help("Read this channel normally again. It never goes to sleep")
                                } else if s.neverSleep.contains(c.name) {
                                    Button { s.neverSleep.remove(c.name) } label: {
                                        Label("kept awake", systemImage: "sun.max").font(.caption2)
                                    }
                                    .buttonStyle(.plain).foregroundColor(.secondary)
                                    .help("This channel never goes to sleep. Click to let it sleep again when it is quiet")
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 130)
                Text("A private channel (lock) is read only when ticked. Public channels are read unless you untick them.")
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            Toggle("Launch at login", isOn: Binding(get: { store.launchAtLogin }, set: store.setLaunchAtLogin))
            Toggle("Notify me about new topics in an urgent category, and ones still raised after an hour",
                   isOn: Binding(get: { store.notify }, set: store.setNotify))
            Menu("Add a set of tabs") {
                Button("One tab per category") { store.addTabs(RadarTab.perCategory(TopicStore.tidy(s.categories))) }
                Button("One tab per channel family (team-, proj-, ...)") {
                    store.addTabs(TopicStore.familyTabs(channels.filter(isRead).map(\.name)))
                }
            }
            .fixedSize()

            HStack {
                Text("Channel and Jira changes apply at the next fetch.").font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("Cancel", action: onDone).keyboardShortcut(.cancelAction)
                Button("Save") { if store.saveSettings(s) { onDone() } }.keyboardShortcut(.defaultAction)
            }
        }
        .toggleStyle(.checkbox)
        .textFieldStyle(.roundedBorder)
        .padding(14)
        .frame(width: 460)
        .onAppear {
            s = store.loadSettings()
            channels = store.slackChannels()
        }
    }

    private func field(_ title: String, _ hint: String, _ text: Binding<String>) -> some View {
        HStack {
            Text(title).font(.caption).frame(width: 110, alignment: .leading)
            TextField(hint, text: text).font(.caption).help(hint)
        }
    }
}

// MARK: - Tab editor

/// Popover to create or edit a custom tab.
struct TabEditor: View {
    @EnvironmentObject var store: TopicStore
    @State var tab: RadarTab
    let channels: [String]
    let isNew: Bool
    let onSave: (RadarTab) -> Void
    let onDelete: () -> Void
    let onCancel: () -> Void
    @State private var keywordText = ""
    @State private var excludeText = ""
    @State private var prefixText = ""

    /// Channels with topics now, plus any already picked that currently have none.
    private var allChannels: [String] { Array(Set(channels + tab.channels)).sorted() }
    private var name: String { tab.name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(isNew ? "New tab" : "Edit tab").font(.headline)
            TextField("Name, for example Billing", text: $tab.name)
            TextField("Keywords, separated by commas (optional)", text: $keywordText)
            TextField("Never show topics mentioning (optional)", text: $excludeText)
            Picker("Category", selection: Binding(get: { tab.category ?? "" },
                                                  set: { tab.category = $0.isEmpty ? nil : $0 })) {
                Text("Any").tag("")
                ForEach(store.categories) { Text($0.name).tag($0.name) }
                // A tab can still point at a category that was renamed or removed.
                if let c = tab.category, !store.categories.contains(where: { $0.name == c }) {
                    Text(c + " (no longer a category)").tag(c)
                }
            }
            Toggle("Only here: hide its topics from the plain Tech and Company tabs", isOn: $tab.exclusive)
                .font(.caption)
            TextField("Channels starting with, for example team-, proj-", text: $prefixText)
            Text("Or pick channels. With no channel rule, every channel counts.")
                .font(.caption).foregroundColor(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(allChannels, id: \.self) { channel in
                        Toggle("#" + channel, isOn: Binding(
                            get: { tab.channels.contains(channel) },
                            set: { on in
                                if on { tab.channels.append(channel) } else { tab.channels.removeAll { $0 == channel } }
                            }))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 120)
            Text("A topic shows here when every rule you filled in holds. Empty rules are ignored.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if !isNew { Button("Delete", role: .destructive, action: onDelete) }
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Save") {
                    tab.name = name
                    tab.keywords = splitWords(keywordText)
                    tab.exclude = splitWords(excludeText)
                    tab.prefixes = splitWords(prefixText)
                    onSave(tab)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(14)
        .frame(width: 320)
        .onAppear {
            keywordText = tab.keywords.joined(separator: ", ")
            excludeText = tab.exclude.joined(separator: ", ")
            prefixText = tab.prefixes.joined(separator: ", ")
        }
    }
}

/// "a, b ,, c" becomes ["a", "b", "c"].
func splitWords(_ text: String) -> [String] {
    text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
}

/// Popover to manage the folder keywords: add, rename and delete. Changes apply at once.
struct FolderEditor: View {
    @EnvironmentObject var store: TopicStore
    let onDone: () -> Void
    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Folders").font(.headline)
            if store.folders.isEmpty {
                Text("No folders yet.").font(.caption).foregroundColor(.secondary)
            }
            ForEach(Array(store.folders.enumerated()), id: \.offset) { index, name in
                HStack {
                    Image(systemName: "folder").foregroundColor(.secondary)
                    TextField("Keyword", text: Binding(
                        get: { name }, set: { store.renameFolder(at: index, to: $0) }))
                    Button { store.deleteFolder(at: index) } label: { Image(systemName: "trash") }
                        .buttonStyle(.plain).help("Delete this folder. The topics stay")
                }
            }
            HStack {
                TextField("New folder keyword, for example billing", text: $newName).onSubmit(add)
                Button("Add", action: add).disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Text("In Active, Answered and Quiet, topics that mention a keyword (in the channel name, title, summary or debate) are collected in a folder with that name. A folder shows when two or more topics match. A topic goes in the first folder that matches.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done", action: onDone).keyboardShortcut(.defaultAction)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(14)
        .frame(width: 320)
    }

    private func add() {
        store.addFolder(newName)
        newName = ""
    }
}

// MARK: - Topic card

struct TopicCard: View {
    @EnvironmentObject var store: TopicStore
    let topic: Topic
    /// Catch-up mode: the summary shows under the title without opening the card.
    let brief: Bool
    @State private var open: Bool

    init(topic: Topic, brief: Bool = false) {
        self.topic = topic
        self.brief = brief
        // SRE_RADAR_EXPAND=<topic id> starts one card open. Used by `make snapshot`.
        _open = State(initialValue: topic.id == ProcessInfo.processInfo.environment["SRE_RADAR_EXPAND"])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.easeInOut(duration: 0.18)) { open.toggle() } } label: { row }
                .buttonStyle(.plain)
                .help(open ? "Click to collapse" : "Click to see the summary and the debate point by point")
            if open {
                details
            } else if brief, let s = topic.summary, !s.isEmpty {
                Text(s).font(.system(size: 12)).foregroundColor(ink.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, 19)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(card))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(store.isNew(topic) ? topic.kind.color.opacity(0.6) : Color.clear, lineWidth: 1)
        )
        .contextMenu {
            Button("Snooze for 1 hour") { store.hide(topic, until: Date().addingTimeInterval(3600)) }
            Button("Snooze until tomorrow") { store.hide(topic, until: Date().addingTimeInterval(86_400)) }
            Button("Hide until it changes") { store.hide(topic, until: nil) }
            if let url = topic.slackURL {
                Divider()
                Button("Open in Slack") { NSWorkspace.shared.open(url) }
            }
        }
    }

    private var row: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(topic.kind.color).frame(width: 9, height: 9).padding(.top, 5)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 6) {
                    Text(topic.title ?? "(untitled)")
                        .font(.system(size: 13, weight: .semibold, design: textDesign)).foregroundColor(ink)
                        .multilineTextAlignment(.leading).lineLimit(open ? 4 : 2)
                    Spacer(minLength: 0)
                    // The status as a word: the dot's colour alone is hard to tell apart in some themes.
                    Text(topic.kind.label).font(.system(size: 10, weight: .semibold, design: textDesign))
                        .foregroundColor(ink).lineLimit(1).fixedSize()
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(topic.kind.color.opacity(0.28)))
                        .help(topic.kind.meaning)
                }
                HStack(spacing: 6) {
                    pill("#" + (topic.channel ?? "?"))
                    if let c = topic.category { pill(c) }
                    if let n = topic.firedCount, n > 1 {
                        pill("fired \(n)x").help("This alert opened \(n) times since it first showed up here")
                    }
                    if store.isMine(topic) {
                        Image(systemName: "at").font(.system(size: 9, weight: .bold)).foregroundColor(Theme.current.debating)
                            .help("You were tagged or named in this topic")
                    }
                    // A ticket created from here shows at once, before the collector's next run.
                    let made = store.actions[topic.id]?.created?.key
                    let keys = (topic.jira ?? []) + (made.map { k in (topic.jira ?? []).contains(k) ? [] : [k] } ?? [])
                    // A closed card shows three keys at most, so the row does not get squeezed.
                    ForEach(open ? keys : Array(keys.prefix(3)), id: \.self) { jiraPill($0) }
                    if !open, keys.count > 3 { pill("+\(keys.count - 3)") }
                    Text(age).font(.system(size: 10, design: textDesign)).foregroundColor(dim)
                    if store.isNew(topic) {
                        Text("NEW").font(.system(size: 9, weight: .heavy)).foregroundColor(topic.kind.color)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let s = topic.summary, !s.isEmpty {
                Text(s).font(.system(size: 12)).foregroundColor(ink.opacity(0.85))
            }
            statusTrail
            // The resolution steps come before the timeline: a long timeline would bury them.
            TopicActionsView(topic: topic)
            if let tl = topic.timeline, !tl.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(tl.enumerated()), id: \.element.id) { idx, p in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(spacing: 0) {
                                Circle().fill(topic.kind.color.opacity(0.9)).frame(width: 6, height: 6).padding(.top, 5)
                                if idx < tl.count - 1 {
                                    Rectangle().fill(ink.opacity(0.12)).frame(width: 1)
                                }
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(p.who)  ·  \(shortTime(p.ts))")
                                    .font(.system(size: 10, weight: .medium, design: textDesign)).foregroundColor(dim)
                                Text(p.point).font(.system(size: 12)).foregroundColor(ink.opacity(0.9))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.bottom, 8)
                        }
                        .fixedSize(horizontal: false, vertical: true)  // line spans the full row height
                    }
                }
            }
            if let tagged = topic.tagged, !tagged.isEmpty {
                Text("Tagged: " + tagged.joined(separator: ", "))
                    .font(.system(size: 11)).foregroundColor(dim)
            }
            if let url = topic.slackURL {
                Link(destination: url) {
                    Label("Open in Slack", systemImage: "arrow.up.right.square").font(.system(size: 11, weight: .semibold))
                }
                .foregroundColor(topic.kind.color)
                .help("Open the original thread in Slack")
            }
        }
    }

    private var statusTrail: some View {
        let log = Array((topic.statusLog ?? []).suffix(5))  // the last 5 fit the panel width
        return HStack(spacing: 4) {
            ForEach(Array(log.enumerated()), id: \.offset) { idx, c in
                if idx > 0 { Image(systemName: "chevron.right").font(.system(size: 8)).foregroundColor(dim) }
                Text(c.status).font(.system(size: 10, weight: .semibold, design: textDesign))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill((Topic.Kind(rawValue: c.status) ?? .debating).color.opacity(0.25)))
                    .foregroundColor(ink)
            }
        }
    }

    /// A Jira key. A link to the ticket when the Jira site is known. With a known ticket
    /// status it gets a dot (grey to do, amber in progress, green done), and the status
    /// in words when the card is open.
    @ViewBuilder private func jiraPill(_ key: String) -> some View {
        let info = store.jiraStatus[key]
        let url = Topic.jiraURL(key, base: store.jiraBase)
        let label = HStack(spacing: 4) {
            if let info { Circle().fill(jiraColor(info)).frame(width: 6, height: 6) }
            Text(open && info != nil ? "\(key) · \(info!.status)" : key).underline(url != nil)
                .font(.system(size: 10, weight: .medium, design: textDesign)).lineLimit(1).fixedSize()
        }
        if let url {
            Link(destination: url) {
                label.foregroundColor(ink)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(ink.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .help("Open \(key) in Jira" + (info.map { ". Status: " + $0.status } ?? ""))
        } else {
            label.foregroundColor(dim)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(Capsule().fill(ink.opacity(0.07)))
        }
    }

    private func jiraColor(_ info: JiraInfo) -> Color {
        switch info.category {
        case "done": return Theme.current.answered
        case "new": return Theme.current.quiet
        default: return Theme.current.debating
        }
    }

    private func pill(_ text: String) -> some View {
        Text(text).font(.system(size: 10, weight: .medium, design: textDesign)).foregroundColor(dim)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(ink.opacity(0.07)))
    }

    private var age: String {
        RelativeDateTimeFormatter().localizedString(for: topic.lastActivity, relativeTo: Date())
    }

    private func shortTime(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "d MMM HH:mm"
        return f.string(from: d)
    }
}
