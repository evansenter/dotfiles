---
description: Dump recent conversation to file (avoids context pollution after compaction)
---

# Session Dump

Export recent conversation to a temporary file for reference without bloating context.

## Arguments

- `$ARGUMENTS` - Optional: number of messages (default: 50), "all" for full session, or "cross" for cross-session view

## Instructions

### 1. Parse Arguments

```
limit = parse $ARGUMENTS:
  - empty or not provided → 50
  - "all" → 500
  - "cross" → 50 (but skip session filtering)
  - number → that number

cross_session = ($ARGUMENTS == "cross")
```

### 2. Get Current Session ID

Skip this step if `cross_session` is true.

Use the ID from session start ("Registered on event bus as: <session_id>"). Don't look it up by working directory: several sessions can share one.

### 3. Get Messages

```
mcp__agent-session-analytics__get_session_messages(
  days=1,
  limit=<parsed limit>,
  session_id=<session_id or null if cross_session>
)
```

If no messages found, try `ingest_logs(days=1, force=true)` first, then retry.

### 4. Format Output

The API returns messages with `type` field ("user" or "assistant") and `message` content.

Write to `/tmp/session-dump-{timestamp}.md`:

```markdown
# Session Dump

**Generated:** {timestamp}
**Messages:** {count} ({user_count} user, {assistant_count} assistant)
**Session:** {session_id or "cross-session"}

---

## Conversation

### User (HH:MM)
{message content}

### Assistant (HH:MM)
{message content}

...
```

Format each message based on its `type` field. Capitalize the type for headers.

### 5. Minimal Response

Reply with only this line, and leave message content out of the conversation, since the point is to keep it out of context. Don't open the file yourself: an editor or pager needs a terminal, which the Bash tool doesn't have.

```
Wrote {N} messages to /tmp/session-dump-{timestamp}.md
```
