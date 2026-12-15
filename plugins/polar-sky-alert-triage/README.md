# Polar Sky alert triage for Claude Code

A skill for security agents that handle alerts about an account or its data.

| Skill | What it does |
| --- | --- |
| [`alert-triage`](skills/alert-triage/SKILL.md) | For an alert about an account or a file, asks Polar Sky what is at stake in the alert's time window and reports it |

The skill needs the Polar Sky Controls connector. A Polar Sky administrator, or a service account key of any role, can use it.

## Install

```bash
claude plugin marketplace add polarskyinc/install
claude plugin install polar-sky-alert-triage@polar-sky --scope user
```

An agent that does not load skills can be given the one-line prompt in the customer guide `docs/customer/security-agent-alerts.md` instead.

## Add a skill

Put a new skill in `skills/<skill name>/`, with its tests in `skills/<skill name>/tests/`, and add a row to the table above. `make test-plugin-skills` in Polar Sky's main repository runs every skill's tests.

Check the plugin with `claude plugin validate plugins/polar-sky-alert-triage`.
