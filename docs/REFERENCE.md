# Sidechannel reference

A small macOS menu bar app that keeps track of what is going on in Slack: SRE alerts, bugs and
questions, tech discussions and company news. It is not Jira. It shows conversations that never
become tickets, so you do not miss anything and can see at a glance where each one stands.

```
 Slack (read only)                                      your Mac
 ┌──────────────┐   every 20 min   ┌───────────────┐   ┌──────────────┐
 │ public       │ ───────────────► │ collector     │──►│ topics.json  │──► menu bar app
 │ channels     │   claude -p      │ (collect.py)  │   │ (local file) │    (SwiftUI)
 └──────────────┘   read tools     └───────────────┘   └──────────────┘
```

The app was first called SRE Radar. Internal names keep that: the data folder
(`~/Library/Application Support/SRERadar`), the scheduled job (`com.sre-radar.collector`) and the
`SRE_RADAR_*` variables. That way a rename never loses data or settings.

## What you get

- A panel that opens as a window when you launch the app. Close it and the app keeps
  running. Open the app again (Spotlight, or `open ~/Applications/Sidechannel.app`) to bring it back.
- Menu bar icon with the number of active topics. Click it to open the same panel. On a crowded
  menu bar the notch can hide this icon, which is why the window exists.
- Topics grouped as **Reopened**, **Active**, **Answered**, **Recovered** and **Quiet**. Click a
  section title to fold it. Each card also shows its status as a word.
- **Tabs** you define yourself: by category, channels, channel name prefix, keywords and excluded
  keywords. Drag a tab to reorder it, right-click to edit or delete it. "Only here" keeps a tab's
  topics out of the plain Tech and Company tabs.
- **Folders**: inside a section, topics that mention a keyword (for example billing) are collected in
  a small folder.
- **Today**, the start screen: one short list of what is open and moved in the last 24 hours,
  topics that involve you first, then reopened, live discussions and open SRE issues. Tick a
  topic off and it stays away from Today until something new happens on it (it stays in its
  tabs). The tabs follow, and **All** is the last tab.
- **Claude sign-in**: the collector works with your Claude login, which has a fixed end date. The
  app checks it at startup and every hour. Signed out at startup: the sign-in page opens in your
  browser by itself, and a fetch starts when you approve. Otherwise a banner with a **Sign in**
  button shows when you are signed out or when the sign-in ends within three days. A long-lived
  `claude setup-token` token does not help: it cannot reach the Slack and Jira connectors.
- **Search**, **Me** (topics where you were tagged or named) and **Catch me up** (only what
  changed since you last pressed Mark seen, with each summary shown).
- Click a topic to see a short summary, the debate point by point, who was tagged, how its status
  changed over time, and a link to the Slack thread. **Jira keys are links**, with the ticket's
  live status as a coloured dot (grey to do, amber in progress, green done).
- Right-click a topic to **snooze** it (1 hour, 1 day) or **hide it until it changes**.
- Optional **notifications**: a new SRE topic, or one that is still Raised after an hour.
- Alerts show how often they fired. The footer shows what the last fetch covered: channels read,
  private channels left out, and a warning when a channel had more messages than one fetch reads.
- 13 colour themes (palette button) and a zoom slider.
- A **Settings** screen (gear button) for the channels to read, your name, Jira, notifications
  and launch at login. It opens by itself on a first run. No file editing needed.

### How "state" works

Conversations rarely end with a clear "resolved", so the app does not pretend they do.

| State | Meaning | Decided by |
|---|---|---|
| Raised | Posted, nobody engaged yet | the model |
| Debating | People are discussing, no clear outcome | the model |
| Answered | A clear answer, fix or decision was given | the model |
| Recovered | An automated alert that closed by itself, nobody had to act. Not counted as active | the model |
| Quiet | No activity for 48 hours | a fixed rule (time) |
| Reopened | New message after it went Quiet | a fixed rule |

A reopened topic follows the model again (Debating, Answered) once the discussion continues.
Owners are not guessed. The app only shows who was explicitly tagged.

## Privacy and safety

- **Read only.** Claude gets three Slack tools in total: list channels (for the daily channel
  list), read channel and read thread (for the batches). See `DISCOVERY_TOOLS` and `BATCH_TOOLS`
  in `collector/collect.py`. Posting, drafting and private search are blocked by name
  (`BLOCKED_TOOLS`). Every other tool on your account needs a permission that a headless run
  cannot give, so it is denied.
- **Jira, optional and read only.** With `jira_server` set, one extra call per hour gets a single
  Jira search tool and asks for the status of the ticket keys named in topics, nothing else. Keys
  are checked against a fixed pattern before they go into the query. Leave `jira_server` empty
  to keep Jira out of it; the keys are then still links.
- **No shell, no files.** The only built-in tool is `ToolSearch`, which loads the Slack tool
  definitions. Your personal Claude settings (hooks, plugins, allow rules) are not loaded.
- **The code chooses the channels, not the model.** All public channels you are in are read,
  minus `mute_channels`. A private channel is read only if you name it in `private_channels`.
  Each Claude call gets a fixed list of channel ids, and topics it returns for any other channel
  are dropped. `make dry-run` shows exactly what would be read and what is never read.
- **No DMs.** The channel list call asks for public and private channels only, never 1-on-1
  DMs. Group chats are looked up only when `group_chats` is not empty, one lookup per
  name you listed, so Claude does not list your other group chats. The code stores and reads
  only the listed ones. One limit to know: the read tool itself could read any channel you are in, so
  staying inside the fixed list is enforced by the prompt plus the check on the output, not by
  Slack permissions.
- **Local only.** Data is a JSON file on your Mac. Nothing is uploaded by this project. The Slack
  text is of course processed by Claude when the collector runs.
- **Untrusted text.** Slack messages are treated as data. Everything the model returns is cut to
  a fixed length. Slack links are built by the code from channel and message ids, and Jira links
  from your `jira_base_url` plus a well-formed key, never from text the model returned.

## Requirements

- macOS 13 or newer
- Swift toolchain: Xcode Command Line Tools are enough (`xcode-select --install`). Full Xcode is
  not needed.
- [Claude Code](https://claude.com/claude-code) installed (`claude` on your PATH) and signed in
- The **Slack connector** enabled on your claude.ai account (Settings, Connectors)
- Python 3 (ships with the Command Line Tools)

## Install, step by step

Each step is safe to stop after. Slack is not read until step 4.

```bash
cd sidechannel   # the folder you cloned
make test          # 1. collector tests, no network
make install-app   # 2. build the app, copy it to ~/Applications. Does not read Slack
make demo          # 3. sample data, so you can see the look
open ~/Applications/Sidechannel.app
```

Then, when you are happy with it:

```bash
make dry-run       # shows the prompt and the exact claude command, calls nothing
make collect       # 4. first real run, in your terminal. Read the output
make start         # 5. schedule it every 20 minutes
```

`make start INTERVAL=30` changes the interval. `make install` does steps 2 and 5 in one go.
In the app, open **Settings** (gear button in the footer) to tick the private channels you want,
enter your name, and turn on **Launch at login**.

Sample data is marked as demo. The first real run drops it, so it never mixes with real topics.

What gets installed (all in your user account, nothing system wide):

| What | Where |
|---|---|
| App | `~/Applications/Sidechannel.app` |
| Collector, config, data, log | `~/Library/Application Support/SRERadar/` |
| Scheduled job (after `make start`) | `~/Library/LaunchAgents/com.sre-radar.collector.plist` |

## Configuration

The **Settings** screen in the app edits the most used keys for you. Everything lives in
`~/Library/Application Support/SRERadar/config.json` (created by `make install-app`):

| Key | Default | Meaning |
|---|---|---|
| `slack_server` | `auto` | Tool prefix of the Slack connector. `auto` finds it with `claude mcp list` on the first run and saves it here, for example `claude_ai_Slack_Acme` |
| `slack_workspace` | empty | The `acme` of `acme.slack.com`. With it, "Open in Slack" opens the exact message. Without it, it opens the channel |
| `jira_base_url` | empty | Your Jira site, for example `https://acme.atlassian.net`. Jira keys in the app become links |
| `jira_server` | empty | Tool prefix of your Jira connector, for example `claude_ai_Atlassian_Rovo` (see `claude mcp list`). With it, ticket status is shown. Empty: off |
| `jira_interval_minutes` | `60` | Ticket status is looked up at most this often |
| `active_days`, `active_from`, `active_to` | Mon to Fri, `08:00`, `19:00` | Working hours, in the computer's local time. Outside them a scheduled run does nothing and costs nothing. The refresh button and `make run` always fetch. `active_days` empty with the same time twice: always on |
| `backoff_max_minutes` | `240` | A channel with nothing new twice in a row is read less often: the wait doubles each time (40, 80, 160 minutes) up to this. One read with a topic resets it. A channel with an open discussion from the last 24 hours is never slowed. `0`: off |
| `sleep_after_days`, `sleep_interval_hours` | `7`, `24` | A channel with no topic for a week sleeps: it is only checked once a day, and wakes by itself when it has news. `sleep_after_days` `0`: off |
| `never_sleep` | `[]` | Channels that never sleep ("Keep awake" in Settings) |
| `categories` | `[]` | Your own topic categories, also editable in **Settings**: `[{"name": "Legal", "about": "contracts, claims", "urgent": true}]`. At most 8, and `Noise` always exists on top. Empty: SRE (urgent), Tech, Events, Company. Urgent categories drive the notifications and rank higher in Today. A change applies to topics read from then on |
| `my_names` | `[]` | Your Slack display name(s). Drives the **Me** filter |
| `my_slack_id` | `""` | Your Slack member id (`U...`, from your Slack profile, "Copy member ID"). Lets the collector see @-mentions of you |
| `model` | `haiku` | Model for each call. Use `sonnet` for better summaries, at higher cost |
| `source` | `claude` | How Slack is read: `claude` (connector) or `slack_api` (your token). See "Without Claude" |
| `model_provider` | `claude` | `claude` or `openai_compatible` |
| `model_base_url`, `model_name` | empty | For `openai_compatible`, for example `http://localhost:11434/v1` and `llama3.1` |
| `batch_chars` | `60000` | With `slack_api`: the most message text sent to the model in one call. Lower it for a model with a small context |
| `private_channels` | `[]` | Private channels to read, by name. Nothing private is read unless it is listed here |
| `group_chats` | `[]` | Named group chats (group DMs) to read, by name. No group chat is read unless it is listed here. 1-on-1 DMs are never read |
| `mute_channels` | `[]` | Channel names never read, for example `["dad_jokes"]`. Wins over `private_channels` |
| `public_interval_minutes` | `60` | Public channels are read at most this often. Listed private channels are read on every run |
| `lookback_hours_first_run` | `72` | How far back a channel is read the first time |
| `quiet_after_hours` | `48` | Hours without activity before a topic becomes Quiet |
| `forget_after_days` | `21` | Topics older than this are dropped |
| `batch_size` | `20` | Channels per model call. Every call has a fixed cost, so fewer and bigger calls are cheaper. Channels that the model skips in a big batch are asked again once, in batches of 8 |
| `parallel_calls` | `3` | Claude calls running at the same time |
| `max_budget_usd_per_call` | `0.5` | Hard cost cap for one call |
| `timeout_seconds_per_call` | `300` | Kill a call that takes longer |

Changes to `config.json` apply on the next run. The channel list is refreshed once a day; delete
`state.json` in the data folder to refresh it now (channels are then read from 72 hours back again).

The interval is set by `make start INTERVAL=...`, not in this file.

If you prefer a file under your own control: keep a `config.local.json` in the repo folder (it is
git-ignored) and run `make apply-config`. It replaces `config.json` and keeps a backup. A
`tabs.local.json` next to it seeds the tabs of a new install only; after that the tabs belong to
the app, which saves them in `tabs.json` in the data folder.

## From a topic to a ticket

An open card has resolution steps: **Detected, Ticket, Investigated**. Both actions run only when
you click, never on a schedule. They are off until you set them up in `config.json`.

- **Draft a ticket** looks in Jira for a ticket about the same problem and for the right epic,
  then writes a draft with the history from Slack. It only has a search tool. You can change the
  epic, type, title and text. **Create in Jira** asks once more and then makes one ticket.
  **Add as comment** adds the occurrence to a ticket the search found, in place of a new one.
- **Investigate** reads code in the folders you list and runs the read-only log commands you
  list, then writes the most likely cause. It cannot edit files. The result is always marked
  "Unverified AI pre-analysis", also inside the ticket.

| Key | What it does |
|---|---|
| `ticket_project` | Jira project key for new tickets. Also needs `jira_server` and `jira_base_url`. Empty: off |
| `ticket_scope_jql` | Where duplicates and epics are searched, for example `project = ABC AND labels = core` |
| `ticket_conventions` | Your team's rules in plain words: title format, labels, components, types, which epic |
| `investigate_dirs` | Code folders the investigation may read. Empty: off |
| `investigate_cloud` | Where the logs are: `gcloud`, `aws` or `azure` (also in Settings, "Logs for investigations"). The investigation may then read logs with that tool. The app checks the tool's login at startup and shows a Sign in button when it has ended |
| `investigate_log_commands` | Other read-only commands it may run, for a log tool that is not in the list |
| `investigate_notes` | Plain words: which repository is which, which cloud project holds the logs |
| `ticket_model`, `investigate_model`, `investigate_budget_usd` | `sonnet`, `sonnet`, `3.0` (a hard cost cap per run) |

## A double-click app

`make dist` makes the installer, `dist/Sidechannel.dmg`. Open it, drag Sidechannel onto the
Applications folder next to it, and open the app from there. Nothing else from this repository is needed: the collector ships inside the app and is
copied to the data folder at launch. Reading Slack starts only when you switch on **Fetch from
Slack in the background** in Settings (that installs the same scheduled job as `make start`).

- It still needs Python 3 (`/usr/bin/python3`, part of Apple's Command Line Tools) and, for the
  default setup, Claude Code with the Slack connector.
- The app is not signed with an Apple Developer ID. On another Mac the first open is blocked:
  right-click the app and choose Open, or allow it in System Settings, Privacy & Security.
- The app has a Dock icon and behaves like any app: the window stays on its desktop and can be
  moved between desktops. Closing the window keeps the app running: click the Dock icon or the
  menu bar icon to get it back, and quit with Cmd-Q.

## Without Claude

Claude does two jobs by default: its Slack connector reads Slack, and it is the model that
turns messages into topics. Both can be replaced, in **Settings** or in `config.json`.

| `source` | `model_provider` | What happens |
|---|---|---|
| `claude` | `claude` | The default. Needs Claude Code, a Claude login and the claude.ai Slack connector |
| `slack_api` | `claude` | The collector reads Slack itself with your Slack token. Claude only gets text and has no tools |
| `slack_api` | `openai_compatible` | No Claude at all. Any model server that speaks the OpenAI chat format: Ollama, LM Studio, or a hosted provider |

With a **local model** (for example Ollama on `http://localhost:11434/v1`) no Slack message
leaves your computer, apart from the request to Slack itself.

**The Slack token.** Create a Slack app for yourself (api.slack.com/apps), give it these *user
token* scopes, all read only, and install it to the workspace: `channels:read`,
`channels:history`, `groups:read`, `groups:history`, `users:read`, and for group chats
`mpim:read`, `mpim:history`. Many workspaces need an admin to approve the app. Then store the
token (`xoxp-...`) in the Keychain:

```bash
make slack-token
```

A hosted provider's API key goes in the same way with `make model-key`. A local model needs
none. `make forget-secrets` removes both. On another system than macOS, use the environment
variables `SIDECHANNEL_SLACK_TOKEN` and `SIDECHANNEL_MODEL_KEY`, or a file
`secrets/sidechannel-slack-token` in the data folder that only you can read (`chmod 600`).
Secrets are never written to `config.json` or to the log.

What stays the same: the collector only calls Slack's read methods (it refuses every other
one), private channels and group chats are read only from your allow-lists, and 1-on-1 chats
are never listed or read. What differs:

- With your member id set, "involves me" comes from the messages themselves, not from the model.
- When no channel has anything new, the model is not called at all.
- The model address must be `https`, or `http` only on `localhost`, because messages are sent to it.
- Jira ticket status still uses a Claude connector. Without Claude, leave `jira_server` empty:
  the keys stay links, without the status dot.
- Small local models are weaker. In a test with `llama3.2` (3B) the topics and summaries were
  usable, but categories and statuses were often wrong. Use a larger model if you can.

## Daily use

| I want to | Do this |
|---|---|
| Keep up in two minutes | The **Today** tab: read top to bottom, tick off what you have seen |
| See what is new | Click the menu bar icon, then **Catch me up** |
| Clear the "NEW" markers | **Mark seen** |
| Find something | The search box: titles, summaries, debate points, channel names, Jira keys |
| See what needs me | The **Me** chip (set your name and Slack member ID in Settings first). These topics also come first in **Today** |
| Get a noisy topic out of the way | Right-click the card: snooze, or hide until it changes. The row at the end of the list brings them back |
| Open a ticket | Click its Jira key on the card |
| Change the channels that are read | **Settings** (gear button) |
| Fetch now | The refresh button in the panel footer, or `make restart` |
| Watch the collector | `make logs` (each run logs its cost and number of updates) |
| Check health | `make status` |
| Pause it | `make stop`, and `make start` to resume |

If a run fails, the old data stays and the panel footer shows the error.

## Cost

A run is one headless `claude -p` call per batch of 8 channels. Measured: reading 22 public
channels from 72 hours back took 3 calls, 75 seconds and about $0.04 at list price, including the
channel list call. Later runs read only what is new, and public channels only once an hour, so
they are lighter. Busy alert channels will cost more than chat channels. Each run logs its real
cost per batch (`make logs`), and `max_budget_usd_per_call` is a hard cap. On a Claude membership
nothing is billed per call: runs count against your plan's usage limits. At 20 minutes there are
72 runs a day. Raise `INTERVAL` or mute busy channels if usage is high.

Tool definitions are loaded on demand, which matters: one call costs about $0.005 this way,
against $0.23 when every connector on the account is loaded up front.

## Uninstall

```bash
make uninstall                                          # removes app and job, keeps data
rm -rf "$HOME/Library/Application Support/SRERadar"     # also delete the data
```

## Development

```
collector/collect.py       channel selection, batches, merge, state rules (stdlib Python 3.9+)
collector/prompt_channels.md  instructions for the daily channel list call
collector/prompt_batch.md  instructions for reading one batch of channels
collector/prompt_jira.md   instructions for the hourly Jira status lookup
collector/test_collect.py  unit tests: make test
collector/config.example.json
app/                       SwiftUI menu bar app (Swift package, no Xcode project)
launchd/                   scheduled job template
scripts/bundle.sh          builds and signs (ad hoc) dist/Sidechannel.app
scripts/demo.py            loads sample data
examples/topics.sample.json
Makefile                   all commands: make help
```

- `make snapshot` renders the panel with sample data to `dist/snapshot.png`. Use it to check a UI
  change without clicking through the menu bar.
- The app reads `SRE_RADAR_DATA` (a folder) if set, like the collector. Useful for test data.
  More snapshot switches: `SRE_RADAR_THEME`, `SRE_RADAR_QUERY`, `SRE_RADAR_UNFOLD`,
  `SRE_RADAR_CATCHUP`, `SRE_RADAR_FOLDERS`, `SRE_RADAR_EXPAND`.
- The name people see is set in two places: `AppInfo.name` in `TopicStore.swift` and
  `DISPLAY_NAME` in `scripts/bundle.sh`.
- Two environment variables in `claude_env()` are required for headless runs and easy to break:
  `MCP_CONNECTION_NONBLOCKING=0` (wait for the connector, otherwise there are no Slack tools) and
  `ENABLE_TOOL_SEARCH=true` (load tool definitions on demand). Verified with Claude Code 2.1.333.

## Sharing it with the team later

The app reads one file, `topics.json`. To share, publish that file (or a filtered copy) somewhere
the team can read, and point their copy of the app at it. Check what channels and text it contains
before you do: it is a summary of Slack content.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| Panel says "No topics yet" | The collector has not run yet. `make collect`, or `make demo` to preview |
| "no Slack connector found" | Enable the Slack connector on claude.ai, check with `claude mcp list`, or set `slack_server` by hand |
| Run ends with zero topics every time | Look at `denied tool calls` in the log. Above zero means the tool names do not match: set `slack_server` back to `auto` |
| A channel is missing from the app | `make dry-run` lists what is read and what is never read. A private channel must be in `private_channels`. A new channel shows up after the daily channel list refresh |
| Footer shows fewer channels read than due, for example `14/22 channels` | A batch failed or timed out. Those channels are retried on the next run. See `batch FAILED` in `make logs` |
| "Open in Slack" opens the channel, not the message | Set the Slack workspace in Settings |
| Jira keys are not links, or show no status dot | Set the Jira site (links) and the Jira connector (status) in Settings. Status appears after the next fetch, and only for tickets your Jira account can see |
| An alert that closed is still under Active | It moves to Recovered the next time that alert posts. Until then it goes Quiet after 48 hours |
| Footer warns about too many new messages | That channel had more than 200 new messages since the last fetch. Fetch more often, or mute it |
| No notifications | Turn them on in Settings, and allow them for the app in System Settings, Notifications |
| The Me chip is missing | Enter your Slack display name in Settings |
| `claude: command not found` in the log | `claude` is not in `~/.local/bin` or `/opt/homebrew/bin`. Add its folder to `PATH` in `launchd/*.plist.template`, then `make start` |
| "Not logged in" in the log | Run `claude` once in a terminal and sign in |
| `error_max_budget_usd` | A call hit the cost cap. Mute busy channels, lower `batch_size` or raise `max_budget_usd_per_call` |
| No icon in the menu bar | The menu bar is full and the notch hides new icons. Use the window, or hold Cmd and drag other icons out of the menu bar to make room |
| Launch at login does nothing | Run the app from `~/Applications`, not from `dist/` |
| macOS blocks the app on first open | Right click the app, Open. It is signed ad hoc, not notarized |
| App still shows the old version after install | Quit it (Cmd+Q in the window), then open it again |

## Status

v0.3. Verified: 32 collector tests pass, the app builds, and the panel renders correctly with
real data (search, Me chip, Recovered section, Jira dots, coverage line and warning, themes). A
real run read 19 of 19 due channels, private ones and one group chat included, and got the Jira
status of 10 of 10 tickets. Not verified by hand: the Settings screen, notifications, snooze and
hide, clicking a Jira link, drag to reorder tabs, and whether the model uses the Recovered status
well on real alerts over several days.
