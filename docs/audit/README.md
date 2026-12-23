# Audit reports

Each audit of this repo is one report in this folder. The report is committed, and the evidence stays local.
The `audit` skill sets the structure, naming and rules; it lives in `s3ntin3l8/ai-agent-skills`, under `plugins/audit`.

## This repo

- **Scope token:** `mobile`, which covers the Go core and both apps. Use `android` or `ios` for a single app.
- **Capture:** code audits record their commands in the report. There is no visual capture for audits yet.

## Index

| Audit | Scope | Outcome |
|---|---|---|
| [2026-12-mobile-code-health](2026-12-mobile-code-health.md) | Go core, Android, iOS, CI | 1 P0, 14 P1, 25 P2, 12 P3; all filed as issues |
