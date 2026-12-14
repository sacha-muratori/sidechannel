## Task

1. Group the new messages into topics. A topic is one conversation: usually a Slack thread, or a short burst of related messages. For a message with thread replies, read the thread before you summarise it.
2. Automated alerts: make ONE topic per kind of alert (for example "Datastore latency alert on prod"), not one per firing. If a known topic above is the same kind of alert, reuse its `id`. Say in the summary whether it is open or closed now and whether a person reacted. Set `alert_fired` to the number of times it opened in the new messages. Write at most two `new_points` for it, which sum up the firings (how many, where, open or closed), not one point per message.
3. Ignore greetings, memes, joins and leaves, and chatter with no content. A message that has thread replies, or that asks a question, is never chatter: always return it as a topic (category `Noise` if it has no value), so its later replies are seen.
4. Classify each topic with a category:
{categories}
   - `Noise`: not useful (bots with no signal, jokes). Still return it so it is not re-read.
5. Set `state`, your judgement of where the discussion stands now:
   - `raised`: posted, nobody has really engaged yet
   - `debating`: people are discussing, no clear outcome
   - `answered`: a clear answer, fix or decision was given
   - `recovered`: only for automated alerts: every firing closed or went back to normal by itself, and no person had to act. An alert that is still open is `raised`. An alert that people discuss is `debating` or `answered`.
   You do not decide if it is "resolved". Do not guess owners. Only list people who were explicitly tagged or asked.
6. Set `involves_me`. The reader of this app is: {me}. It is true when, in the new messages of the
   topic, the reader wrote a message, was @-mentioned, or was addressed by name. A mention of
   @here, @channel or a whole team does not count. When it is true, also put the reader's display
   name in `tagged`. If you are not sure, answer false.
7. Write `new_points`: the points of the discussion that are new, in time order. One short sentence each, for example "Anna suggests rolling back, Ben says the cause is the cache". For a known topic, only points from the new replies.

## Output

Return ONLY one JSON object, no prose, no code fences:

{{"channels_read": ["<every channel id you called slack_read_channel on without an error, also when it had no new messages>"],
 "capped": ["<channel ids where the second page still had a next cursor, usually empty>"],
 "topics":[{{
  "id": "<channel_id>:<thread_ts or ts of the first message, in Slack format 1234567890.123456>",
  "category": "{category_names}",
  "title": "<max 80 chars>",
  "summary": "<1 to 2 sentences, current picture>",
  "state": "raised|debating|answered|recovered",
  "alert_fired": <for an automated alert: how many times it opened in the new messages, otherwise 0>,
  "last_activity": "<ISO 8601 UTC of the newest message>",
  "new_points": [{{"ts": "<ISO 8601 UTC>", "who": "<display name>", "point": "<short sentence>"}}],
  "tagged": ["<display name>"],
  "involves_me": <true or false>,
  "jira": ["<Jira keys mentioned, e.g. ME-123>"]
}}]}}

If no channel had anything new, return the channel ids with an empty topics list.
