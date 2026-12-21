# Incident note

| Field | Value |
|-------|-------|
| Step / fault | |
| Date and time (start - end) | |
| Author | |
| Severity | |

## Summary
One or two sentences: what was broken, who or what was affected, and how it was fixed.

## Symptom (observe)
What you saw, exactly (status codes, error text, what still worked).

## Timeline
| Time | Event / action | Result |
|------|----------------|--------|
| | | |

## Hypotheses
| # | Hypothesis | Predicted evidence | Test command | Outcome (confirmed / ruled out) |
|---|------------|--------------------|--------------|---------------------------------|
| 1 | | | | |
| 2 | | | | |

## Root cause
The underlying cause, not the symptom. Include the log line or command output that proves it.

```text
<evidence>
```

## Fix
Exact commands or edits, and why this is the narrowest fix. Mention anything you chose not to do and why.

```bash
<commands>
```

## Verification (confirm)
How you proved it was fixed (`.\verify.ps1 -Step N`, `curl`, logs).

## AI assistance
Which suggestions helped, which were wrong or risky, and how you checked them. Link the rows in your AI suggestions log.

## Prevention
What would have caught or prevented this (config validation in CI, monitoring, least-privilege defaults, documentation).
