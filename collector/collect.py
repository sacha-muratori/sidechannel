#!/usr/bin/env python3
"""Sidechannel collector.

Reads Slack READ-ONLY and merges what a model makes of it into topics.json.
Python 3.9 compatible, standard library only.

Two things can be chosen in config.json:
  source          "claude": `claude -p` reads Slack through the claude.ai Slack connector.
                  "slack_api": the collector reads Slack itself with a Slack token, and the
                  model only gets text.
  model_provider  "claude", or "openai_compatible" for any other model, also a local one.
                  Other models need source "slack_api".

How a run works:
  1. Channel list. Once a day one Claude call lists the channels you are in.
     Python then decides which ones are read: all public channels (minus muted)
     and only the private channels named in config.json. The model never chooses.
  2. Batches. The channels that are due are split into small batches. Each batch
     is one Claude call that must read exactly those channel ids.
  3. Merge. Results are merged into topics.json. A channel only counts as read
     when the model reports it, so a failed batch is simply retried next run.

Usage:
  collect.py            normal run (used by launchd)
  collect.py --dry-run  print the channel plan, a sample prompt and command, call nothing
"""
import concurrent.futures
import datetime as dt
import json
import os
import re
import subprocess
import sys
from urllib.parse import urlparse

import localkeys
import model_api
import slack_source

HOME = os.path.expanduser("~")
DATA_DIR = os.environ.get(
    "SRE_RADAR_DATA", os.path.join(HOME, "Library", "Application Support", "SRERadar")
)
HERE = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.path.join(DATA_DIR, "config.json")
TOPICS_PATH = os.path.join(DATA_DIR, "topics.json")
STATE_PATH = os.path.join(DATA_DIR, "state.json")
LOCK_PATH = os.path.join(DATA_DIR, "collector.lock")
# The app's refresh button writes this file: the next run then ignores the working hours once.
FORCE_PATH = os.path.join(DATA_DIR, "force_run")

DEFAULTS = {
    "slack_server": "auto",
    "slack_workspace": "",           # "acme" for acme.slack.com: links then open the exact message
    "jira_base_url": "",             # "https://acme.atlassian.net": Jira keys in the app become links
    "jira_server": "",               # Jira connector prefix, e.g. claude_ai_Atlassian_Rovo: shows ticket status
    "jira_interval_minutes": 60,     # ticket status is looked up at most this often
    "categories": [],                # your own topic categories: [{"name", "about", "urgent"}]. Empty: SRE, Tech, Events, Company
    "my_names": [],                  # your Slack display name(s): drives the "Me" filter in the app
    "my_slack_id": "",               # your Slack member id (U...): lets the collector see @-mentions of you
    "source": "claude",              # how Slack is read: "claude" (connector) or "slack_api" (your Slack token)
    "model_provider": "claude",      # who summarises: "claude" or "openai_compatible" (needs source slack_api)
    "model_base_url": "",            # openai_compatible: for example http://localhost:11434/v1 (Ollama)
    "model_name": "",                # openai_compatible: for example llama3.1 or gpt-4o-mini
    "batch_chars": 60000,            # slack_api: most message text sent to the model in one call
    "model": "haiku",
    "private_channels": [],          # allow-list: private channels are read only if named here
    "group_chats": [],               # allow-list: named group chats (group DMs) read only if named here
    "mute_channels": [],             # never read, public or private
    "public_interval_minutes": 60,   # public channels are read at most this often
    "active_days": [1, 2, 3, 4, 5],  # days with fetches, 1 = Monday. Empty: every day
    "active_from": "08:00",          # fetch only between these local times. Same value twice: all day
    "active_to": "19:00",
    "backoff_max_minutes": 240,      # a channel with nothing new is read less and less often, up to this. 0: off
    "sleep_after_days": 7,           # no topic for this many days: the channel sleeps. 0: off
    "sleep_interval_hours": 24,      # a sleeping channel is still checked this often, and wakes when it has news
    "never_sleep": [],               # channels that never go to sleep
    "lookback_hours_first_run": 72,
    "quiet_after_hours": 48,
    "forget_after_days": 21,
    "batch_size": 20,                # channels per model call. Each call has a fixed cost, so fewer calls are cheaper
    "parallel_calls": 3,
    "max_budget_usd_per_call": 0.5,
    "timeout_seconds_per_call": 300,
    "channel_list_max_age_hours": 24,
    # Ticket drafts and investigations (actions.py). Both run only when you ask for them in the app.
    "ticket_project": "",            # Jira project key for new tickets, e.g. "ABC". Empty: the buttons are off
    "ticket_scope_jql": "",          # where to look for duplicates and epics. Empty: project = <ticket_project>
    "ticket_conventions": "",        # your team's rules in plain words: title format, labels, components, types
    "ticket_model": "sonnet",
    "ticket_budget_usd": 1.0,
    "investigate_dirs": [],          # folders (code repositories) the investigation may read. Empty: off
    "investigate_cloud": "",         # where the logs are: "gcloud", "aws" or "azure". It may then read logs there
    "investigate_log_commands": [],  # other read-only shell commands it may run, for any other log tool
    "investigate_notes": "",         # plain words: which repository is which, which cloud project holds the logs
    "investigate_model": "sonnet",
    "investigate_budget_usd": 3.0,
    "investigate_timeout_seconds": 900,
}

# The only Slack tools each kind of call may use. All are read tools.
DISCOVERY_TOOLS = ["slack_list_user_channels"]
BATCH_TOOLS = ["slack_read_channel", "slack_read_thread"]
# Explicitly blocked even if someone widens the allow lists by mistake.
BLOCKED_TOOLS = [
    "slack_send_message_draft",
    "slack_create_conversation",
    "slack_add_list_comment",
    "slack_update_list_comment",
    "slack_search_public_and_private",
]

STATES = ("raised", "debating", "answered", "recovered")
# The categories a topic can get, when config.json sets none. `urgent` ones drive the
# notifications and rank higher in the Today list. "Noise" always exists on top of these.
DEFAULT_CATEGORIES = (
    {"name": "SRE", "urgent": True,
     "about": "alerts, incidents, bugs, production questions, infra, on-call, deploys, security"},
    {"name": "Tech", "urgent": False,
     "about": "engineering discussion, tooling, architecture, how-to questions, code review"},
    {"name": "Events", "urgent": False,
     "about": "something to attend or sign up for: a party, talk, meetup, kickoff, workshop, tournament, course"},
    {"name": "Company", "urgent": False,
     "about": "announcements, social, company news worth knowing (not an event)"},
)
NOISE = "Noise"
CATEGORY_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9 &/+-]{0,19}$")
MAX_CATEGORIES = 8
MAX_TIMELINE_POINTS = 40
CHANNEL_ID = re.compile(r"^[CG][A-Z0-9]{6,14}$")
SLACK_TS = re.compile(r"^\d{9,11}\.\d{1,6}$")
KNOWN_TOPICS_PER_BATCH = 16      # threads re-read per call, at least. Bigger batches get 2 per channel, up to 40
RETRY_BATCH_SIZE = 8             # channels a model skipped in a big batch are asked again in small ones
JIRA_KEY = re.compile(r"^[A-Z][A-Z0-9]{1,14}-[0-9]{1,9}$")
JIRA_TOOLS = ["searchJiraIssuesUsingJql"]
JIRA_CATEGORIES = ("new", "indeterminate", "done")
MAX_JIRA_KEYS = 40


# ---------------------------------------------------------------- helpers

def now_utc():
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0)


def iso(t):
    return t.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def slack_ts(t):
    return "%d.000000" % int(t.timestamp())


def parse_iso(s, fallback=None):
    """Parse an ISO string or a Slack epoch ("1733840000.1234") into aware UTC."""
    if isinstance(s, (int, float)) and not isinstance(s, bool):
        s = str(s)
    if not s or not isinstance(s, str):
        return fallback
    s = s.strip()
    try:
        if re.fullmatch(r"\d{9,11}(\.\d+)?", s):
            t = dt.datetime.fromtimestamp(float(s), dt.timezone.utc)
        else:
            t = dt.datetime.fromisoformat(s.replace("Z", "+00:00"))
            if t.tzinfo is None:
                t = t.replace(tzinfo=dt.timezone.utc)
        return t.astimezone(dt.timezone.utc).replace(microsecond=0)
    except (ValueError, OverflowError, OSError):
        return fallback


def clean(value, limit):
    """Model output is untrusted: force to a bounded one-line string."""
    if not isinstance(value, (str, int, float)) or isinstance(value, bool):
        return ""
    return " ".join(str(value).split())[:limit]


def clean_list(value, limit=60, max_items=20):
    if not isinstance(value, list):
        return []
    return [c for c in (clean(v, limit) for v in value[:max_items]) if c]


def safe_permalink(value):
    """Only keep https links to Slack, so a crafted message cannot plant another URL."""
    url = clean(value, 500)
    try:
        parsed = urlparse(url)
    except ValueError:
        return ""
    host = (parsed.hostname or "").lower()
    if parsed.scheme == "https" and (host == "slack.com" or host.endswith(".slack.com")):
        return url
    return ""


def norm_name(name):
    return str(name).strip().lstrip("#").lower()


def log(msg):
    print("%s %s" % (iso(now_utc()), msg), flush=True)


def load_json(path, default):
    try:
        with open(path, "r", encoding="utf-8") as f:
            return json.load(f)
    except (FileNotFoundError, json.JSONDecodeError):
        return default


def write_json_atomic(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
    os.replace(tmp, path)


def empty_store():
    return {"version": 1, "topics": [], "last_run": None}


def pid_alive(pid):
    try:
        os.kill(pid, 0)  # signal 0 only checks that the process exists
    except ProcessLookupError:
        return False
    except (PermissionError, OSError):
        return True
    return True


def acquire_lock(stale_after):
    """Refuse to run twice at once.

    The lock is ignored when the run that wrote it is gone (killed, crashed, Mac
    restarted) or when it is older than `stale_after` seconds.
    """
    try:
        age = dt.datetime.now().timestamp() - os.path.getmtime(LOCK_PATH)
        with open(LOCK_PATH) as f:
            owner = int(f.read().strip() or 0)
        if owner > 0 and pid_alive(owner) and age < stale_after:
            return False
    except (FileNotFoundError, ValueError):
        pass
    with open(LOCK_PATH, "w") as f:
        f.write(str(os.getpid()))
    return True


def release_lock():
    try:
        os.remove(LOCK_PATH)
    except FileNotFoundError:
        pass


# ---------------------------------------------------------------- claude

def claude_env():
    env = dict(os.environ)
    env["PATH"] = ":".join(
        [os.path.join(HOME, ".local", "bin"), "/opt/homebrew/bin", "/usr/local/bin",
         env.get("PATH", "/usr/bin:/bin")]
    )
    # Headless runs start before claude.ai connectors are connected. Wait for them,
    # otherwise the model sees no Slack tools at all.
    env["MCP_CONNECTION_NONBLOCKING"] = "0"
    # Load tool definitions on demand. Without this every connector on the account
    # is put in the context, which costs about 40 times more per call.
    env["ENABLE_TOOL_SEARCH"] = "true"
    return env


def normalize_server_name(name):
    """Same rule Claude Code uses to turn a connector name into a tool prefix."""
    out = re.sub(r"[^a-zA-Z0-9_-]", "_", name)
    if name.startswith("claude.ai "):
        out = re.sub(r"_+", "_", out).strip("_")
    return out


def parse_mcp_list(text):
    """Find the Slack connector in `claude mcp list` output. Returns a tool prefix or None."""
    by_url, by_name = None, None
    for line in text.splitlines():
        if ": " not in line:
            continue
        name, rest = line.split(": ", 1)
        if "mcp.slack.com" in rest and by_url is None:
            by_url = name
        elif "slack" in name.lower() and by_name is None:
            by_name = name
    found = by_url or by_name
    return normalize_server_name(found.strip()) if found else None


def resolve_slack_server(cfg, env):
    """Return the connector prefix. Detects it once and saves it to config.json."""
    if cfg["slack_server"] and cfg["slack_server"] != "auto":
        return cfg["slack_server"]
    proc = subprocess.run(["claude", "mcp", "list"], capture_output=True, text=True,
                          timeout=180, env=env, cwd=DATA_DIR)
    server = parse_mcp_list(proc.stdout)
    if not server:
        raise RuntimeError(
            "no Slack connector found in `claude mcp list`. Enable it on claude.ai "
            "(Settings, Connectors) or set slack_server in config.json")
    saved = load_json(CONFIG_PATH, {})
    saved["slack_server"] = server
    write_json_atomic(CONFIG_PATH, saved)
    log("detected Slack connector: %s (saved to config.json)" % server)
    return server


def tool_names(server, tools):
    return ["mcp__%s__%s" % (server, t) for t in tools]


def render(template_name, **values):
    with open(os.path.join(HERE, template_name), "r", encoding="utf-8") as f:
        return f.read().format(**values)


def build_command(cfg, prompt, server, tools):
    return [
        "claude",
        "-p",
        prompt,
        "--model", str(cfg["model"]),
        "--output-format", "json",
        # Only built-in tool: ToolSearch, to load the Slack tools. No Bash, no file access.
        "--tools", "ToolSearch",
        "--allowedTools", ",".join(["ToolSearch"] + tool_names(server, tools)),
        "--disallowedTools", ",".join(tool_names(server, BLOCKED_TOOLS)),
        # Ignore the user's personal settings: no hooks, plugins or personal allow rules.
        "--setting-sources", "project",
        "--max-budget-usd", str(cfg["max_budget_usd_per_call"]),
        "--no-session-persistence",
    ]


def extract_json(text, key):
    """Find the JSON object with a list under `key` in a model's answer text."""
    candidates = [text]
    fenced = re.search(r"```(?:json)?\s*(\{.*\})\s*```", text, re.S)
    if fenced:
        candidates.append(fenced.group(1))
    first, last = text.find("{"), text.rfind("}")
    if first != -1 and last > first:
        candidates.append(text[first:last + 1])
    for c in candidates:
        try:
            data = json.loads(c)
        except json.JSONDecodeError:
            continue
        if isinstance(data, dict) and isinstance(data.get(key), list):
            return data
    raise RuntimeError("could not find JSON with '%s' in the model output: %s" % (key, text[:300]))


def read_result(raw):
    """Return (text, meta) from `claude --output-format json` output."""
    try:
        outer = json.loads(raw)
    except json.JSONDecodeError:
        outer = {"result": raw}
    if isinstance(outer, list):  # some versions print the whole message list
        results = [m for m in outer if isinstance(m, dict) and m.get("type") == "result"]
        outer = results[-1] if results else {}
    if not isinstance(outer, dict):
        raise RuntimeError("unexpected claude output: %s" % raw[:200])
    meta = {
        "cost_usd": outer.get("total_cost_usd") or 0,
        "turns": outer.get("num_turns"),
        "denials": len(outer.get("permission_denials") or []),
    }
    text = outer.get("result")
    if outer.get("is_error"):
        raise RuntimeError("claude reported an error (%s): %s"
                           % (outer.get("subtype") or "unknown", str(text)[:300]))
    if isinstance(text, dict):
        text = json.dumps(text)
    if not isinstance(text, str) or not text.strip():
        raise RuntimeError("claude returned no text (%s)" % (outer.get("subtype") or "no subtype"))
    return text, meta


def parse_result(raw, key):
    """Return (data, meta): the JSON object the model answered with. It must hold a list under `key`."""
    text, meta = read_result(raw)
    return extract_json(text, key), meta


def call_claude(cfg, env, server, prompt, tools, key):
    proc = subprocess.run(
        build_command(cfg, prompt, server, tools), capture_output=True, text=True,
        timeout=cfg["timeout_seconds_per_call"], env=env, cwd=DATA_DIR,
    )
    if not proc.stdout.strip():
        raise RuntimeError("claude exited %d with no output: %s"
                           % (proc.returncode, proc.stderr.strip()[:300]))
    return parse_result(proc.stdout, key)


def build_text_command(cfg, prompt):
    """Claude as a plain text model: no tools at all and no connectors."""
    return [
        "claude", "-p", prompt,
        "--model", str(cfg["model"]),
        "--output-format", "json",
        "--tools", "",
        "--strict-mcp-config",
        "--setting-sources", "project",
        "--max-budget-usd", str(cfg["max_budget_usd_per_call"]),
        "--no-session-persistence",
    ]


def ask_model(cfg, env, prompt, key):
    """Text in, JSON out, with the model the config names. Used when Slack is read directly."""
    if cfg["model_provider"] == "openai_compatible":
        text = model_api.chat(cfg["model_base_url"], cfg["model_name"], prompt,
                              key=localkeys.read_secret("model-key", DATA_DIR),
                              timeout=cfg["timeout_seconds_per_call"])
        return extract_json(text, key), {"cost_usd": 0, "turns": 1, "denials": 0}
    proc = subprocess.run(build_text_command(cfg, prompt), capture_output=True, text=True,
                          timeout=cfg["timeout_seconds_per_call"], env=env, cwd=DATA_DIR)
    if not proc.stdout.strip():
        raise RuntimeError("claude exited %d with no output: %s"
                           % (proc.returncode, proc.stderr.strip()[:300]))
    return parse_result(proc.stdout, key)


def check_setup(cfg):
    """Stop early, with a plain reason, when source and model do not fit together."""
    if cfg["source"] not in ("claude", "slack_api"):
        raise RuntimeError('config: source must be "claude" or "slack_api"')
    if cfg["model_provider"] not in ("claude", "openai_compatible"):
        raise RuntimeError('config: model_provider must be "claude" or "openai_compatible"')
    if cfg["model_provider"] == "openai_compatible":
        if cfg["source"] != "slack_api":
            raise RuntimeError('config: another model than Claude cannot use the Claude Slack connector. '
                               'Set source to "slack_api"')
        model_api.check_base_url(cfg["model_base_url"])
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/@-]{0,99}", str(cfg["model_name"])):
            raise RuntimeError("config: model_name is missing, for example llama3.1")


def model_label(cfg):
    if cfg["model_provider"] == "openai_compatible":
        return "%s%s" % (cfg["model_name"], " (local)" if model_api.is_local(cfg["model_base_url"]) else "")
    return str(cfg["model"])


# ---------------------------------------------------------------- channels

def clean_channels(raw, allowed_groups=()):
    """Validate the channel list the model transcribed. Bad entries are dropped.

    Group chats are dropped here unless allow-listed, so other chats are never stored.
    """
    out, seen = [], set()
    for c in raw if isinstance(raw, list) else []:
        if not isinstance(c, dict):
            continue
        cid, name = clean(c.get("id"), 20), norm_name(clean(c.get("name"), 80))
        if not CHANNEL_ID.match(cid) or not name or cid in seen:
            continue
        seen.add(cid)
        if c.get("kind") == "group":
            # A group chat (group DM). Kept only when the user named it in group_chats.
            if name in allowed_groups:
                out.append({"id": cid, "name": name, "private": True, "group": True})
            continue
        # Unknown privacy is treated as private: it then needs the allow-list.
        out.append({"id": cid, "name": name, "private": c.get("private") is not False})
    return out


GROUP_TASK = """
Then look up these group chats, one call each. For each name below call
slack_list_user_channels with: types="mpim", name_prefix="<the name>", limit=5

{names}

The result does not repeat the name. If a call returns exactly one group chat, output it with
that name, its id, "private":true and "kind":"group". If it returns none or more than one,
output nothing for that name. Never list group chats without name_prefix, and never ask for
1-on-1 direct messages (type im).
"""
NO_GROUP_TASK = "\nNever ask for direct messages or group DMs (types im or mpim).\n"


def group_task(allowed_groups):
    """The extra prompt step that looks up the group chats the user allow-listed."""
    if not allowed_groups:
        return NO_GROUP_TASK
    # Names go into a prompt: keep only characters a chat name normally has.
    names = [re.sub(r"[^\w .,'&()+-]", "", n)[:80] for n in sorted(allowed_groups)]
    return GROUP_TASK.format(names="\n".join("- " + n for n in names if n))


def get_channels(cfg, state, env, server, now, slack=None):
    """Return the cached channel list, refreshing it when it is older than a day.

    With `slack` the list comes straight from Slack, otherwise one Claude call asks for it.
    """
    fetched = parse_iso(state.get("channels_fetched_at"), None)
    max_age = dt.timedelta(hours=cfg["channel_list_max_age_hours"])
    groups = sorted({norm_name(n) for n in cfg["group_chats"]})
    # A changed group_chats list needs a new lookup: the saved list only holds allowed chats.
    same_groups = state.get("channels_group_chats", []) == groups
    # A list made by the other way of reading is not reused: group chat names can differ.
    same_source = state.get("channels_source", "claude") == cfg["source"]
    if state.get("channels") and fetched and now - fetched < max_age and same_groups and same_source:
        return state["channels"]
    try:
        if slack is not None:
            data, meta = {"channels": slack_source.list_channels(slack, groups)}, {"cost_usd": 0}
        else:
            prompt = render("prompt_channels.md", group_task=group_task(groups),
                            tool_select="select:" + ",".join(tool_names(server, DISCOVERY_TOOLS)))
            data, meta = call_claude(cfg, env, server, prompt, DISCOVERY_TOOLS, "channels")
        channels = clean_channels(data["channels"], set(groups))
        if not [c for c in channels if not c.get("group")]:
            raise RuntimeError("channel list came back empty")
        state["channels"], state["channels_fetched_at"] = channels, iso(now)
        state["channels_group_chats"] = groups
        state["channels_source"] = cfg["source"]
        found = {c["name"] for c in channels if c.get("group")}
        log("channel list refreshed: %d channels (%d private, %d group chats), cost $%.4f"
            % (len(channels), sum(c["private"] and not c.get("group") for c in channels),
               len(found), meta["cost_usd"]))
        for name in groups:
            if name not in found:
                log("WARNING: group chat '%s' from group_chats was not found in Slack" % name)
        return channels
    except Exception as e:
        if state.get("channels"):
            log("WARNING: could not refresh the channel list, using the saved one: %s" % e)
            return state["channels"]
        raise


def select_channels(channels, cfg):
    """Python decides what is read: public minus muted, private and group chats only if allow-listed."""
    muted = {norm_name(n) for n in cfg["mute_channels"]}
    allowed_private = {norm_name(n) for n in cfg["private_channels"]}
    allowed_groups = {norm_name(n) for n in cfg["group_chats"]}
    selected = []
    for c in channels:
        if c["name"] in muted:
            continue
        if c.get("group"):
            if c["name"] not in allowed_groups:
                continue
        elif c["private"] and c["name"] not in allowed_private:
            continue
        selected.append(c)
    return selected


def clock_minutes(text):
    """ "08:30" as minutes after midnight, or None when it is not a time."""
    m = re.fullmatch(r"([01]?\d|2[0-3]):([0-5]\d)", str(text or "").strip())
    return int(m.group(1)) * 60 + int(m.group(2)) if m else None


def is_active_time(cfg, local_now):
    """true when a fetch may run now: on an active day, between active_from and active_to.

    `local_now` is the computer's local time. A setting that cannot be read never blocks a run.
    """
    days = cfg.get("active_days")
    days = {d for d in days if isinstance(d, int) and not isinstance(d, bool) and 1 <= d <= 7} \
        if isinstance(days, list) else set()
    if days and local_now.isoweekday() not in days:
        return False
    start, end = clock_minutes(cfg.get("active_from")), clock_minutes(cfg.get("active_to"))
    if start is None or end is None or start == end:
        return True
    minute = local_now.hour * 60 + local_now.minute
    return start <= minute < end if start < end else (minute >= start or minute < end)


def open_channel_ids(store, now):
    """Channels with a discussion that is still open and moved in the last 24 hours."""
    day_ago = iso(now - dt.timedelta(hours=24))
    return {t["id"].partition(":")[0] for t in store.get("topics", [])
            if t.get("status") in ("raised", "debating", "reopened") and t.get("last_activity", "") >= day_ago}


def is_asleep(c, state, cfg, now):
    """true when the channel gave no topic for `sleep_after_days` days, and may sleep."""
    days = cfg.get("sleep_after_days") or 0
    if days <= 0 or c["name"] in {norm_name(n) for n in cfg.get("never_sleep") or []}:
        return False
    stats = state.get("channel_stats", {}).get(c["id"], {})
    since = parse_iso(stats.get("last_topic"), None) or parse_iso(stats.get("first_read"), None)
    return since is not None and now - since >= dt.timedelta(days=days)


def read_interval(c, state, cfg, now, busy=()):
    """How long to wait between two reads of this channel.

    - Normal: private (work) channels every run, public ones every `public_interval_minutes`.
    - Nothing new twice in a row: the wait doubles each time, up to `backoff_max_minutes`.
    - No topic for `sleep_after_days` days: asleep, checked every `sleep_interval_hours`.
    One read with a topic puts the channel back to normal. A channel with an open discussion
    from the last 24 hours is never slowed, so replies there are seen at once.
    """
    base = dt.timedelta(0) if c["private"] else dt.timedelta(minutes=cfg["public_interval_minutes"])
    if c["id"] in busy:
        return base
    if is_asleep(c, state, cfg, now):
        return dt.timedelta(hours=cfg["sleep_interval_hours"])
    streak = state.get("channel_stats", {}).get(c["id"], {}).get("streak", 0)
    limit = cfg.get("backoff_max_minutes") or 0
    if limit > 0 and isinstance(streak, int) and streak >= 2:
        step = max(base, dt.timedelta(minutes=20)) * (2 ** min(streak - 1, 10))
        return max(base, min(step, dt.timedelta(minutes=limit)))
    return base


def due_channels(selected, state, cfg, now, store=None):
    """The channels to read in this run: those whose wait (see `read_interval`) is over."""
    busy = open_channel_ids(store, now) if store else set()
    due = []
    for c in selected:
        last = parse_iso(state.get("last_read", {}).get(c["id"]), None)
        # A minute of slack: runs do not start at exactly the same second each time.
        if last is None or now - last >= read_interval(c, state, cfg, now, busy) - dt.timedelta(minutes=1):
            due.append(c)
    return due


def note_reads(state, selected, read_ids, updates, now, store=None):
    """Remember per channel whether this read gave a topic. Drives the backoff and the sleep.

    A channel seen for the first time starts from its newest stored topic, if it has one.
    """
    newest = {}
    for t in (store or {}).get("topics", []):
        cid = t["id"].partition(":")[0]
        if t.get("category") != NOISE and t.get("last_activity", "") > newest.get(cid, ""):
            newest[cid] = t["last_activity"]
    with_topic = {clean(u.get("id"), 120).partition(":")[0] for u in updates
                  if isinstance(u, dict) and u.get("category") != NOISE}
    stats = state.setdefault("channel_stats", {})
    for cid in read_ids:
        if cid not in stats:
            stats[cid] = {"streak": 0, "first_read": iso(now)}
            if cid in newest:
                stats[cid]["last_topic"] = newest[cid]
        s = stats[cid]
        if cid in with_topic:
            s["streak"], s["last_topic"] = 0, iso(now)
        else:
            s["streak"] = min(int(s.get("streak") or 0) + 1, 99)
    known = {c["id"] for c in selected}
    for cid in [k for k in stats if k not in known]:
        del stats[cid]  # forget channels that are no longer read


def chunk(items, size):
    size = max(1, int(size))
    return [items[i:i + size] for i in range(0, len(items), size)]


# ---------------------------------------------------------------- batches

def known_topics(store, ids, now, lookback, limit=KNOWN_TOPICS_PER_BATCH):
    """Topics of these channels whose threads are re-read: open discussions first, then the newest.

    Returns (topic, channel id, thread ts, read replies after this time), at most `limit`.
    """
    out = []
    week_ago = iso(now - dt.timedelta(days=7))
    newest_first = sorted(store["topics"], key=lambda x: x.get("last_activity", ""), reverse=True)
    for t in sorted(newest_first, key=lambda x: x.get("status") not in ("raised", "debating", "reopened")):
        cid, _, ts = t["id"].partition(":")
        if cid in ids and SLACK_TS.match(ts) and t.get("last_activity", "") >= week_ago \
                and t.get("category") != "Noise":
            after = parse_iso(t.get("last_activity"), lookback) + dt.timedelta(seconds=1)
            out.append((t, cid, ts, after))
            if len(out) >= limit:
                break
    return out


def known_limit(batch):
    return min(max(KNOWN_TOPICS_PER_BATCH, 2 * len(batch)), 40)


def task_prompt(cfg):
    """The part of the prompt that says what a topic is and what to return. Same for every source."""
    return render(
        "prompt_task.md",
        me=reader_line(cfg),
        categories="\n".join("   - `%s`: %s" % (c["name"], c["about"]) for c in categories(cfg)),
        category_names="|".join([c["name"] for c in categories(cfg)] + [NOISE]),
    )


def build_batch_prompt(cfg, store, state, server, batch, now):
    lookback = now - dt.timedelta(hours=cfg["lookback_hours_first_run"])
    lines = []
    for c in batch:
        last = parse_iso(state.get("last_read", {}).get(c["id"]), None) or lookback
        lines.append("- %s | #%s | oldest=%s | %s"
                     % (c["id"], c["name"], slack_ts(last), "work" if c["private"] else "community"))
    known = ["- %s | %s | status=%s | channel_id=%s message_ts=%s oldest=%s"
             % (t["id"], t.get("title", "")[:70], t.get("status", ""), cid, ts, slack_ts(after))
             for t, cid, ts, after in known_topics(store, {c["id"] for c in batch}, now, lookback,
                                                   known_limit(batch))]
    return render(
        "prompt_batch.md",
        now=iso(now),
        tool_select="select:" + ",".join(tool_names(server, BATCH_TOOLS)),
        channels="\n".join(lines),
        known_topics="\n".join(known) or "(none)",
    ) + task_prompt(cfg)


def categories(cfg):
    """The configured categories, checked. Falls back to the defaults when none is usable."""
    out, seen = [], {NOISE.lower()}
    raw = cfg.get("categories")
    for c in raw if isinstance(raw, list) else []:
        if not isinstance(c, dict) or not isinstance(c.get("name"), str):
            continue
        name = " ".join(c["name"].split())
        if not CATEGORY_NAME.match(name) or name.lower() in seen:
            continue
        seen.add(name.lower())
        out.append({"name": name, "about": clean(c.get("about"), 200) or name,
                    "urgent": c.get("urgent") is True})
        if len(out) >= MAX_CATEGORIES:
            break
    return out or [dict(c) for c in DEFAULT_CATEGORIES]


SLACK_USER_ID = re.compile(r"^[UW][A-Z0-9]{6,14}$")


def reader_line(cfg):
    """Who reads the app, for the prompt: display names and, when valid, the Slack member id."""
    names = clean_list(cfg.get("my_names"), 60, 5)
    uid = cfg.get("my_slack_id")
    uid = uid if isinstance(uid, str) and SLACK_USER_ID.match(uid) else ""
    if not names and not uid:
        return "(not set: `involves_me` is always false)"
    parts = []
    if names:
        parts.append("display name contains " + " or ".join('"%s"' % n.replace('"', "") for n in names))
    if uid:
        parts.append("Slack member id %s (a mention looks like <@%s>)" % (uid, uid))
    return "; ".join(parts)


def build_permalink(cfg, channel_id, ts):
    """The Slack tools return no links, so build one from ids we trust.

    With `slack_workspace` set (the "acme" of acme.slack.com) the link opens the message.
    Without it the link opens the channel.
    """
    workspace = re.sub(r"[^a-z0-9-]", "", str(cfg.get("slack_workspace") or "").lower())
    if workspace and SLACK_TS.match(ts):
        seconds, _, micros = ts.partition(".")
        return "https://%s.slack.com/archives/%s/p%s%s" % (workspace, channel_id, seconds, micros.ljust(6, "0"))
    return "https://slack.com/app_redirect?channel=%s" % channel_id


def jira_base(cfg):
    """The Jira site from the config, or "" when it is not a plain https address."""
    m = re.match(r"^https://[a-z0-9.-]+$", str(cfg.get("jira_base_url") or "").strip().lower().rstrip("/"))
    return m.group(0) if m else ""


def clean_batch_result(cfg, data, batch):
    """Keep only what belongs to this batch. Returns (topics, channel ids read, capped names)."""
    by_id = {c["id"]: c for c in batch}
    read = [cid for cid in clean_list(data.get("channels_read"), 20, 50) if cid in by_id]
    # Channels with more new messages than one run reads: the picture there is incomplete.
    capped = sorted({by_id[cid]["name"] for cid in clean_list(data.get("capped"), 20, 50) if cid in by_id})
    topics = []
    for u in data.get("topics") or []:
        if not isinstance(u, dict):
            continue
        cid, _, ts = clean(u.get("id"), 120).partition(":")
        if cid not in by_id:
            continue  # a topic for a channel that was not in this batch is not trusted
        u["channel"] = by_id[cid]["name"]  # the name comes from our list, not the model
        u["permalink"] = build_permalink(cfg, cid, ts)  # never the model's link
        topics.append(u)
    return topics, read, capped


def run_batch(cfg, env, server, prompt, batch):
    data, meta = call_claude(cfg, env, server, prompt, BATCH_TOOLS, "topics")
    topics, read, capped = clean_batch_result(cfg, data, batch)
    return topics, read, capped, meta


def read_batch_direct(cfg, store, state, slack, names, batch, now):
    """Read the batch's channels from Slack. Returns what the model needs and what was read.

    A channel that cannot be read is left out and is tried again at the next run.
    """
    lookback = now - dt.timedelta(hours=cfg["lookback_hours_first_run"])
    me = cfg.get("my_slack_id") if SLACK_USER_ID.match(str(cfg.get("my_slack_id") or "")) else ""
    blocks, read, capped, mine, failures = [], [], [], set(), []
    for c in batch:
        last = parse_iso(state.get("last_read", {}).get(c["id"]), None) or lookback
        try:
            messages, over = slack_source.read_channel(slack, c["id"], slack_ts(last), names, me=me)
        except slack_source.SlackError as e:
            failures.append("#%s: %s" % (c["name"], e))
            continue
        read.append(c["id"])
        if over:
            capped.append(c["id"])
        mine |= {(c["id"], ts) for ts in slack_source.mine_roots(messages)}
        if messages:
            head = "### %s | #%s | %s" % (c["id"], c["name"], "work" if c["private"] else "community")
            blocks.append("\n".join([head] + slack_source.format_messages(messages)))
    known = []
    for t, cid, ts, after in known_topics(store, set(read), now, lookback, known_limit(batch)):
        try:
            replies = slack_source.read_replies(slack, cid, ts, names, oldest=slack_ts(after), me=me)
        except slack_source.SlackError:
            continue  # the thread is asked again next run
        if replies:
            if any(r["mine"] for r in replies):
                mine.add((cid, ts))
            head = "### %s | %s | status=%s" % (t["id"], t.get("title", "")[:70], t.get("status", ""))
            known.append("\n".join([head] + slack_source.format_messages(replies, "    ")))
    return {"blocks": blocks, "known": known, "read": read, "capped": capped, "mine": mine,
            "failures": failures, "me": me}


def pack(parts, limit):
    """Group text parts into prompts of at most `limit` characters. Returns (groups, parts cut short)."""
    limit = max(2000, int(limit))
    groups, cut = [[]], 0
    size = 0
    for p in parts:
        if len(p) > limit:
            # One channel with more text than a call takes: keep the newest part.
            head, _, _ = p.partition("\n")
            p = head + "\n[older messages left out]\n" + p[-(limit - len(head) - 40):].partition("\n")[2]
            cut += 1
        if groups[-1] and size + len(p) > limit:
            groups.append([])
            size = 0
        groups[-1].append(p)
        size += len(p)
    return [g for g in groups if g], cut


def run_batch_direct(cfg, env, slack, names, store, state, batch, now):
    """Read the batch from Slack, then ask the model only when there is something new."""
    got = read_batch_direct(cfg, store, state, slack, names, batch, now)
    if batch and not got["read"]:
        raise RuntimeError(got["failures"][0])
    for f in got["failures"]:
        log("WARNING: not read, will retry next run: %s" % f)
    meta = {"cost_usd": 0.0, "denials": 0, "turns": 0}
    topics = []
    # Channel blocks and known-topic blocks are packed together: a call can hold both kinds.
    tagged = [("m", b) for b in got["blocks"]] + [("k", k) for k in got["known"]]
    groups, cut = pack([text for _, text in tagged], cfg["batch_chars"])
    kind_of = {}
    for kind, text in tagged:
        kind_of[text.partition("\n")[0]] = kind
    for group in groups:
        messages = [g for g in group if kind_of.get(g.partition("\n")[0]) == "m"]
        known = [g for g in group if kind_of.get(g.partition("\n")[0]) == "k"]
        prompt = render("prompt_text.md", now=iso(now),
                        messages="\n\n".join(messages) or "(nothing new)",
                        known_topics="\n\n".join(known) or "(none)") + task_prompt(cfg)
        data, m = ask_model(cfg, env, prompt, "topics")
        meta["cost_usd"] += m.get("cost_usd") or 0
        meta["turns"] += 1
        # What was read is a fact the collector knows. The model's own claim is not used.
        data["channels_read"], data["capped"] = got["read"], got["capped"]
        found, _, _ = clean_batch_result(cfg, data, batch)
        topics += found
    if got["me"]:
        # With your member id, "involves me" is decided from the messages. The model's own claim
        # only counts in a channel where you really wrote or were mentioned: a model can join
        # two threads into one topic, and then the topic id is not the thread you were in.
        mine_channels = {cid for cid, _ in got["mine"]}
        for u in topics:
            cid, _, ts = clean(u.get("id"), 120).partition(":")
            u["involves_me"] = (cid, ts) in got["mine"] or (u.get("involves_me") is True and cid in mine_channels)
    by_id = {c["id"]: c["name"] for c in batch}
    capped = sorted({by_id[cid] for cid in got["capped"]})
    if cut:
        log("WARNING: %d channel(s) had more text than batch_chars allows, the oldest part was left out" % cut)
    return topics, got["read"], capped, meta


# ---------------------------------------------------------------- jira

def jira_keys(store):
    """Well-formed Jira keys of the topics that are not quiet, newest topics first."""
    keys = []
    for t in store["topics"]:  # kept sorted newest first by merge
        if t.get("status") == "quiet" or t.get("category") == "Noise":
            continue
        for k in t.get("jira", []):
            if JIRA_KEY.match(k) and k not in keys:
                keys.append(k)
    return keys[:MAX_JIRA_KEYS]


def clean_jira_result(data, asked, now):
    """Keep only the keys we asked for, with a bounded status text and a known category."""
    out = {}
    for i in data.get("issues") or []:
        if not isinstance(i, dict):
            continue
        key, status = clean(i.get("key"), 30), clean(i.get("status"), 40)
        if key in asked and status:
            cat = i.get("category") if i.get("category") in JIRA_CATEGORIES else "indeterminate"
            out[key] = {"status": status, "category": cat, "at": iso(now)}
    return out


def refresh_jira(cfg, store, state, env, now):
    """Look up the status of the Jira tickets named in topics. Read only, one search call.

    Off unless both jira_server and jira_base_url are set. A failure never fails the run:
    the statuses from the last good lookup stay.
    """
    server, base = clean(cfg.get("jira_server"), 80), jira_base(cfg)
    if not server or not base or not re.fullmatch(r"[A-Za-z0-9_-]+", server):
        return
    last = parse_iso(state.get("jira_checked_at"), None)
    if last and now - last < dt.timedelta(minutes=cfg["jira_interval_minutes"]):
        return
    keys = jira_keys(store)
    known = {k: v for k, v in (store.get("jira_status") or {}).items() if isinstance(v, dict)}
    if keys:
        try:
            prompt = render("prompt_jira.md", site=base[len("https://"):], keys=", ".join(keys),
                            tool_select="select:" + ",".join(tool_names(server, JIRA_TOOLS)))
            data, meta = call_claude(cfg, env, server, prompt, JIRA_TOOLS, "issues")
            found = clean_jira_result(data, set(keys), now)
            known.update(found)
            log("jira: status for %d of %d tickets, cost $%.4f" % (len(found), len(keys), meta["cost_usd"]))
        except Exception as e:
            log("WARNING: Jira status lookup failed, keeping the old statuses: %s" % str(e)[:200])
            return
    # Forget tickets that no topic names any more.
    named = {k for t in store["topics"] for k in t.get("jira", [])}
    store["jira_status"] = {k: v for k, v in known.items() if k in named}
    state["jira_checked_at"] = iso(now)


# ---------------------------------------------------------------- merge

def link_created_tickets(store, actions_dir=None):
    """Tickets you created from the app (actions.py) are added to their topic, so the
    hourly status lookup covers them."""
    folder = actions_dir or os.path.join(DATA_DIR, "actions")
    try:
        names = [n for n in os.listdir(folder) if n.endswith(".json")]
    except OSError:
        return
    by_id = {t["id"]: t for t in store["topics"]}
    for name in names[:500]:
        a = load_json(os.path.join(folder, name), {})
        key = ((a.get("created") or {}).get("key") if isinstance(a, dict) else None) or ""
        t = by_id.get(a.get("topic_id")) if isinstance(a, dict) else None
        if t is not None and JIRA_KEY.match(str(key)):
            t["jira"] = sorted(set(t.get("jira", [])) | {key})


def set_status(topic, status, at):
    if topic.get("status") != status:
        topic["status"] = status
        topic.setdefault("status_log", []).append({"at": iso(at), "status": status})


def merge(store, updates, cfg, now):
    """Merge model output into the store and apply the time based rules."""
    by_id = {t["id"]: t for t in store["topics"]}
    names = [c["name"] for c in categories(cfg)]
    fallback = "Tech" if "Tech" in names else names[-1]
    for u in updates:
        if not isinstance(u, dict):
            continue
        tid = clean(u.get("id"), 120)
        if not tid:
            continue
        last = min(parse_iso(u.get("last_activity"), now), now)  # never in the future
        state = u.get("state") if u.get("state") in STATES else "debating"
        t = by_id.get(tid)
        is_new = t is None
        if is_new:
            t = {
                "id": tid, "first_seen": iso(now), "timeline": [],
                "status_log": [], "status": None, "tagged": [], "jira": [],
            }
            by_id[tid] = t
        prev_last = parse_iso(t.get("last_activity"), None)
        has_new_activity = is_new or prev_last is None or last > prev_last
        if prev_last is not None and last < prev_last:
            last = prev_last  # never move last_activity backwards

        for key, limit in (("channel", 80), ("title", 120), ("summary", 500)):
            value = clean(u.get(key), limit)
            if value:
                t[key] = value
        if u.get("category") in names or u.get("category") == NOISE:
            t["category"] = u["category"]
        t.setdefault("category", fallback)
        link = safe_permalink(u.get("permalink"))
        if link:
            t["permalink"] = link
        t["state"] = state
        t["last_activity"] = iso(last)
        t["tagged"] = sorted(set(t.get("tagged", [])) | set(clean_list(u.get("tagged"))))
        t["jira"] = sorted(set(t.get("jira", [])) | set(clean_list(u.get("jira"), 30)))
        if u.get("involves_me") is True:
            t["involves_me"] = True  # sticky: once you were part of a topic, it stays yours
        fired = u.get("alert_fired")
        if isinstance(fired, int) and not isinstance(fired, bool) and fired > 0 and has_new_activity:
            # How often an automated alert fired, added up over the runs.
            t["fired_count"] = min(int(t.get("fired_count") or 0) + min(fired, 200), 9999)

        # New debate points. For a known topic, only accept points newer than what is
        # stored, so a model that repeats or rewords old points does not duplicate them.
        newest_stored = max([p["ts"] for p in t["timeline"]], default="")
        added = 0
        for p in (u.get("new_points") or []):
            if not isinstance(p, dict):
                continue
            ts = iso(min(parse_iso(p.get("ts"), last), now))
            point = clean(p.get("point"), 300)
            if point and ts > newest_stored:
                t["timeline"].append({"ts": ts, "who": clean(p.get("who"), 60) or "?", "point": point})
                added += 1
        t["timeline"].sort(key=lambda p: p["ts"])
        t["timeline"] = t["timeline"][-MAX_TIMELINE_POINTS:]

        current = t.get("status")
        if current == "quiet":
            if has_new_activity:
                set_status(t, "reopened", now)
        elif current == "reopened":
            if has_new_activity:  # the discussion moved on after the reopen
                set_status(t, state, now)
        else:
            set_status(t, state, now)
        if has_new_activity or added:
            t["changed_at"] = iso(now)

    # Time based rules, applied to everything, not decided by the model.
    quiet_cut = now - dt.timedelta(hours=cfg["quiet_after_hours"])
    forget_cut = now - dt.timedelta(days=cfg["forget_after_days"])
    kept = []
    for t in by_id.values():
        last = parse_iso(t.get("last_activity"), now)
        if last < forget_cut:
            continue
        if last < quiet_cut and t.get("status") != "quiet":
            set_status(t, "quiet", now)
        # Links are built from ids we trust, so a changed slack_workspace applies to old topics too.
        cid, _, ts = t["id"].partition(":")
        if CHANNEL_ID.match(cid):
            t["permalink"] = build_permalink(cfg, cid, ts)
        kept.append(t)
    kept.sort(key=lambda x: x.get("last_activity", ""), reverse=True)
    store["topics"] = kept
    return store


# ---------------------------------------------------------------- main

def load_store():
    store = load_json(TOPICS_PATH, empty_store())
    if not isinstance(store, dict) or store.get("demo"):
        return empty_store()  # demo data must never mix with real data
    store.setdefault("topics", [])
    return store


def open_slack(cfg):
    """The direct Slack reader when the config asks for it, otherwise None."""
    if cfg["source"] != "slack_api":
        return None
    token = localkeys.read_secret("slack-token", DATA_DIR)
    if not token:
        raise RuntimeError("source is slack_api but no Slack token was found. See the README, "
                           "section \"Without Claude\"")
    return slack_source.Slack(token)


def collect(cfg, store, state, env, server, now, slack=None):
    """One full run. Returns a one line summary. Raises only if nothing could be read."""
    channels = get_channels(cfg, state, env, server, now, slack)
    selected = select_channels(channels, cfg)
    due = due_channels(selected, state, cfg, now, store)
    batches = chunk(due, cfg["batch_size"])
    log("collecting: %d channels selected, %d due now, %d batches (model=%s)"
        % (len(selected), len(due), len(batches), model_label(cfg)))

    updates, read_ids, capped, errors = [], [], [], []
    totals = {"cost": 0.0, "denials": 0}
    names = slack_source.Names(slack, state.setdefault("slack_users", {})) if slack is not None else None

    def run_wave(wave):
        """Run these batches in parallel. Returns the channels a model was given but did not read."""
        skipped = []
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, int(cfg["parallel_calls"]))) as pool:
            if slack is not None:
                futures = {pool.submit(run_batch_direct, cfg, env, slack, names, store, state, b, now): b
                           for b in wave}
            else:
                futures = {pool.submit(run_batch, cfg, env, server,
                                       build_batch_prompt(cfg, store, state, server, b, now), b): b for b in wave}
            for future in concurrent.futures.as_completed(futures):
                batch = futures[future]
                label = ",".join(c["name"] for c in batch)
                try:
                    topics, read, over, meta = future.result()
                except Exception as e:
                    errors.append(str(e)[:200])
                    log("batch FAILED (%s): %s" % (label, str(e)[:200]))
                    continue
                updates.extend(topics)
                read_ids.extend(read)
                capped.extend(over)
                totals["cost"] += meta["cost_usd"]
                totals["denials"] += meta["denials"]
                skipped += [c for c in batch if c["id"] not in read]
                log("batch ok: read %d/%d channels, %d topics, $%.4f (%s)"
                    % (len(read), len(batch), len(topics), meta["cost_usd"], label))
        return skipped

    skipped = run_wave(batches)
    if skipped and slack is None:
        # A model can skip channels in a long list. Ask for those again, once, in small batches.
        log("asking again for %d skipped channel(s): %s" % (len(skipped), ",".join(c["name"] for c in skipped)))
        run_wave(chunk(skipped, RETRY_BATCH_SIZE))
    cost, denials = totals["cost"], totals["denials"]

    if batches and not read_ids:
        raise RuntimeError("no channel could be read. First error: %s"
                           % (errors[0] if errors else "the model reported no channels"))
    merge(store, updates, cfg, now)
    for cid in read_ids:
        state.setdefault("last_read", {})[cid] = iso(now)
    note_reads(state, selected, read_ids, updates, now, store)
    store["coverage"] = coverage(channels, selected, due, read_ids, capped, cfg, now)
    store["coverage"]["asleep"] = sorted(c["name"] for c in selected if is_asleep(c, state, cfg, now))
    if capped:
        log("WARNING: more new messages than one run reads in: %s" % ", ".join(sorted(set(capped))))
    link_created_tickets(store)
    refresh_jira(cfg, store, state, env, now)
    return ("%d/%d due channels read (%d selected), %d updates, %d topics stored, cost $%.4f, "
            "denied tool calls %d" % (len(read_ids), len(due), len(selected), len(updates),
                                      len(store["topics"]), cost, denials))


def coverage(channels, selected, due, read_ids, capped, cfg, now):
    """What the last run covered, and what is left out on purpose. Shown in the app."""
    chosen = {c["id"] for c in selected}
    muted = {norm_name(n) for n in cfg["mute_channels"]}
    skipped = [c["name"] for c in channels if c["id"] not in chosen and not c.get("group")]
    return {
        "at": iso(now), "channels_selected": len(selected), "channels_due": len(due),
        "channels_read": len(read_ids), "channels_member": len([c for c in channels if not c.get("group")]),
        "private_skipped": sorted(n for n in skipped if n not in muted),
        "muted": sorted(n for n in skipped if n in muted),
        "capped": sorted(set(capped)),
    }


def dry_run(cfg, store, state):
    server = cfg["slack_server"] if cfg["slack_server"] != "auto" else "<detected-on-first-run>"
    now = now_utc()
    check_setup(cfg)
    print("Slack is read by: %s. Model: %s\n" % (
        "the collector, with your Slack token" if cfg["source"] == "slack_api" else "Claude's Slack connector",
        model_label(cfg)))
    channels = state.get("channels") or []
    if not channels:
        print("No saved channel list yet. The first real run asks Slack for it.")
        print("Private channels allowed by config: %s" % (cfg["private_channels"] or "(none)"))
        return 0
    selected = select_channels(channels, cfg)
    due = due_channels(selected, state, cfg, now, store)
    skipped = [c["name"] for c in channels if c not in selected]
    if not is_active_time(cfg, dt.datetime.now()):
        print("Outside the working hours in the config: a scheduled run would do nothing now.\n")
    asleep = [c["name"] for c in selected if is_asleep(c, state, cfg, now)]
    if asleep:
        print("Asleep (no topic for %s days, checked every %s hours): %s\n"
              % (cfg["sleep_after_days"], cfg["sleep_interval_hours"], ", ".join(asleep)))
    print("Would read now (%d of %d selected):" % (len(due), len(selected)))
    for c in due:
        kind = "group  " if c.get("group") else "private" if c["private"] else "public "
        print("  %s #%s" % (kind, c["name"]))
    print("\nNever read (muted, or private and not in private_channels): %s"
          % (", ".join(skipped) or "(none)"))
    print("Group chats: only those in group_chats are read (%s). No 1-on-1 DMs, ever."
          % (", ".join(cfg["group_chats"]) or "none"))
    batches = chunk(due, cfg["batch_size"])
    if batches and cfg["source"] == "slack_api":
        print("\nA dry run does not call Slack, so there are no messages to show. The model would get "
              "the text of new messages and this task:\n\n%s" % task_prompt(cfg))
    elif batches:
        prompt = build_batch_prompt(cfg, store, state, server, batches[0], now)
        print("\n--- prompt for batch 1 of %d ---\n%s" % (len(batches), prompt))
        print("--- command (prompt elided) ---")
        print(" ".join(c if c != prompt else "<prompt>"
                       for c in build_command(cfg, prompt, server, BATCH_TOOLS)))
    return 0


def main():
    os.makedirs(DATA_DIR, exist_ok=True)
    cfg = dict(DEFAULTS)
    cfg.update(load_json(CONFIG_PATH, {}))
    store = load_store()
    state = load_json(STATE_PATH, {})
    if "--dry-run" in sys.argv:
        return dry_run(cfg, store, state)

    # Outside the working hours a scheduled run does nothing and costs nothing.
    # The refresh button (force file) and `--force` still run.
    forced = "--force" in sys.argv
    try:
        os.remove(FORCE_PATH)
        forced = True
    except OSError:
        pass
    if not forced and not is_active_time(cfg, dt.datetime.now()):
        return 0

    # Worst case: channel list call plus every batch wave hitting its timeout.
    if not acquire_lock(stale_after=cfg["timeout_seconds_per_call"] * 4 + 300):
        log("another run is active, exiting")
        return 0
    started = now_utc()
    env = claude_env()
    try:
        check_setup(cfg)
        slack = open_slack(cfg)
        server = resolve_slack_server(cfg, env) if slack is None else ""
        summary = collect(cfg, store, state, env, server, started, slack)
        store["last_run"] = iso(started)
        store["updated_at"] = iso(now_utc())
        store["last_error"] = None
        store["jira_base_url"] = jira_base(cfg)
        store["categories"] = [{"name": c["name"], "urgent": c["urgent"]} for c in categories(cfg)]
        store["my_names"] = clean_list(cfg.get("my_names"), 60, 5)
        write_json_atomic(TOPICS_PATH, store)
        write_json_atomic(STATE_PATH, state)
        log("ok: " + summary)
        return 0
    except Exception as e:  # keep the old data, surface the error to the app
        log("ERROR: %s" % e)
        failed = load_store()  # reload, so a half finished merge is never saved
        failed["last_error"] = {"at": iso(now_utc()), "message": str(e)[:300]}
        write_json_atomic(TOPICS_PATH, failed)
        return 1
    finally:
        release_lock()


if __name__ == "__main__":
    sys.exit(main())
