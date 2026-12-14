import Foundation

/// Makes the app work when it is only double-clicked: no `make` and no terminal.
///
/// The collector (Python files and prompts) ships inside the app, in Resources/collector.
/// At launch it is copied into the data folder. The background schedule is a launchd job
/// that the user switches on in the settings: the app never starts reading Slack by itself.
enum SelfInstall {
    static let label = "com.sre-radar.collector"
    static let intervalSeconds = 20 * 60

    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    static var dataDir: URL { home.appendingPathComponent("Library/Application Support/SRERadar") }
    static var agentURL: URL { home.appendingPathComponent("Library/LaunchAgents/\(label).plist") }
    private static var domain: String { "gui/\(getuid())" }

    /// Off for snapshots and for test data folders (SRE_RADAR_DATA), which must stay untouched.
    private static var enabled: Bool {
        !TopicStore.isSnapshot && ProcessInfo.processInfo.environment["SRE_RADAR_DATA"] == nil
    }

    private static var bundled: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("collector"),
              FileManager.default.fileExists(atPath: url.appendingPathComponent("collect.py").path) else { return nil }
        return url
    }

    /// Copies the collector that ships in the app into the data folder, file by file, when it
    /// differs. So a newer app also brings its newer collector. Your config is never replaced.
    static func installCollector() {
        guard enabled, let source = bundled else { return }
        let fm = FileManager.default
        let target = dataDir.appendingPathComponent("collector")
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        for file in (try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) ?? []
        where ["py", "md"].contains(file.pathExtension) {
            guard let data = try? Data(contentsOf: file) else { continue }
            let destination = target.appendingPathComponent(file.lastPathComponent)
            if (try? Data(contentsOf: destination)) != data { try? data.write(to: destination, options: .atomic) }
        }
        let config = dataDir.appendingPathComponent("config.json")
        if !fm.fileExists(atPath: config.path) {
            try? fm.copyItem(at: source.appendingPathComponent("config.example.json"), to: config)
        }
    }

    @discardableResult
    private static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// true when the background job is loaded. Call off the main thread.
    static var isScheduled: Bool { launchctl(["print", "\(domain)/\(label)"]) == 0 }

    /// The same job that `make start` installs.
    private static var jobDescription: [String: Any] {
        let log = dataDir.appendingPathComponent("collector.log").path
        return [
            "Label": label,
            "ProgramArguments": ["/usr/bin/python3", dataDir.appendingPathComponent("collector/collect.py").path],
            "StartInterval": intervalSeconds,
            "RunAtLoad": true,
            "ProcessType": "Background",
            "StandardOutPath": log,
            "StandardErrorPath": log,
            "EnvironmentVariables": ["PATH": "\(home.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"],
        ]
    }

    /// Switches the background schedule on or off. Returns an error text, or nil when it worked.
    /// Call off the main thread: it waits for launchd.
    static func schedule(_ on: Bool) -> String? {
        guard enabled else { return "Not available with a test data folder." }
        launchctl(["bootout", "\(domain)/\(label)"])
        guard on else {
            try? FileManager.default.removeItem(at: agentURL)
            return nil
        }
        installCollector()
        do {
            try FileManager.default.createDirectory(at: agentURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            // An existing job file is kept: it can hold an interval you chose with `make start`.
            if !FileManager.default.fileExists(atPath: agentURL.path) {
                let data = try PropertyListSerialization.data(fromPropertyList: jobDescription, format: .xml, options: 0)
                try data.write(to: agentURL, options: .atomic)
            }
        } catch {
            return "Cannot write the background job: \(error.localizedDescription)"
        }
        // Unloading the old job is not instant: retry the load for a few seconds.
        for _ in 0..<5 {
            if launchctl(["bootstrap", domain, agentURL.path]) == 0 { return nil }
            Thread.sleep(forTimeInterval: 1)
        }
        return isScheduled ? nil : "macOS did not accept the background job."
    }
}
