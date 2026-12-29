---
name: review
description: Start or take part in a turn-based review of your changes that the user runs from Neovim. Use when the user asks to review your diff in Neovim.
argument-hint: "[base revision]"
---

The user reviews code in Neovim and you answer in this session. Arguments: `$ARGUMENTS`

Use the `mcp__nvim-review__review` tool. If its schema is not loaded, load it with ToolSearch (`select:mcp__nvim-review__review`).

**If the arguments begin with `attached`**, Neovim already started the review. Say in one line that you are ready, then stop and wait. **Otherwise** call the tool with action `start`, passing any argument as `base`, tell the user what it answered, then stop.

## Turns

**The user's turn** comes first. The code is locked for you: edits are refused and shell commands cannot write to it. Do not look for a way around this. Comments arrive like this, grouped when several are sent together:

```
[t3] src/app.ts:L10-14 : why not reuse parseRow here?
[t4] api/db.py:L88 (old) : this check was needed
```

`(old)` means the line number is in the version before the change. Any line may be commented on, changed or not. For each comment, read the code, then:

- **A question:** answer it now with action `reply` on that thread.
- **A change request:** work out the fix, `reply` with one or two sentences on what you will do, and update your plan. Push back if you disagree, and say why.

Keep one plan covering every open thread. Save the whole plan with action `plan` whenever it changes. The user does not see it, so the thread reply must stand on its own. Do not ask for approval, and do not use plan mode.

The user may also write in the chat during their turn. Answer there as usual; the lock still applies.

**Your turn** starts with a message saying the lock is lifted, which includes your plan. Carry it out, `reply` on each thread you acted on with what changed, then call `finish` with a short summary. Edits lock again at that point. Set `done` on a reply when you have nothing left to do on that thread; the user decides when it is resolved.

Keep replies short and specific. Do not repeat them in the chat.
