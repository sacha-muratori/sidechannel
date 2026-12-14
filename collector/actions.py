#!/usr/bin/env python3
"""Sidechannel actions: what you can do with one topic, on request. Never run on a schedule.

    actions.py ticket <topic id>          draft a Jira ticket: looks for an existing ticket and an epic first
    actions.py create <topic id>          create the drafted ticket in Jira (the one write, after your click)
    actions.py comment <topic id> <KEY>   add the drafted update as a comment to an existing ticket
    actions.py investigate <topic id>     read logs and code, write a hypothesis (minutes, costs more)

The result is stored in <data>/actions/<name>.json, which the app shows. Rules:
- `ticket` only gets a Jira search tool. `create` only gets the create tool, `comment` only the comment tool.
- `investigate` gets file reading inside `investigate_dirs` and the shell commands in
  `investigate_log_commands`, nothing else. It cannot edit files and has no Slack or Jira tool.
- A ticket is created once per topic. A comment only goes to a ticket the draft step found.
"""
import datetime as dt
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import collect  # noqa: E402

ACTIONS_DIR = os.path.join(collect.DATA_DIR, "actions")
TYPES = ("Bug", "Story", "Task")
PROJECT_KEY = re.compile(r"^[A-Z][A-Z0-9]{1,14}$")
LOG_COMMAND = re.compile(r"^[a-z0-9][a-z0-9 _.-]{1,60}$")
MAX_DESCRIPTION = 12000
MAX_INVESTIGATION = 12000
MARK = "Unverified AI pre-analysis"
# The read-only log commands of each cloud provider (config key investigate_cloud).
CLOUD_LOG_COMMANDS = {
    "gcloud": ["gcloud logging read"],
    "aws": ["aws logs filter-log-events", "aws logs get-log-events", "aws logs describe-log-groups"],
    "azure": ["az monitor log-analytics query"],
}


def text_block(value, limit):
    """Model output is untrusted: a bounded text that keeps its line breaks."""
    if not isinstance(value, str):
        return ""
    lines = [" ".join(line.split()) if not line.startswith(("    ", "\t")) else line.rstrip()
             for line in value.replace("\r", "").split("\n")]
    return "\n".join(lines).strip()[:limit]


def action_path(topic_id, folder=None):
    name = hashlib.sha1(topic_id.encode("utf-8")).hexdigest()[:20] + ".json"
    return os.path.join(folder or ACTIONS_DIR, name)


def load_action(topic_id, folder=None):
    a = collect.load_json(action_path(topic_id, folder), {})
    if not isinstance(a, dict):
        a = {}
    a["topic_id"] = topic_id
    return a


def save_action(a, folder=None):
    os.makedirs(folder or ACTIONS_DIR, exist_ok=True)
    collect.write_json_atomic(action_path(a["topic_id"], folder), a)


def find_topic(store, topic_id):
    for t in store["topics"]:
        if t.get("id") == topic_id:
            return t
    raise RuntimeError("this topic is no longer stored")


def topic_text(store, topic):
    """What the model gets to know about the topic: the stored summary and timeline, as JSON."""
    keep = ("title", "summary", "channel", "category", "status", "first_seen", "last_activity",
            "fired_count", "permalink", "jira", "status_log")
    main = {k: topic.get(k) for k in keep if topic.get(k) not in (None, [], "")}
    main["timeline"] = (topic.get("timeline") or topic.get("events") or [])[-collect.MAX_TIMELINE_POINTS:]
    # Other topics of the same channel: the model picks the ones that are the same problem.
    others = [t for t in store["topics"] if t.get("channel") == topic.get("channel") and t is not topic]
    others.sort(key=lambda t: t.get("last_activity") or "", reverse=True)
    earlier = [{k: t.get(k) for k in ("title", "summary", "first_seen", "last_activity", "fired_count", "permalink")
                if t.get(k)} for t in others[:8]]
    return json.dumps({"topic": main, "other_topics_in_the_same_channel": earlier}, indent=1, ensure_ascii=False)


def jira_setup(cfg):
    server, base = collect.clean(cfg.get("jira_server"), 80), collect.jira_base(cfg)
    project = collect.clean(cfg.get("ticket_project"), 20).upper()
    if not server or not base or not PROJECT_KEY.match(project):
        raise RuntimeError("tickets are not set up: set jira_server, jira_base_url and ticket_project in config.json")
    scope = collect.clean(cfg.get("ticket_scope_jql"), 300) or "project = %s" % project
    return server, base[len("https://"):], project, scope


def with_model(cfg, model_key, budget_key):
    c = dict(cfg)
    c["model"] = collect.clean(cfg.get(model_key), 60) or cfg["model"]
    c["max_budget_usd_per_call"] = float(cfg.get(budget_key) or cfg["max_budget_usd_per_call"])
    return c


def tool_select(server, tools):
    return "select:" + ",".join(collect.tool_names(server, tools))


# ---------------------------------------------------------------- ticket draft

def clean_issue(i, limit=200):
    if not isinstance(i, dict) or not collect.JIRA_KEY.match(str(i.get("key") or "")):
        return None
    return {"key": i["key"], "summary": collect.clean(i.get("summary"), limit),
            "status": collect.clean(i.get("status"), 40), "why": collect.clean(i.get("why"), 240)}


def clean_draft(data, project, now):
    """The model's draft, cut to fixed shapes and lengths. Keys must be well formed."""
    existing = [c for c in (clean_issue(i) for i in (data.get("existing") or [])[:5]) if c]
    seen = {e["key"] for e in existing}
    related = [c for c in (clean_issue(i) for i in (data.get("related") or [])[:6]) if c and c["key"] not in seen]
    epics = [c for c in (clean_issue(i) for i in (data.get("epics") or [])[:6]) if c]
    epics = [e for e in epics if e["key"].startswith(project + "-")]
    kind = data.get("type") if data.get("type") in TYPES else "Task"
    title = collect.clean(data.get("title"), 200)
    description = text_block(data.get("description"), MAX_DESCRIPTION)
    if not title or not description:
        raise RuntimeError("the draft came back without a title or a description")
    return {
        "at": collect.iso(now), "project": project, "existing": existing, "related": related, "epics": epics,
        "epic": epics[0]["key"] if epics else "", "type": kind, "title": title,
        "labels": collect.clean_list(data.get("labels"), 40, 8),
        "components": collect.clean_list(data.get("components"), 60, 4),
        "description": description, "comment": text_block(data.get("comment"), 3000),
    }


def draft_ticket(cfg, env, store, topic, now, call=collect.call_claude):
    server, site, project, scope = jira_setup(cfg)
    prompt = collect.render(
        "prompt_ticket.md", site=site, project=project, scope=scope,
        conventions=collect.clean(cfg.get("ticket_conventions"), 1500) or "(none given: follow what similar tickets in the scope look like)",
        tool_select=tool_select(server, collect.JIRA_TOOLS), topic=topic_text(store, topic))
    data, meta = call(with_model(cfg, "ticket_model", "ticket_budget_usd"), env, server, prompt,
                      collect.JIRA_TOOLS, "existing")
    draft = clean_draft(data, project, now)
    draft["cost_usd"] = meta["cost_usd"]
    return draft


# ---------------------------------------------------------------- create and comment

def full_description(a):
    """The ticket text: your (possibly edited) draft, then the investigation, clearly marked."""
    parts = [a["ticket"]["description"]]
    inv = (a.get("investigation") or {}).get("text")
    if inv:
        parts.append("---\n\n## %s\n\nWritten by an AI model from logs and code. Nobody has checked it. "
                     "Treat it as a lead, not as a finding.\n\n%s" % (MARK, inv))
    parts.append("---\n\nDrafted with Sidechannel from the Slack thread and reviewed by a person before it was created.")
    return "\n\n".join(parts)[:30000]


def create_arguments(cfg, a):
    """The exact arguments of the one create call. Everything is validated again here,
    because the app may have saved an edited draft."""
    _, site, project, _ = jira_setup(cfg)
    t = a.get("ticket") or {}
    title = collect.clean(t.get("title"), 200)
    if not title or not text_block(t.get("description"), MAX_DESCRIPTION):
        raise RuntimeError("there is no ticket draft for this topic yet")
    args = {"cloudId": site, "projectKey": project, "summary": title,
            "issueTypeName": t.get("type") if t.get("type") in TYPES else "Task",
            "contentFormat": "markdown", "description": full_description(a)}
    extra = {}
    labels = [x for x in collect.clean_list(t.get("labels"), 40, 8) if re.match(r"^[A-Za-z0-9_.-]+$", x)]
    if labels:
        extra["labels"] = labels
    components = collect.clean_list(t.get("components"), 60, 4)
    if components:
        extra["components"] = [{"name": c} for c in components]
    epic = str(t.get("epic") or "")
    if epic:
        if not (collect.JIRA_KEY.match(epic) and epic.startswith(project + "-")):
            raise RuntimeError("the epic key is not a ticket of project %s" % project)
        extra["parent"] = {"key": epic}
    if extra:
        args["additional_fields"] = extra
    return args


def write_call(cfg, env, tool, arguments, call):
    """One write to Jira: the model gets a single tool and the exact arguments."""
    server = collect.clean(cfg.get("jira_server"), 80)
    prompt = collect.render("prompt_write.md", tool=tool, tool_select=tool_select(server, [tool]),
                            arguments=json.dumps(arguments, indent=1, ensure_ascii=False))
    data, meta = call(cfg, env, server, prompt, [tool], "done")
    done = [d for d in data["done"] if isinstance(d, dict)]
    if not done or done[0].get("ok") is not True:
        raise RuntimeError("Jira did not accept it: %s"
                           % collect.clean((done[0] if done else {}).get("error"), 240))
    return done[0], meta


def create_ticket(cfg, env, a, now, call=collect.call_claude):
    if (a.get("created") or {}).get("key"):
        raise RuntimeError("a ticket was already created for this topic: %s" % a["created"]["key"])
    done, meta = write_call(cfg, env, "createJiraIssue", create_arguments(cfg, a), call)
    key = str(done.get("key") or "")
    if not collect.JIRA_KEY.match(key):
        raise RuntimeError("Jira answered, but without a ticket key. Check Jira before trying again")
    return {"key": key, "at": collect.iso(now), "mode": "new", "cost_usd": meta["cost_usd"]}


def comment_ticket(cfg, env, a, key, now, call=collect.call_claude):
    _, site, _, _ = jira_setup(cfg)
    t = a.get("ticket") or {}
    if key not in [e.get("key") for e in (t.get("existing") or []) + (t.get("related") or [])]:
        raise RuntimeError("%s is not one of the tickets the draft found" % key)
    body = text_block(t.get("comment"), 3000) or text_block(t.get("description"), 3000)
    if not body:
        raise RuntimeError("there is no drafted text to add")
    inv = (a.get("investigation") or {}).get("text")
    if inv:
        body += "\n\n**%s** (written by an AI model, not checked by a person):\n\n%s" % (MARK, inv[:6000])
    body += "\n\nAdded with Sidechannel from the Slack thread, reviewed by a person."
    _, meta = write_call(cfg, env, "addCommentToJiraIssue",
                         {"cloudId": site, "issueIdOrKey": key, "contentFormat": "markdown", "commentBody": body}, call)
    return {"key": key, "at": collect.iso(now), "mode": "comment", "cost_usd": meta["cost_usd"]}


# ---------------------------------------------------------------- investigation

def investigate_setup(cfg):
    dirs = [os.path.realpath(os.path.expanduser(str(d))) for d in (cfg.get("investigate_dirs") or [])[:12]]
    dirs = [d for d in dirs if os.path.isabs(d) and os.path.isdir(d) and d not in ("/", collect.HOME)]
    if not dirs:
        raise RuntimeError("investigations are not set up: list code folders in investigate_dirs in config.json")
    commands = list(CLOUD_LOG_COMMANDS.get(str(cfg.get("investigate_cloud") or ""), []))
    commands += [c for c in collect.clean_list(cfg.get("investigate_log_commands"), 60, 6)
                 if LOG_COMMAND.match(c) and c not in commands]
    return dirs, commands


def build_investigate_command(cfg, prompt, dirs, commands):
    allowed = ["Read", "Grep", "Glob"] + ["Bash(%s:*)" % c for c in commands]
    cmd = ["claude", "-p", prompt,
           "--model", collect.clean(cfg.get("investigate_model"), 60) or "sonnet",
           "--output-format", "json",
           # Reading only. Bash is there for the log commands alone: anything else is denied,
           # because a headless run cannot ask for permission.
           "--tools", "Read,Grep,Glob" + (",Bash" if commands else ""),
           "--allowedTools", ",".join(allowed),
           "--disallowedTools", "Edit,Write,NotebookEdit,WebFetch,WebSearch",
           "--strict-mcp-config",
           "--setting-sources", "project",
           "--max-budget-usd", str(float(cfg.get("investigate_budget_usd") or 3.0)),
           "--no-session-persistence"]
    for d in dirs:
        cmd += ["--add-dir", d]
    return cmd


def investigate(cfg, env, store, topic, now, run=subprocess.run):
    dirs, commands = investigate_setup(cfg)
    prompt = collect.render(
        "prompt_investigate.md", topic=topic_text(store, topic), dirs="\n".join("- " + d for d in dirs),
        commands="\n".join("- `%s ...`" % c for c in commands) or "(none: you have no log access, say so in the answer)",
        notes=collect.clean(cfg.get("investigate_notes"), 1500) or "(none)")
    started = time.time()
    # An empty working folder: the model's file tools start from nothing, not from the data folder.
    with tempfile.TemporaryDirectory(prefix="sidechannel-investigate-") as cwd:
        proc = run(build_investigate_command(cfg, prompt, dirs, commands), capture_output=True, text=True,
                   timeout=int(cfg.get("investigate_timeout_seconds") or 900), env=env, cwd=cwd)
    if not proc.stdout.strip():
        raise RuntimeError("claude exited %d with no output: %s" % (proc.returncode, proc.stderr.strip()[:300]))
    text, meta = collect.read_result(proc.stdout)
    return {"at": collect.iso(now), "text": text_block(text, MAX_INVESTIGATION), "cost_usd": meta["cost_usd"],
            "turns": meta["turns"], "denials": meta["denials"], "seconds": int(time.time() - started),
            "model": collect.clean(cfg.get("investigate_model"), 60) or "sonnet"}


# ---------------------------------------------------------------- main

def main(argv):
    if len(argv) < 3 or argv[1] not in ("ticket", "create", "comment", "investigate"):
        print(__doc__)
        return 2
    kind, topic_id = argv[1], argv[2]
    cfg = dict(collect.DEFAULTS)
    cfg.update(collect.load_json(collect.CONFIG_PATH, {}))
    now = collect.now_utc()
    a = load_action(topic_id)
    a.pop("error", None)
    try:
        env = collect.claude_env()
        if kind in ("ticket", "investigate"):
            store = collect.load_store()
            topic = find_topic(store, topic_id)
        if kind == "ticket":
            a["ticket"] = draft_ticket(cfg, env, store, topic, now)
        elif kind == "investigate":
            a["investigation"] = investigate(cfg, env, store, topic, now)
        elif kind == "create":
            a["created"] = create_ticket(cfg, env, a, now)
        else:
            a["created"] = comment_ticket(cfg, env, a, argv[3] if len(argv) > 3 else "", now)
        result = a.get({"ticket": "ticket", "investigate": "investigation"}.get(kind, "created")) or {}
        collect.log("action %s: ok, cost $%.4f" % (kind, result.get("cost_usd") or 0))
        return 0
    except subprocess.TimeoutExpired:
        a["error"] = {"at": collect.iso(now), "kind": kind, "message": "it took too long and was stopped"}
        return 1
    except Exception as e:
        a["error"] = {"at": collect.iso(now), "kind": kind, "message": str(e)[:300]}
        collect.log("action %s: ERROR %s" % (kind, str(e)[:200]))
        return 1
    finally:
        save_action(a)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
