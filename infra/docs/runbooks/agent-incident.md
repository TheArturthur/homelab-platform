# Runbook: an AI agent acted on the operator's behalf without being asked

Response to the "agent prompt injection" risk: text from an email (or any other external read) reaches an AI assistant or the ops agents, and one of them acts on it. Written 2026-11-23.

**When to use it:** a comment, ticket, email, chat message or homelab change that nobody asked for; an agent that quotes instructions taken from an email; a "possible injection" warning from the assistant.

**Principle:** contain first, look second. Stopping an agent is reversible; what it does while you are looking sometimes is not.

## 1. Contain (2 minutes)

```bash
# Agent control plane and its fact collectors
sudo systemctl stop paperclipai.service agent-facts.timer
# Bridge between the personal assistant and the control plane
systemctl --user stop assistant-bridge.timer
# The assistant's background jobs: crons, monitoring, scheduled mailbox reads
systemctl --user stop assistant-pulse.service assistant-monitor.timer
# The chat bot, if the incident came in through it
sudo systemctl stop chat-bot.service
```

Also close any interactive coding-assistant session that is working on its own.

## 2. Cut mail access

1. In the mail provider's third-party-access page, revoke the assistant's OAuth app. This invalidates the refresh token everywhere.
2. Move the local credential file aside so nothing retries it:
   `mv <credentials-dir>/mail-account.json{,.revoked-$(date +%F)}`
3. If the control plane had its own mail credential, revoke it on the same page.

## 3. What happened

- **Control plane:** `journalctl -u paperclipai --since "-24h"` and the activity view of the ticket or agent in the UI.
- **Assistant:** its event log and the session transcripts.
- **Mail:** "Sent" and "Trash" in the mailbox, in case something was sent or deleted.
- **Homelab:** `git -C /srv status`, `git -C /opt/monitoring status`, `journalctl --since "-24h" -p warning`.
- Find the source email or text and keep it (without opening links or attachments).

## 4. Fix and resume

1. Undo what the agent did (comment, change, message). If something went to third parties, tell them.
2. If a secret may have leaked, rotate it (sops + age; `/srv` and `/opt/monitoring/secrets`).
3. Ask the assistant to turn the hole into a check (a rule, a guard or a test) before restarting anything.
4. Re-authorise the mail access from the assistant and start services in the reverse order of step 1.
5. Record the incident against the risk register entry and close it with a date.
