# Polar Sky alert triage for Claude Code

A skill for security agents that handle alerts about an account or its data.

| Skill | What it does |
| --- | --- |
| [`alert-triage`](skills/alert-triage/SKILL.md) | For an alert about an account or a file, asks Polar Sky what is at stake in the alert's time window and reports it |

The skill needs the Polar Sky Controls connector. A Polar Sky administrator, or a service account key of any role, can use it.

## Served by the Polar Sky Controls connector

The Polar Sky Controls connector now serves the `alert-triage` skill to Claude clients that load MCP skills, so a person with the connector needs no plugin. Keep only one copy: if you use the served skill, do not install this plugin. Unattended agents (`claude -p`, the Agent SDK and GitHub Actions) never load served skills, and neither do Codex, HIPAA or zero data retention organizations or organizations whose Owner has not turned on Skills over MCP, so they need the plugin.

## Install

```bash
claude plugin marketplace add polarskyinc/install
claude plugin install polar-sky-alert-triage@polar-sky --scope user
```

An agent that does not load skills can be given the one-line prompt in the customer guide `docs/customer/security-agent-alerts.md` instead.

## Add a skill

Put a new skill in `skills/<skill name>/`, with its tests in `skills/<skill name>/tests/`, and add a row to the table above. `make test-plugin-skills` in Polar Sky's main repository runs every skill's tests.

Check the plugin with `claude plugin validate plugins/polar-sky-alert-triage`.
