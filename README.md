# Sidechannel

A small Mac app that reads your Slack channels for you and shows what is going on as a short
list of topics, each with a status. It lives in the menu bar and updates by itself.

![Sidechannel showing three topics for today](docs/screenshot.png)

## What it does

- **Topics, not messages.** A long thread becomes one card: a title, a two-line summary, and who said what.
- **A status on every topic.** Raised, debating, answered, recovered, quiet or reopened.
- **Today.** One list of what is open and moved in the last 24 hours. Tick things off as you go.
- **Tabs.** One per category. The categories are yours to change.
- **From topic to ticket.** Draft a Jira ticket from a topic. It checks for an existing ticket and the right epic first, and creates nothing until you click.
- **Investigate.** On request, it reads logs and code and writes a likely cause, always marked as unverified.

## Privacy

- **It only reads Slack.** It cannot post, react or edit.
- **Direct messages are never read.** Private channels and group chats only when you list them.
- **Everything stays on your Mac**, except the message text that goes to the AI model you choose. That can be a model running on your own computer.

## Install

1. Download `Sidechannel.dmg` from the [latest release](https://github.com/sacha-muratori/sidechannel/releases/latest).
2. Open it and drag Sidechannel onto Applications.
3. Open Sidechannel. The first time, macOS blocks it because the app is not signed with an Apple
   developer account: go to System Settings, Privacy & Security, and click **Open Anyway**.
4. In Settings (bottom left), choose your channels and switch on **Fetch from Slack in the background**.

You need:

- macOS 13 or newer.
- Python 3. It comes with Apple's Command Line Tools (`xcode-select --install`).
- One way to read Slack and one AI model:
  - **Easiest:** [Claude Code](https://claude.com/claude-code) with the Slack connector. It does both.
  - **Without Claude:** a Slack token plus any OpenAI-compatible model, for example a local one
    with Ollama. See [Without Claude](docs/REFERENCE.md#without-claude).

## Cost

With Claude and about 40 channels, expect roughly 15 dollars a month. This is an estimate. Nothing
is fetched outside your working hours, and quiet channels are read less often. A local model costs nothing.

## Build it yourself

```bash
git clone https://github.com/sacha-muratori/sidechannel.git
cd sidechannel
make test        # collector tests, no network needed
make install-app # build and install the app
make dist        # build dist/Sidechannel.dmg
```

## More

Every setting, the ticket and investigation setup, troubleshooting and how it works inside:
[docs/REFERENCE.md](docs/REFERENCE.md).

## Status

A personal project, built for my own daily use. It works for me, and it may have rough edges for you.

## License

[MIT](LICENSE). Use it, change it, share it.
