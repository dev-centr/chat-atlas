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
chat-atlas tree build --chunk-size 6 --json
chat-atlas tree query "<query>" --beam 3 --weak 0.08 --strong 0.78 --json
chat-atlas tree show "<node_id>" --json
chat-atlas tree stale --refresh --json
chat-atlas tree bench --json
chat-atlas repo-index "<root_dir>" --org "<org>" --max-repos 64 --json
chat-atlas chain-search "<query>" --top-repos 3 --inbox-repo "<org/repo>" --token-budget 2000 --json
```
