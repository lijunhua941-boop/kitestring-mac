---
name: kitestring
description: Set up or check Kitestring for Mac, pair an iPhone, resume a coding session, or coordinate work between explicitly selected personal Macs with Mac Home. Use for Kitestring, MacRelay, AgentLink, or multi-Mac coding requests.
---

# Kitestring

Answer in the user's language. Start with the smallest task they requested. If the user wants a phone terminal, the official Mac companion and a paired iPhone are sufficient. An assistant CLI, this skill and Mac Home are all optional.

## First session

1. If available, run `"$HOME/.local/bin/kite" doctor`. Otherwise check whether Kitestring is installed in Applications and whether `$HOME/.local/bin/vibeterm` exists. Report only which prerequisites are ready.
2. For a demo, have the user choose the sample session on the iPhone welcome screen. For live use, open the signed Mac companion and follow its setup. The user signs in to their own Tailscale network, uses macOS Remote Login for their account, and scans the Mac pairing QR code directly on their iPhone. Never copy a pairing link, family code or credential into chat, a repository or an issue.
3. Check `"$HOME/.local/bin/vibeterm" version` and, if requested, use its doctor locally. Summarize only pass/fail and specific fixes. For a first test, select the paired Mac in the phone app, create a shell and run `pwd` in the chosen project. Open an assistant session only if requested and the matching CLI is installed and signed in.
4. Treat the user's sessions as live. Do not close a session, stop a server, reset config, upgrade an assistant or replace a product install as a diagnostic step. Ask the owner to handle macOS grants and sign-in prompts directly.

## More than one Mac

- Pair each Mac separately with Kitestring. Mac Home is an optional peer-to-peer service for a group of Macs the same person trusts. A paired phone does not enroll another Mac.
- With the `mac-home` MCP server use `devices`, or use `kite check` locally. Match user-selected aliases or IDs to a unique online member and check its route. Avoid displaying machine identifiers, paths and addresses outside the local user context.
- For a read-only check use `app_version` on the selected IDs, or `kite versions --to "$TARGET"`. Never guess a target, select all by default, or route around a blocked `screen_check`.
- For handoff use `kite handoff` in the chosen Git project. Only committed files travel through Git. Confirm the intended branch, commit and clean working tree on the second Mac before testing. Use `run` only for the requested command, with absolute executable paths, against the exact target. Check every device's result. A partial success is a partial result.
- For file transfers, inspect the exact mounted folder with `files`. Confirm the chosen file, skip secrets, credentials, local configuration and caches, and verify the copy. Keep uncommitted changes safe.
- AgentLink sends text to another service. Use it only when explicitly requested. Share a minimal prompt and avoid private logs. Keep the normal approval flow. Do not grant blanket access or change sandbox settings.
- If the user wants setup, read the repository's `docs/AGENTS.md` and `docs/MULTI_MAC.md`. Choose the requested client, check for naming conflicts and verify setup in a new session. Do not write to unrelated configurations.

## Completion

Report the selected Mac using its local alias, the action, the verification result and any work that remains. Keep the user's private network and hardware details out of public messages.
