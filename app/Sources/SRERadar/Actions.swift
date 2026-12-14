import SwiftUI

// What you can do with one topic, on request: draft a Jira ticket, create it, investigate.
// The work is done by collector/actions.py. It stores its result in <data>/actions/, one file
// per topic, and this file shows it. Nothing here runs by itself: every run starts with a click.

struct IssueRef: Codable, Hashable, Identifiable {
    let key: String
    var summary: String?
    var status: String?
    var why: String?
    var id: String { key }
}

struct TicketDraft: Codable, Hashable {
    var at: String?
    var project: String?
    var existing: [IssueRef]?
    var related: [IssueRef]?
    var epics: [IssueRef]?
    var epic: String?
    var type: String?
    var title: String?
    var labels: [String]?
    var components: [String]?
    var description: String?
    var costUsd: Double?
}

struct Investigation: Codable, Hashable {
    var at: String?
    var text: String?
    var costUsd: Double?
    var seconds: Int?
    var model: String?
}

struct CreatedTicket: Codable, Hashable {
    let key: String
    var mode: String?
}

struct ActionError: Codable, Hashable {
    var kind: String?
    var message: String?
}

struct TopicActions: Codable, Hashable {
    let topicId: String
    var ticket: TicketDraft?
    var investigation: Investigation?
    var created: CreatedTicket?
    var error: ActionError?
}

/// A cloud provider whose logs an investigation may read, through its own command line tool.
/// The app only asks the tool whether it is signed in, and starts its sign-in. It never sees
/// a password or a token: the tool stores the login itself.
struct CloudProvider: Hashable {
    let id: String
    let name: String
    let tool: String
    /// Succeeds only when the tool can reach the cloud with the stored login.
    let check: [String]
    /// Opens the provider's sign-in page in the browser.
    let signIn: [String]

    static let all = [
        CloudProvider(id: "gcloud", name: "Google Cloud", tool: "gcloud",
                      check: ["auth", "print-access-token", "--quiet"], signIn: ["auth", "login"]),
        CloudProvider(id: "aws", name: "AWS", tool: "aws",
                      check: ["sts", "get-caller-identity"], signIn: ["sso", "login"]),
        CloudProvider(id: "azure", name: "Azure", tool: "az",
                      check: ["account", "get-access-token"], signIn: ["login"]),
    ]

    var path: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin", "/usr/local/bin", home + "/google-cloud-sdk/bin", home + "/.local/bin", "/usr/bin"]
            .map { $0 + "/" + tool }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func process(_ args: [String]) -> Process? {
        guard let path else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = [(path as NSString).deletingLastPathComponent, "/opt/homebrew/bin", "/usr/local/bin",
                       "/usr/bin", "/bin"].joined(separator: ":")
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        // The check can print a token: its output is thrown away, never read or stored.
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        return p
    }
}

enum CloudLogin: Equatable { case unknown, missingTool, signedOut, signingIn, signedIn }

extension TopicStore {
    /// Asks the cloud tool whether its login still works. Runs at startup, after a settings
    /// change and after a sign-in. It opens nothing: the banner offers the sign-in.
    func checkCloud() {
        if let fake = ProcessInfo.processInfo.environment["SRE_RADAR_CLOUD"] {
            cloud = CloudProvider.all.first   // for snapshot checks only: out or in
            cloudLogin = fake == "out" ? .signedOut : .signedIn
            return
        }
        guard !Self.isSnapshot else { return }
        let id = (try? Data(contentsOf: dataFolder.appendingPathComponent("config.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["investigate_cloud"] as? String
        cloud = CloudProvider.all.first { $0.id == id }
        guard let cloud, cloudLogin != .signingIn else {
            if cloud == nil { cloudLogin = .unknown }
            return
        }
        guard let p = cloud.process(cloud.check) else { cloudLogin = .missingTool; return }
        DispatchQueue.global().async {
            guard (try? p.run()) != nil else { return }
            // No answer in 30 seconds (no network, a prompt): stop asking, state stays unknown.
            DispatchQueue.global().asyncAfter(deadline: .now() + 30) { if p.isRunning { p.terminate() } }
            p.waitUntilExit()
            let ok = p.terminationStatus == 0, stopped = p.terminationReason == .uncaughtSignal
            DispatchQueue.main.async {
                guard self.cloudLogin != .signingIn, self.cloud == cloud else { return }
                self.cloudLogin = stopped ? .unknown : (ok ? .signedIn : .signedOut)
            }
        }
    }

    /// Opens the cloud provider's sign-in page in your browser and waits for you to finish there.
    func cloudSignIn() {
        guard let cloud, cloudLogin != .signingIn, let p = cloud.process(cloud.signIn) else { return }
        p.terminationHandler = { _ in
            DispatchQueue.main.async {
                self.cloudProcess = nil
                self.cloudLogin = .unknown
                self.checkCloud()
            }
        }
        guard (try? p.run()) != nil else { return }
        cloudProcess = p
        cloudLogin = .signingIn
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak p] in
            if let p, p.isRunning { p.terminate() }
        }
    }

    func cancelCloudSignIn() { cloudProcess?.terminate() }

    private var actionsFolder: URL { dataFolder.appendingPathComponent("actions") }

    /// Reads every stored result, and whether tickets and investigations are set up in config.json.
    func loadActions() {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var found: [String: TopicActions] = [:]
        var files: [String: URL] = [:]
        for url in (try? FileManager.default.contentsOfDirectory(at: actionsFolder, includingPropertiesForKeys: nil)) ?? []
        where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url), let a = try? decoder.decode(TopicActions.self, from: data) else { continue }
            found[a.topicId] = a
            files[a.topicId] = url
        }
        actions = found
        actionFiles = files
        let config = (try? Data(contentsOf: dataFolder.appendingPathComponent("config.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
        func text(_ key: String) -> String { (config[key] as? String ?? "").trimmingCharacters(in: .whitespaces) }
        ticketsSetUp = !text("ticket_project").isEmpty && !text("jira_server").isEmpty && !text("jira_base_url").isEmpty
        investigateSetUp = !((config["investigate_dirs"] as? [Any]) ?? []).isEmpty
    }

    /// Starts one action for a topic: "ticket", "create", "comment" or "investigate".
    func runAction(_ kind: String, topic: Topic, extra: [String] = []) {
        guard runningActions[topic.id] == nil else { return }
        let script = dataFolder.appendingPathComponent("collector/actions.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            lastError = "This needs the newest collector. Install the app again."
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [script.path, kind, topic.id] + extra
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let id = topic.id
        p.terminationHandler = { _ in
            DispatchQueue.main.async {
                self.runningActions[id] = nil
                self.loadActions()
            }
        }
        guard (try? p.run()) != nil else { return }
        runningActions[id] = kind
    }

    /// Saves what you changed in the draft, so the create step uses your text.
    /// The collector checks every field again before anything goes to Jira.
    func saveDraft(_ topicID: String, title: String, description: String, epic: String, type: String) {
        guard let url = actionFiles[topicID], let data = try? Data(contentsOf: url),
              var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var ticket = root["ticket"] as? [String: Any] else { return }
        ticket["title"] = title
        ticket["description"] = description
        ticket["epic"] = epic
        ticket["type"] = type
        root["ticket"] = ticket
        guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted]) else { return }
        try? out.write(to: url, options: .atomic)
    }
}

private var ink: Color { Theme.current.ink }
private var dim: Color { Theme.current.dim }
private var textDesign: Font.Design { Theme.current.mono ? .monospaced : .rounded }

/// The resolution steps of one topic, shown in the open card under its timeline.
struct TopicActionsView: View {
    @EnvironmentObject var store: TopicStore
    let topic: Topic
    @State private var title = ""
    @State private var text = ""
    @State private var epic = ""
    @State private var type = "Task"
    @State private var loadedDraft: String?
    @State private var confirmCreate = false
    @State private var commentOn: IssueRef?
    @State private var showInvestigation = true

    private var actions: TopicActions? { store.actions[topic.id] }
    private var running: String? { store.runningActions[topic.id] }

    var body: some View {
        if store.ticketsSetUp || store.investigateSetUp {
            VStack(alignment: .leading, spacing: 8) {
                steps
                buttons
                if let e = actions?.error, running == nil, let m = e.message {
                    Label(m, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11))
                        .foregroundColor(Theme.current.raised).fixedSize(horizontal: false, vertical: true)
                }
                if let c = actions?.created {
                    created(c)
                } else if let d = actions?.ticket {
                    draft(d)
                }
                if let i = actions?.investigation { investigation(i) }
            }
            .padding(.top, 4)
            .onAppear { sync() }
            .onChange(of: actions?.ticket?.at) { _ in sync() }
        }
    }

    /// Detected, Ticket, Investigated: the steps from left to right. A filled step is done.
    private var steps: some View {
        HStack(spacing: 4) {
            step("Detected", done: true)
            arrow
            step(actions?.created.map { $0.mode == "comment" ? "Added to \($0.key)" : "Ticket \($0.key)" }
                 ?? (actions?.ticket != nil ? "Ticket drafted" : "Ticket"),
                 done: actions?.created != nil, half: actions?.ticket != nil)
            arrow
            step("Investigated", done: actions?.investigation != nil)
        }
    }

    private var arrow: some View {
        Image(systemName: "chevron.right").font(.system(size: 8)).foregroundColor(dim)
    }

    private func step(_ name: String, done: Bool, half: Bool = false) -> some View {
        HStack(spacing: 3) {
            Image(systemName: done ? "checkmark.circle.fill" : (half ? "circle.lefthalf.filled" : "circle"))
                .font(.system(size: 9))
            Text(name).font(.system(size: 10, weight: .semibold, design: textDesign))
        }
        .foregroundColor(done || half ? ink : dim)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(Capsule().fill(ink.opacity(done ? 0.14 : 0.06)))
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if let running {
                ProgressView().controlSize(.small)
                Text(Self.busyText[running] ?? "Working").font(.system(size: 11)).foregroundColor(dim)
            } else {
                if store.ticketsSetUp, actions?.created == nil {
                    Button(actions?.ticket == nil ? "Draft a ticket" : "Draft again") {
                        store.runAction("ticket", topic: topic)
                    }
                    .help("Looks in Jira for an existing ticket and the right epic, then writes a draft. Creates nothing. About 1 minute and $0.30")
                }
                if store.investigateSetUp, store.cloudLogin == .signedOut, let cloud = store.cloud {
                    Button("Sign in to \(cloud.name)") { store.cloudSignIn() }
                        .help("Investigations read logs with the \(cloud.tool) tool, and its login has ended. Opens the sign-in page in your browser")
                } else if store.investigateSetUp {
                    Button(actions?.investigation == nil ? "Investigate" : "Investigate again") {
                        store.runAction("investigate", topic: topic)
                    }
                    .help("Reads logs and code and writes the most likely cause. Read only. Takes minutes and costs more than a summary")
                }
            }
        }
        .controlSize(.small)
    }

    private static let busyText = [
        "ticket": "Looking in Jira for an existing ticket and an epic. About a minute",
        "create": "Creating the ticket in Jira",
        "comment": "Adding the comment in Jira",
        "investigate": "Reading logs and code. This takes a few minutes",
    ]

    // MARK: Ticket draft

    private func sync() {
        guard let d = actions?.ticket, loadedDraft != d.at else { return }
        loadedDraft = d.at
        title = d.title ?? ""
        text = d.description ?? ""
        epic = d.epic ?? ""
        type = d.type ?? "Task"
    }

    private func draft(_ d: TicketDraft) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let existing = d.existing ?? []
            if existing.isEmpty {
                Label("No ticket about the same problem was found in Jira", systemImage: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium)).foregroundColor(dim)
            } else {
                Label("There may be a ticket for this already", systemImage: "exclamationmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.current.debating)
                ForEach(existing) { issueRow($0) }
            }
            if let related = d.related, !related.isEmpty {
                Text("Related tickets").font(.system(size: 10, weight: .semibold, design: textDesign)).foregroundColor(dim)
                ForEach(related) { issueRow($0) }
            }
            Divider().opacity(0.4)
            HStack(spacing: 10) {
                Picker("Epic", selection: $epic) {
                    Text("No epic").tag("")
                    ForEach(d.epics ?? []) { e in Text("\(e.key)  \(e.summary ?? "")").tag(e.key) }
                }
                .frame(maxWidth: 360)
                Picker("Type", selection: $type) {
                    ForEach(["Bug", "Story", "Task"], id: \.self) { Text($0).tag($0) }
                }
                .frame(width: 130)
            }
            .font(.system(size: 11)).controlSize(.small)
            if let why = (d.epics ?? []).first(where: { $0.key == epic })?.why, !why.isEmpty {
                Text(why).font(.system(size: 10)).foregroundColor(dim).fixedSize(horizontal: false, vertical: true)
            }
            TextField("Title", text: $title).textFieldStyle(.roundedBorder).font(.system(size: 12, weight: .semibold))
            TextEditor(text: $text).font(.system(size: 11, design: .monospaced))
                .frame(height: 170).scrollContentBackground(.hidden)
                .padding(4).background(RoundedRectangle(cornerRadius: 6).fill(ink.opacity(0.06)))
            let tags = (d.labels ?? []) + (d.components ?? [])
            HStack(spacing: 8) {
                Button("Create in Jira") { confirmCreate = true }
                    .disabled(running != nil || title.trimmingCharacters(in: .whitespaces).isEmpty)
                    .help("Creates this ticket in \(d.project ?? "Jira") with your edits. Asks once more first")
                if !tags.isEmpty {
                    Text(tags.joined(separator: " · ")).font(.system(size: 10)).foregroundColor(dim).lineLimit(1)
                }
                Spacer(minLength: 0)
                if let c = d.costUsd { Text(String(format: "draft $%.2f", c)).font(.system(size: 10)).foregroundColor(dim) }
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).stroke(ink.opacity(0.12)))
        .confirmationDialog("Create this ticket in \(d.project ?? "Jira")?", isPresented: $confirmCreate) {
            Button("Create ticket") {
                store.saveDraft(topic.id, title: title, description: text, epic: epic, type: type)
                store.runAction("create", topic: topic)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(type): \(title)" + (epic.isEmpty ? "" : "\nEpic: \(epic)")
                 + (actions?.investigation != nil ? "\nThe investigation is added, marked as unverified." : ""))
        }
        .confirmationDialog("Add a comment to \(commentOn?.key ?? "")?",
                            isPresented: Binding(get: { commentOn != nil }, set: { if !$0 { commentOn = nil } })) {
            Button("Add comment") {
                if let k = commentOn?.key { store.runAction("comment", topic: topic, extra: [k]) }
                commentOn = nil
            }
            Button("Cancel", role: .cancel) { commentOn = nil }
        } message: {
            Text("A short update about this occurrence, with the Slack link, is added to the ticket. No new ticket is created.")
        }
    }

    private func issueRow(_ i: IssueRef) -> some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    if let url = Topic.jiraURL(i.key, base: store.jiraBase) {
                        Link(i.key, destination: url).font(.system(size: 11, weight: .semibold))
                    } else {
                        Text(i.key).font(.system(size: 11, weight: .semibold)).foregroundColor(ink)
                    }
                    if let s = i.status, !s.isEmpty { Text(s).font(.system(size: 10)).foregroundColor(dim) }
                }
                Text(i.summary ?? "").font(.system(size: 11)).foregroundColor(ink.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
                if let w = i.why, !w.isEmpty {
                    Text(w).font(.system(size: 10)).foregroundColor(dim).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Button("Add as comment") { commentOn = i }.controlSize(.small).disabled(running != nil)
                .help("Adds this occurrence to \(i.key) as a comment, in place of a new ticket")
        }
    }

    private func created(_ c: CreatedTicket) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.seal.fill").foregroundColor(Theme.current.answered)
            Text(c.mode == "comment" ? "Added as a comment to" : "Created").font(.system(size: 11)).foregroundColor(ink)
            if let url = Topic.jiraURL(c.key, base: store.jiraBase) {
                Link(c.key, destination: url).font(.system(size: 11, weight: .semibold))
            } else {
                Text(c.key).font(.system(size: 11, weight: .semibold)).foregroundColor(ink)
            }
        }
    }

    // MARK: Investigation

    private func investigation(_ i: Investigation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { showInvestigation.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(Theme.current.debating)
                    Text("Unverified AI pre-analysis").font(.system(size: 11, weight: .semibold)).foregroundColor(ink)
                    Text(investigationFacts(i)).font(.system(size: 10)).foregroundColor(dim)
                    Spacer(minLength: 0)
                    Image(systemName: showInvestigation ? "chevron.up" : "chevron.down").font(.system(size: 9)).foregroundColor(dim)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Written by an AI model from logs and code. Nobody has checked it: treat it as a lead")
            if showInvestigation {
                Text(markdown(i.text ?? "")).font(.system(size: 11.5)).foregroundColor(ink.opacity(0.92))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.current.debating.opacity(0.08)))
    }

    private func investigationFacts(_ i: Investigation) -> String {
        var parts: [String] = []
        if let s = i.seconds { parts.append(s < 90 ? "\(s) s" : "\(s / 60) min") }
        if let c = i.costUsd { parts.append(String(format: "$%.2f", c)) }
        return parts.joined(separator: " · ")
    }

    /// Bold, code and links are shown; line breaks stay as they are.
    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}
