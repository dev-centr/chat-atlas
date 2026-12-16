---
name: chat-atlas
description: >-
  Use when searching past agent conversations, harness chat history, Gemini
  exports, Cursor transcripts, Antigravity logs, Codex or Claude chats, semantic
  or keyword chat search, chat-atlas, chat-atlas.exe, index agent chats, or
  list chat connectors.
---

# Chat Atlas CLI

Drive DevCentr Chat Atlas directly through its CLI and `--json` output (no MCP server needed).

## Commands

```powershell
chat-atlas search "<query>" --limit 10 --json
chat-atlas search "<query>" --mode=semantic --harness=gemini --since=14d --limit=8 --json
chat-atlas show "<session_id>" --json
chat-atlas index --json
chat-atlas status --json
chat-atlas connectors --json
```
