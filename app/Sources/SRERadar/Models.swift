import Foundation
import SwiftUI

struct TimelinePoint: Codable, Identifiable, Hashable {
    let ts: Date
    let who: String
    let point: String
    var id: String { "\(ts.timeIntervalSince1970)|\(who)|\(point)" }
}

struct StatusChange: Codable, Hashable {
    let at: Date
    let status: String
}

struct Topic: Codable, Identifiable, Hashable {
    let id: String
    var channel: String?
    var category: String?
    var title: String?
    var summary: String?
    var status: String?
    var firstSeen: Date?
    var lastActivity: Date
    /// When the collector last saw a real change. Drives the "NEW" marker.
    var changedAt: Date?
    var timeline: [TimelinePoint]?
    var tagged: [String]?
    var permalink: String?
    var jira: [String]?
    var statusLog: [StatusChange]?
    /// How often an automated alert fired, as counted by the collector.
    var firedCount: Int?
    /// Set by the collector when you wrote in the topic or were mentioned in it.
    var involvesMe: Bool?

    var kind: Kind { Kind(rawValue: status ?? "") ?? .debating }
    var isNoise: Bool { (category ?? "") == "Noise" }

    /// Link to a Jira ticket. Only for a well-formed key (ABC-123) and an https site.
    static func jiraURL(_ key: String, base: String?) -> URL? {
        guard let base, base.hasPrefix("https://"),
              key.range(of: "^[A-Z][A-Z0-9]{1,14}-[0-9]{1,9}$", options: .regularExpression) != nil
        else { return nil }
        return URL(string: base + "/browse/" + key)
    }

    /// Only https links to Slack are clickable. The collector checks this too.
    var slackURL: URL? {
        guard let link = permalink, let url = URL(string: link), url.scheme == "https",
              let host = url.host?.lowercased(), host == "slack.com" || host.hasSuffix(".slack.com")
        else { return nil }
        return url
    }

    enum Kind: String, CaseIterable {
        case raised, debating, answered, recovered, quiet, reopened

        var label: String { rawValue.capitalized }
        /// What the status means, for hover hints.
        var meaning: String {
            switch self {
            case .raised: return "Raised: posted, nobody has really engaged yet"
            case .debating: return "Debating: people are discussing, no outcome yet"
            case .answered: return "Answered: a clear answer, fix or decision was given"
            case .recovered: return "Recovered: an automated alert that closed by itself, nobody had to act"
            case .quiet: return "Quiet: no activity for 48 hours"
            case .reopened: return "Reopened: new activity on a topic that had gone quiet"
            }
        }
        var color: Color {
            switch self {
            case .raised: return Theme.current.raised
            case .debating: return Theme.current.debating
            case .answered: return Theme.current.answered
            case .recovered: return Theme.current.recovered
            case .quiet: return Theme.current.quiet
            case .reopened: return Theme.current.reopened
            }
        }
        var isActive: Bool { self == .raised || self == .debating || self == .reopened }
    }
}

/// A tab: a name plus the rules for what belongs in it. Every rule that is set must hold:
/// - category: the topic has this category (one of the configured ones, SRE, Tech... by default)
/// - channels / prefixes: the topic is in one of the channels, or in a channel whose name
///   starts with one of the prefixes
/// - keywords: the topic mentions one of them
/// - exclude: the topic mentions none of them
struct RadarTab: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String = ""
    var category: String? = nil
    var channels: [String] = []
    var prefixes: [String] = []
    var keywords: [String] = []
    var exclude: [String] = []
    /// "Only here": its topics are hidden from the tabs that only filter by Tech or Company.
    var exclusive = false

    init() {}

    init(name: String, category: String) {
        self.name = name
        self.category = category
    }

    /// One tab per category: what a new install starts with, and a preset in the settings.
    /// They can be edited, moved and deleted like any other.
    static func perCategory(_ categories: [CategoryInfo]) -> [RadarTab] {
        categories.map { RadarTab(name: $0.name, category: $0.name) }
    }

    // Files written by an older version, or by hand, can lack fields: each one is optional on disk.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        category = try c.decodeIfPresent(String.self, forKey: .category)
        channels = try c.decodeIfPresent([String].self, forKey: .channels) ?? []
        prefixes = try c.decodeIfPresent([String].self, forKey: .prefixes) ?? []
        keywords = try c.decodeIfPresent([String].self, forKey: .keywords) ?? []
        exclude = try c.decodeIfPresent([String].self, forKey: .exclude) ?? []
        exclusive = try c.decodeIfPresent(Bool.self, forKey: .exclusive) ?? false
    }

    /// true for a tab like the default Tech tab: a side-channel view that leaves out
    /// topics another tab has claimed with "Only here". SRE always shows everything SRE.
    /// Only the two default names do this: tabs on your own categories always show everything.
    var yieldsToExclusiveTabs: Bool {
        (category == "Tech" || category == "Company") && channels.isEmpty && prefixes.isEmpty && keywords.isEmpty
    }

    func matches(_ t: Topic) -> Bool {
        if let category, t.category != category { return false }
        if !channels.isEmpty || !prefixes.isEmpty {
            let channel = (t.channel ?? "").lowercased()
            let inChannel = channels.contains { $0.lowercased() == channel }
                || prefixes.contains { !$0.isEmpty && channel.hasPrefix($0.lowercased()) }
            if !inChannel { return false }
        }
        if t.mentions(any: exclude) { return false }
        return keywords.isEmpty || t.mentions(any: keywords)
    }
}

extension Topic {
    /// Everything a keyword can match: channel name, title, summary, debate points, Jira keys.
    var searchText: String {
        ([channel ?? "", title ?? "", summary ?? ""] + (timeline ?? []).map(\.point) + (jira ?? []))
            .joined(separator: " ")
    }

    /// true when one of the names was tagged, spoke, or is named in the debate.
    func involves(any names: [String]) -> Bool {
        let people = (tagged ?? []) + (timeline ?? []).flatMap { [$0.who, $0.point] }
        return names.contains { name in
            !name.isEmpty && people.contains { $0.localizedCaseInsensitiveContains(name) }
        }
    }

    func mentions(any words: [String]) -> Bool {
        guard !words.isEmpty else { return false }
        let text = searchText
        return words.contains { text.localizedCaseInsensitiveContains($0) }
    }
}

struct CollectorError: Codable {
    let at: Date?
    let message: String?
}

/// How many of the channels that were due did the last run really read.
struct Coverage: Codable {
    let channelsSelected: Int?
    let channelsDue: Int?
    let channelsRead: Int?
    /// Channels you are a member of (group chats not counted).
    let channelsMember: Int?
    /// Private channels that are not on the allow-list, so never read.
    let privateSkipped: [String]?
    let muted: [String]?
    /// Channels that had more new messages than one run reads.
    let capped: [String]?
    /// Channels with no topic for a week: only checked once a day until they have news.
    let asleep: [String]?
}

/// Status of a Jira ticket, looked up by the collector.
struct JiraInfo: Codable, Hashable {
    let status: String
    /// Jira's own grouping: new, indeterminate (in progress) or done.
    let category: String?
}

/// A topic the user put away: until a time, or until it changes again.
struct HiddenTopic: Codable, Hashable {
    let at: Date
    /// nil means: until the topic changes.
    let until: Date?
}

/// A category the collector sorts topics into. The list lives in config.json, key `categories`.
struct CategoryInfo: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    /// What belongs in it, in a few words. The collector gives this to the model.
    var about: String?
    /// Urgent categories drive the notifications and rank higher in the Today list.
    var urgent: Bool?

    private enum CodingKeys: String, CodingKey { case name, about, urgent }

    /// Used when config.json sets none. Keep in step with DEFAULT_CATEGORIES in collect.py.
    static let builtin = [
        CategoryInfo(name: "SRE", about: "alerts, incidents, bugs, production questions, infra, on-call, deploys, security", urgent: true),
        CategoryInfo(name: "Tech", about: "engineering discussion, tooling, architecture, how-to questions, code review", urgent: false),
        CategoryInfo(name: "Events", about: "something to attend or sign up for: a party, talk, meetup, kickoff, workshop, tournament, course", urgent: false),
        CategoryInfo(name: "Company", about: "announcements, social, company news worth knowing (not an event)", urgent: false),
    ]

    static func sameSet(_ a: [CategoryInfo], _ b: [CategoryInfo]) -> Bool {
        a.map { [$0.name, $0.about ?? "", $0.urgent == true ? "1" : "0"] } == b.map { [$0.name, $0.about ?? "", $0.urgent == true ? "1" : "0"] }
    }
}

struct TopicsFile: Codable {
    var categories: [CategoryInfo]?
    var updatedAt: Date?
    var lastRun: Date?
    var lastError: CollectorError?
    var coverage: Coverage?
    var jiraBaseUrl: String?
    var jiraStatus: [String: JiraInfo]?
    var myNames: [String]?
    var topics: [Topic]
}
