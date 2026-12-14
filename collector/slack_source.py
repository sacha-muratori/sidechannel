"""Read Slack directly with a token, without a model in between.

READ ONLY: `Slack.call` refuses every method that is not on READ_METHODS.
1-on-1 direct messages are never listed and never read.

The token needs these read scopes: channels:read, channels:history, groups:read,
groups:history, users:read, and for group chats mpim:read, mpim:history.

Standard library only.
"""
import json
import re
import time
import urllib.error
import urllib.request
from urllib.parse import urlencode

API = "https://slack.com/api/"
READ_METHODS = frozenset(["auth.test", "users.conversations", "conversations.history",
                          "conversations.replies", "users.info"])
TOKEN = re.compile(r"^xox[bp]-[A-Za-z0-9-]{10,250}$")
SKIP_SUBTYPES = frozenset(["channel_join", "channel_leave", "channel_topic", "channel_purpose",
                           "channel_name", "channel_archive", "pinned_item", "bot_add", "bot_remove"])
MAX_TEXT = 1200          # characters kept per message
MAX_REPLIES = 50         # replies read per thread
MAX_USERS = 3000         # names remembered between runs


class SlackError(RuntimeError):
    pass


class Slack:
    def __init__(self, token, opener=urllib.request.urlopen, sleep=time.sleep, timeout=30):
        if not TOKEN.match(token or ""):
            raise SlackError("no usable Slack token found. It must start with xoxp- or xoxb-")
        self._token, self._opener, self._sleep, self._timeout = token, opener, sleep, timeout

    def call(self, method, **params):
        if method not in READ_METHODS:
            raise SlackError("refused: %s is not a read method" % method)
        url = API + method + "?" + urlencode({k: v for k, v in params.items() if v not in (None, "")})
        # The token goes in a header, never in the address.
        req = urllib.request.Request(url, headers={"Authorization": "Bearer " + self._token})
        for attempt in (1, 2, 3):
            try:
                with self._opener(req, timeout=self._timeout) as resp:
                    data = json.loads(resp.read().decode("utf-8", "replace"))
                break
            except urllib.error.HTTPError as e:
                if e.code == 429 and attempt < 3:
                    try:
                        wait = float(e.headers.get("Retry-After", "5"))
                    except (TypeError, ValueError):
                        wait = 5.0
                    self._sleep(min(max(wait, 1.0), 30.0))
                    continue
                raise SlackError("Slack answered HTTP %d for %s" % (e.code, method))
            except (urllib.error.URLError, OSError) as e:
                raise SlackError("cannot reach Slack: %s" % str(getattr(e, "reason", e))[:120])
            except json.JSONDecodeError:
                raise SlackError("Slack did not answer with JSON for %s" % method)
        if not isinstance(data, dict) or not data.get("ok"):
            error = str(data.get("error") if isinstance(data, dict) else "bad answer")[:60]
            hint = ""
            if error == "missing_scope":
                hint = " (the token lacks the scope %s)" % str(data.get("needed", "?"))[:60]
            elif error in ("invalid_auth", "token_revoked", "token_expired", "not_authed", "account_inactive"):
                hint = " (the Slack token is no longer valid)"
            raise SlackError("Slack refused %s: %s%s" % (method, error, hint))
        return data


def list_channels(slack, allowed_groups=()):
    """Channels the token's user is a member of, in the shape `collect.clean_channels` expects.

    Group chats are asked for only when the user allow-listed some, and only the allow-listed
    ones are returned. The type "im" (1-on-1 chats) is never asked for.
    """
    allowed = {str(n).strip().lstrip("#").lower() for n in allowed_groups}
    types = "public_channel,private_channel" + (",mpim" if allowed else "")
    out, cursor = [], ""
    for _ in range(20):  # at most 4000 channels
        data = slack.call("users.conversations", types=types, exclude_archived="true", limit=200, cursor=cursor)
        for c in data.get("channels") or []:
            if not isinstance(c, dict) or c.get("is_im"):
                continue
            if c.get("is_mpim"):
                names = {str(c.get(k) or "").lower() for k in ("name", "name_normalized")}
                match = sorted(names & allowed)
                if match:
                    out.append({"id": c.get("id"), "name": match[0], "private": True, "kind": "group"})
                continue
            out.append({"id": c.get("id"), "name": c.get("name"),
                        "private": bool(c.get("is_private") or c.get("is_group"))})
        cursor = (data.get("response_metadata") or {}).get("next_cursor") or ""
        if not cursor:
            break
    return out


class Names:
    """Slack user ids to display names, remembered in state.json so each id is asked once."""

    def __init__(self, slack, cache):
        self._slack, self.cache = slack, cache if isinstance(cache, dict) else {}

    def get(self, user_id):
        if not user_id:
            return "?"
        if user_id not in self.cache:
            try:
                user = self._slack.call("users.info", user=user_id).get("user") or {}
                profile = user.get("profile") or {}
                name = profile.get("display_name") or user.get("real_name") or profile.get("real_name") \
                    or user.get("name") or user_id
            except SlackError:
                return user_id  # not remembered: asked again next run
            if len(self.cache) < MAX_USERS:
                self.cache[user_id] = " ".join(str(name).split())[:60]
            else:
                return " ".join(str(name).split())[:60]
        return self.cache[user_id]


def plain_text(text, names):
    """Slack markup to plain text: <@U1> becomes @Name, links keep their label."""
    text = str(text or "")
    text = re.sub(r"<@([UW][A-Z0-9]+)(?:\|[^>]*)?>", lambda m: "@" + names.get(m.group(1)), text)
    text = re.sub(r"<#[CG][A-Z0-9]+\|([^>]*)>", r"#\1", text)
    text = re.sub(r"<!(here|channel|everyone)(?:\|[^>]*)?>", r"@\1", text)
    text = re.sub(r"<(https?://[^|>]+)\|([^>]+)>", r"\2 (\1)", text)
    text = re.sub(r"<(https?://[^>]+)>", r"\1", text)
    return text.replace("&lt;", "<").replace("&gt;", ">").replace("&amp;", "&")


def message_text(msg, names):
    """The text of a message. Alerts from bots often carry it in attachments, so include those."""
    parts = [plain_text(msg.get("text"), names)]
    for a in (msg.get("attachments") or [])[:5]:
        if isinstance(a, dict):
            piece = " ".join(plain_text(a.get(k), names) for k in ("title", "text") if a.get(k)) \
                or plain_text(a.get("fallback"), names)
            if piece and piece not in parts[0]:
                parts.append(piece)
    for f in (msg.get("files") or [])[:5]:
        if isinstance(f, dict) and f.get("name"):
            parts.append("[file: %s]" % str(f["name"])[:80])
    return " ".join(" | ".join(p for p in parts if p.strip()).split())[:MAX_TEXT]


def simplify(msg, names, me=""):
    """One Slack message as a small dict, or None for joins, leaves and the like."""
    if not isinstance(msg, dict) or msg.get("subtype") in SKIP_SUBTYPES or not msg.get("ts"):
        return None
    user = msg.get("user") or ""
    who = names.get(user) if user else str(msg.get("username") or (msg.get("bot_profile") or {}).get("name") or "bot")
    raw = json.dumps([msg.get("text"), msg.get("attachments")]) if me else ""
    return {"ts": str(msg["ts"]), "thread_ts": str(msg.get("thread_ts") or msg["ts"]),
            "who": " ".join(who.split())[:60], "text": message_text(msg, names),
            "mine": bool(me) and (user == me or ("<@%s>" % me) in raw or ("<@%s|" % me) in raw),
            "reply_count": int(msg.get("reply_count") or 0), "replies": []}


def read_replies(slack, channel_id, thread_ts, names, oldest="", me=""):
    """Replies of one thread, oldest first, without the parent message."""
    data = slack.call("conversations.replies", channel=channel_id, ts=thread_ts, oldest=oldest, limit=MAX_REPLIES)
    out = []
    for m in data.get("messages") or []:
        s = simplify(m, names, me)
        if s and s["ts"] != thread_ts:
            out.append(s)
    return sorted(out, key=lambda m: float(m["ts"]))


def read_channel(slack, channel_id, oldest, names, me="", pages=2, limit=100):
    """New top-level messages of a channel since `oldest`, oldest first, each with its replies.

    Returns (messages, capped). `capped` is true when there were more new messages than
    `pages` pages hold, so the oldest part of the new messages was not read.
    """
    found, cursor, capped = [], "", False
    for page in range(pages):
        data = slack.call("conversations.history", channel=channel_id, oldest=oldest, limit=limit, cursor=cursor)
        found += data.get("messages") or []
        cursor = (data.get("response_metadata") or {}).get("next_cursor") or ""
        if not (data.get("has_more") and cursor):
            break
        capped = page == pages - 1
    messages = []
    for m in found:
        s = simplify(m, names, me)
        if s is None or s["thread_ts"] != s["ts"]:
            continue  # a reply that was also sent to the channel: it comes with its thread
        if s["reply_count"] > 0:
            try:
                s["replies"] = read_replies(slack, channel_id, s["ts"], names, me=me)
            except SlackError:
                s["replies"] = []  # the parent is still worth reporting
        messages.append(s)
    return sorted(messages, key=lambda m: float(m["ts"])), capped


def stamp(ts):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(float(ts)))


def format_messages(messages, indent=""):
    lines = []
    for m in messages:
        lines.append("%s[%s %s] %s: %s" % (indent, m["ts"], stamp(m["ts"]), m["who"], m["text"] or "(no text)"))
        lines += format_messages(m.get("replies") or [], indent + "    ")
    return lines


def mine_roots(messages):
    """The thread roots (ts) in which the reader wrote or was @-mentioned."""
    return {m["ts"] for m in messages if m["mine"] or any(r["mine"] for r in m.get("replies") or [])}
