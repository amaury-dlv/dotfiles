---
name: split
description: Fork this conversation into an independent Claude session in a new Rex pane (or tab), optionally with a first message for the fork. Use when the user asks to split/fork the session, or to hand a side task to a parallel session that keeps the full context.
argument-hint: "[right|left|above|below|tab] [message for the fork]"
allowed-tools: Bash(~/.claude/skills/split/split.sh:*)
---

```!
~/.claude/skills/split/split.sh "${CLAUDE_SESSION_ID}" <<'__SPLIT_ARGS__'
$ARGUMENTS
__SPLIT_ARGS__
```

The conversation was forked into a new Rex pane (output above). Reply with one short line confirming it, or report the error. Do nothing else; carry on in this pane as before.
