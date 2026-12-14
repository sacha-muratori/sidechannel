#!/usr/bin/env python3
"""Tests for actions.py. Run: make test  (no network, no Jira, no claude)."""
import datetime as dt
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import actions  # noqa: E402
import collect  # noqa: E402

T0 = dt.datetime(2026, 12, 1, 12, 0, tzinfo=dt.timezone.utc)


def cfg(**extra):
    c = dict(collect.DEFAULTS)
    c.update(jira_server="claude_ai_Jira", jira_base_url="https://acme.atlassian.net", ticket_project="ABC",
             ticket_scope_jql="project = ABC AND labels = core", ticket_conventions="Title starts with [API].")
    c.update(extra)
    return c


def store():
    return {"topics": [
        {"id": "C1:1", "channel": "alerts", "title": "Import fails on stg", "summary": "Fired 4 times.",
         "permalink": "https://acme.slack.com/archives/C1/p1", "fired_count": 4,
         "timeline": [{"ts": "2026-12-01T10:00:00Z", "who": "Monitoring", "point": "Alert opened"}]},
        {"id": "C1:2", "channel": "alerts", "title": "Import failed last week", "summary": "Same alert."},
        {"id": "C2:1", "channel": "random", "title": "Lunch", "summary": "Pizza."},
    ]}


DRAFT = {
    "existing": [{"key": "ABC-10", "summary": "Reduce import errors", "status": "To Do", "why": "Same job."},
                 {"key": "not a key", "summary": "x"}],
    "related": [{"key": "ABC-11", "summary": "Import alerting"}, {"key": "ABC-10", "summary": "dup"}],
    "epics": [{"key": "ABC-2", "summary": "API maintenance"}, {"key": "XYZ-9", "summary": "Other project"}],
    "type": "Bug", "title": "[API] Import fails on stg", "labels": ["core"], "components": ["Backend"],
    "description": "**What happens**\n\nThe import fails.\n\n- one\n- two", "comment": "Fired again, 4 times.",
}


class DraftTest(unittest.TestCase):
    def draft(self, data=DRAFT, c=None):
        seen = {}

        def fake(cfg_, env, server, prompt, tools, key):
            seen.update(cfg=cfg_, server=server, prompt=prompt, tools=tools, key=key)
            return json.loads(json.dumps(data)), {"cost_usd": 0.07, "turns": 4, "denials": 0}
        s = store()
        return actions.draft_ticket(c or cfg(), {}, s, s["topics"][0], T0, call=fake), seen

    def test_the_draft_step_only_gets_the_search_tool(self):
        _, seen = self.draft()
        self.assertEqual(seen["tools"], ["searchJiraIssuesUsingJql"])
        self.assertEqual(seen["cfg"]["model"], "sonnet")

    def test_the_prompt_holds_scope_conventions_topic_and_earlier_topics_of_the_channel(self):
        _, seen = self.draft()
        for text in ("project = ABC AND labels = core", "Title starts with [API].", "Import fails on stg",
                     "Import failed last week", "acme.atlassian.net"):
            self.assertIn(text, seen["prompt"])
        self.assertNotIn("Pizza", seen["prompt"])

    def test_malformed_keys_and_epics_of_other_projects_are_dropped(self):
        d, _ = self.draft()
        self.assertEqual([e["key"] for e in d["existing"]], ["ABC-10"])
        self.assertEqual([e["key"] for e in d["related"]], ["ABC-11"])
        self.assertEqual([e["key"] for e in d["epics"]], ["ABC-2"])
        self.assertEqual(d["epic"], "ABC-2")

    def test_the_description_keeps_its_line_breaks(self):
        d, _ = self.draft()
        self.assertIn("\n- one\n- two", d["description"])
        self.assertEqual(d["cost_usd"], 0.07)

    def test_an_unknown_type_becomes_a_task(self):
        d, _ = self.draft(dict(DRAFT, type="Incident"))
        self.assertEqual(d["type"], "Task")

    def test_a_draft_without_a_title_is_an_error(self):
        with self.assertRaises(RuntimeError):
            self.draft(dict(DRAFT, title=""))

    def test_without_a_project_the_feature_is_off(self):
        with self.assertRaises(RuntimeError):
            self.draft(c=cfg(ticket_project=""))


def action(**extra):
    d = actions.clean_draft(json.loads(json.dumps(DRAFT)), "ABC", T0)
    a = {"topic_id": "C1:1", "ticket": d}
    a.update(extra)
    return a


class CreateTest(unittest.TestCase):
    def fake(self, answer):
        calls = []

        def call(cfg_, env, server, prompt, tools, key):
            calls.append({"prompt": prompt, "tools": tools, "key": key})
            return {"done": [answer]}, {"cost_usd": 0.01, "turns": 2, "denials": 0}
        return call, calls

    def test_the_create_call_gets_one_tool_and_the_exact_arguments(self):
        call, calls = self.fake({"ok": True, "key": "ABC-77"})
        done = actions.create_ticket(cfg(), {}, action(), T0, call=call)
        self.assertEqual(done["key"], "ABC-77")
        self.assertEqual(done["mode"], "new")
        self.assertEqual(calls[0]["tools"], ["createJiraIssue"])
        args = actions.create_arguments(cfg(), action())
        self.assertEqual(args["projectKey"], "ABC")
        self.assertEqual(args["issueTypeName"], "Bug")
        self.assertEqual(args["additional_fields"],
                         {"labels": ["core"], "components": [{"name": "Backend"}], "parent": {"key": "ABC-2"}})
        self.assertIn('"summary": "[API] Import fails on stg"', calls[0]["prompt"])

    def test_a_ticket_is_created_once_per_topic(self):
        call, calls = self.fake({"ok": True, "key": "ABC-78"})
        with self.assertRaises(RuntimeError):
            actions.create_ticket(cfg(), {}, action(created={"key": "ABC-77"}), T0, call=call)
        self.assertEqual(calls, [])

    def test_a_refused_create_is_an_error(self):
        call, _ = self.fake({"ok": False, "error": "Field parent is not allowed"})
        with self.assertRaisesRegex(RuntimeError, "parent is not allowed"):
            actions.create_ticket(cfg(), {}, action(), T0, call=call)

    def test_an_answer_without_a_key_is_an_error(self):
        call, _ = self.fake({"ok": True, "key": "done!"})
        with self.assertRaises(RuntimeError):
            actions.create_ticket(cfg(), {}, action(), T0, call=call)

    def test_an_edited_epic_of_another_project_is_refused(self):
        a = action()
        a["ticket"]["epic"] = "XYZ-1"
        with self.assertRaises(RuntimeError):
            actions.create_arguments(cfg(), a)

    def test_no_epic_means_no_parent(self):
        a = action()
        a["ticket"]["epic"] = ""
        self.assertNotIn("parent", actions.create_arguments(cfg(), a)["additional_fields"])

    def test_the_investigation_goes_into_the_ticket_marked_as_unverified(self):
        a = action(investigation={"text": "The cron job overlaps."})
        text = actions.create_arguments(cfg(), a)["description"]
        self.assertIn("Unverified AI pre-analysis", text)
        self.assertIn("Nobody has checked it", text)
        self.assertLess(text.index("The import fails."), text.index("The cron job overlaps."))

    def test_a_comment_only_goes_to_a_ticket_the_draft_found(self):
        call, calls = self.fake({"ok": True, "key": "ABC-10"})
        with self.assertRaises(RuntimeError):
            actions.comment_ticket(cfg(), {}, action(), "ABC-999", T0, call=call)
        self.assertEqual(calls, [])
        actions.comment_ticket(cfg(), {}, action(), "ABC-11", T0, call=call)
        done = actions.comment_ticket(cfg(), {}, action(), "ABC-10", T0, call=call)
        self.assertEqual((done["key"], done["mode"]), ("ABC-10", "comment"))
        self.assertEqual(calls[-1]["tools"], ["addCommentToJiraIssue"])
        self.assertIn("Fired again, 4 times.", calls[0]["prompt"])


class InvestigateTest(unittest.TestCase):
    def test_only_real_folders_and_plain_commands_are_accepted(self):
        with tempfile.TemporaryDirectory() as d:
            c = cfg(investigate_dirs=[d, "/", "~", "/no/such/folder"],
                    investigate_log_commands=["gcloud logging read", "rm -rf /; echo", "kubectl logs $(x)"])
            dirs, commands = actions.investigate_setup(c)
            self.assertEqual(dirs, [os.path.realpath(d)])
            self.assertEqual(commands, ["gcloud logging read"])

    def test_the_cloud_setting_brings_its_read_only_log_commands(self):
        with tempfile.TemporaryDirectory() as d:
            for cloud, first in (("gcloud", "gcloud logging read"), ("aws", "aws logs filter-log-events"),
                                 ("azure", "az monitor log-analytics query"), ("other", None)):
                _, commands = actions.investigate_setup(cfg(investigate_dirs=[d], investigate_cloud=cloud,
                                                            investigate_log_commands=["gcloud logging read"]))
                self.assertEqual(commands[0], first or "gcloud logging read")
                self.assertEqual(commands.count("gcloud logging read"), 1)
        for c in sum(actions.CLOUD_LOG_COMMANDS.values(), []):
            self.assertRegex(c, actions.LOG_COMMAND)

    def test_without_folders_it_is_off(self):
        with self.assertRaises(RuntimeError):
            actions.investigate_setup(cfg())

    def test_the_command_can_read_and_run_the_log_commands_and_nothing_else(self):
        cmd = actions.build_investigate_command(cfg(), "p", ["/repo"], ["gcloud logging read"])
        self.assertEqual(cmd[cmd.index("--tools") + 1], "Read,Grep,Glob,Bash")
        self.assertEqual(cmd[cmd.index("--allowedTools") + 1], "Read,Grep,Glob,Bash(gcloud logging read:*)")
        self.assertIn("Edit,Write", cmd[cmd.index("--disallowedTools") + 1])
        self.assertIn("--strict-mcp-config", cmd)
        self.assertEqual(cmd[cmd.index("--add-dir") + 1], "/repo")
        self.assertEqual(cmd[cmd.index("--max-budget-usd") + 1], "3.0")
        no_logs = actions.build_investigate_command(cfg(), "p", ["/repo"], [])
        self.assertEqual(no_logs[no_logs.index("--tools") + 1], "Read,Grep,Glob")

    def test_the_result_is_stored_with_its_cost(self):
        class Proc:
            returncode, stderr = 0, ""
            stdout = json.dumps({"type": "result", "result": "**Most likely cause**: overlap.",
                                 "total_cost_usd": 0.81, "num_turns": 19})
        seen = {}

        def run(cmd, **kw):
            seen.update(cmd=cmd, cwd=kw["cwd"], timeout=kw["timeout"])
            return Proc()
        with tempfile.TemporaryDirectory() as d:
            s = store()
            r = actions.investigate(cfg(investigate_dirs=[d]), {}, s, s["topics"][0], T0, run=run)
        self.assertEqual((r["cost_usd"], r["turns"]), (0.81, 19))
        self.assertIn("overlap", r["text"])
        self.assertNotEqual(seen["cwd"], collect.DATA_DIR)
        self.assertEqual(seen["timeout"], 900)


class StoreTest(unittest.TestCase):
    def test_actions_are_saved_per_topic_and_a_created_key_joins_the_topic(self):
        with tempfile.TemporaryDirectory() as d:
            actions.save_action({"topic_id": "C1:1", "created": {"key": "ABC-77"}}, d)
            actions.save_action({"topic_id": "C2:1", "created": {"key": "not a key"}}, d)
            self.assertEqual(actions.load_action("C1:1", d)["created"]["key"], "ABC-77")
            self.assertEqual(actions.load_action("C9:9", d), {"topic_id": "C9:9"})
            s = store()
            s["topics"][0]["jira"] = ["ABC-5"]
            collect.link_created_tickets(s, d)
            self.assertEqual(s["topics"][0]["jira"], ["ABC-5", "ABC-77"])
            self.assertFalse(s["topics"][2].get("jira"))


if __name__ == "__main__":
    unittest.main()
