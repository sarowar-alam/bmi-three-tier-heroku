# AI suggestions log

One row per suggestion the AI made. Verdict: **Correct**, **Partly correct**, or **Wrong / risky**.

| Step | Prompt (short) | AI suggestion | How I verified it (log / man page / docs link / dry run) | Verdict | Evidence and notes |
|------|----------------|---------------|------------------------------------------------------------|---------|--------------------|
| | | | | | |

## Checklist before running an AI-suggested command

- [ ] Does the error text in my logs match what the AI says is wrong?
- [ ] Did I read the relevant `man` page or official doc section?
- [ ] Is there a read-only or dry-run way to test it first (`nginx -t`, `systemd-analyze verify`, `ufw status`)?
- [ ] Is it the narrowest change? Does it weaken security (`chmod 777`, `ufw disable`, open security groups)?
- [ ] Do I know how to roll it back?

## Summary after the lab

- Suggestions that were correct, and what made them trustworthy:
- Suggestions that were wrong or risky, and how I caught them:
- What I will include in prompts next time (logs, versions, constraints):
