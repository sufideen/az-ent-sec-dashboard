# SOC playbooks & detections (v2)

This adds the **respond** half of the platform: four incident-triggered
playbooks, an automation rule, three new detections, entity mapping on the
existing identity rules, and Defender XDR hunting queries. Everything is in
Bicep and goes through the same pull-request, Checkov/PSRule and What-If
gates as the rest of the platform.

## How an incident flows

```
Analytics rule (KQL, ATT&CK-mapped, entities mapped)
        │  creates incident "[SecOps Platform] ..."
        ▼
Automation rule: auto-triage ─────────────► PB01 Notify-SOC   (Teams card + comment)
        │                     └───────────► PB02 Enrich        (7-day sign-in context as comments)
        ▼
Analyst triages: true positive?
        │  yes → Run playbook from the incident
        ├────────────► PB03 Revoke sessions   (Graph; skips break-glass; comments result)
        └────────────► PB04 Block IP          (NSG deny list; skips private/allow-listed; comments result)
        ▼
Close with classification + PIR if needed → tune the rule (PR)
```

Notify and enrich are read-only, so they run automatically. Containment
changes production, so an analyst confirms the incident is real before running
it. A detection's containment playbook moves into the automation rule only
after the detection has a proven low false-positive rate, and that change goes
through a reviewed pull request.

## The playbooks

| # | Playbook | Type | What it does | Identity & permissions (least privilege) |
|---|---|---|---|---|
| PB01 | `pb-…-01-notify-soc` | Triage | Adaptive Card to the SOC Teams channel (title, severity, tactics, alert count, link) and a comment on the incident | Key Vault Secrets User (one vault) + Sentinel Responder |
| PB02 | `pb-…-02-enrich-signin` | Enrichment | For each Account/IP: 7 days of SigninLogs (sign-ins, failures, countries, IPs/users, apps), written as incident comments | Log Analytics Reader + Sentinel Responder |
| PB03 | `pb-…-03-revoke-sessions` | Identity containment | Graph `revokeSignInSessions` for each account; skips protected break-glass accounts; comments success **or** failure | Graph `User.RevokeSessions.All` (script) + Sentinel Responder |
| PB04 | `pb-…-04-block-ip` | Network containment | Merges public, non-allow-listed IPs into an NSG deny rule (read-modify-write with `union()`); comments what was added | Network Contributor on **one NSG** + Sentinel Responder |

All four use **system-assigned managed identities**. The Sentinel API connection authenticates as each playbook's own identity (`parameterValueType: Alternative`), so no secret, connection password or service-account sign-in is stored anywhere.

## The detections

| # | Rule | Table | MITRE | Entities |
|---|---|---|---|---|
| 1 | Brute force sign-in pattern | SigninLogs | T1110 | Account, IP |
| 2 | High-risk OAuth consent | AuditLogs | T1098 | Account |
| 3 | Failed sign-in spike | SigninLogs | T1110 | Account |
| 4 | Conditional Access failure spike | SigninLogs | T1556 | (policy) |
| 5 | Privileged role assignment | AuditLogs | T1098 | Account ×2 |
| **6** | **Out-of-band network change** | AzureActivity | T1562.007 | Account, IP |
| **7** | **Privileged role activated out of hours** | AuditLogs | T1078.004 | Account, IP |
| **8** | **Bulk blob download by one identity** | StorageBlobLogs | T1530 | Account, IP |

Rules 1, 2, 3 and 5 previously had **no entity mapping**, so a playbook triggered by them had nothing to act on. They now map Account and IP.

Thresholds for rules 6–8 (`pipelineCallerIds`, `businessHoursStart/End`,
`bulkBlobReadThreshold`) are **parameters**. Tuning a rule is a one-line
`.bicepparam` change, reviewed in a pull request, instead of an edit to the KQL.

## Deploy (dev)

Prerequisites are the same as Phase 0 in [roadmap.md](roadmap.md). Rule 6 also
needs the **Azure Activity** connector, and rule 8 needs **StorageBlobLogs**
diagnostic settings on the storage accounts in scope.

```bash
# 1. Build & preview
az bicep build --file bicep/main.bicep
az deployment group what-if -g <rg> -f bicep/main.bicep -p bicep/params/dev.bicepparam

# 2. Deploy (playbooks deploy; automation rule waits for step 4)
az deployment group create -g <rg> -f bicep/main.bicep -p bicep/params/dev.bicepparam \
  --query properties.outputs.playbookPrincipalIds

# 3. Grant PB03 its Graph permission (needs Privileged Role Administrator)
pwsh ./scripts/grant-playbook-permissions.ps1 -PlaybookPrincipalId <revoke id from step 2>

# 4. Put the printed Sentinel SP object ID into sentinelAutomationPrincipalId,
#    set blockListNsgResourceId to a lab NSG, then redeploy (step 2)
```

## Test plan (produces the evidence for screenshots)

Incidents appear within about an hour, because the rules run hourly and sign-in logs arrive 5–15 minutes after the event.
To prove the logic straight away, paste the rule's KQL into **Logs**.

| Test | How to trigger | Expected result |
|---|---|---|
| Rules 1 & 3 | Private window, test user: 10 wrong passwords, then the right one | Incident with Account + IP. PB01 card in Teams. PB02 comments show the failures and IP history |
| Rule 6 | Edit any NSG rule in the portal yourself (you are not the pipeline) | "Out-of-Band Network Change" with your UPN and IP |
| Rule 7 | Activate an eligible PIM role after 19:00 or at the weekend | "Privileged Role Activated Out of Hours" |
| Rule 8 | Upload 60 small files to a test container, then `az storage blob download-batch` them | "Bulk Blob Download" with your identity and IP (dev threshold 50) |
| PB03 | On the rule 1 incident: **Actions → Run playbook → 03-revoke-sessions** | Comment "Sessions revoked". `az rest --url "https://graph.microsoft.com/v1.0/users/<upn>?$select=signInSessionsValidFromDateTime"` shows a new timestamp |
| PB03 guard | Add the test UPN to `protectedAccounts`, redeploy, run again | Comment "protected account – NOT revoked" |
| PB04 | On the rule 1 incident: run **04-block-ip** | `Sentinel-Block-List` rule on the NSG lists the IP. Comment names it |
| PB04 guard | Run it on an incident with only private IPs | Comment "No blockable public IPs" |

> PB04 blocks **your own home IP** if you trigger the test from home. That's harmless here because the rule only applies to a lab NSG, but delete the entry afterwards. Real allow-lists go in `neverBlockIps`.

**Screenshot checklist:** a Teams card · an incident with its PB01/PB02 comments ·
PB03 and PB04 run history (Logic App → Runs) · the NSG rule · the automation
rule · the analytics rules list with MITRE tactics.

## Metrics this enables

- **MTTA** (incident created → first analyst action): PB01 cuts the notification lag to seconds.
- **Triage time**: PB02 answers "is this normal for this user/IP?" before the analyst opens the incident.
- **MTTR for identity incidents**: PB03 contains in one click, and every run is recorded on the incident.
- **Automation coverage**: the share of incidents with automated enrichment. The target is 100% for platform rules.

## Lessons from the first live test

- **Overlapping windows.** The first brute-force test produced 9 wrong-password failures, then 2 more attempts 45 minutes later. With a 1-hour lookback that runs every hour, no single run saw 10 or more, so neither sign-in rule fired. Both rules now look back 2 hours, still run every hour, and use suppression so the overlap doesn't raise duplicate incidents.
- **Not every non-zero ResultType is an attack.** `50072`, `50074` and `50076` are MFA registration or MFA-required interrupts, which happen *after* a correct password. They're now excluded. Otherwise users enrolling in MFA would raise brute-force false positives.
- **Defender portal onboarding.** Once the workspace is connected to the Defender portal, XDR correlation can merge and rename incidents. The auto-triage automation rule therefore matches on `IncidentRelatedAnalyticRuleIds` (the rule IDs never change) instead of the incident title.

## Defender XDR

Unified SecOps: connect the Sentinel workspace to the Defender portal. The
Sentinel experience in the Azure portal is being retired (31 March 2027), so a
new SOC should be built there from day one. The Defender XDR hunting queries
in [`kql/xdr/`](../kql/xdr/README.md) cover endpoint, email and
cross-product correlation once a Defender licence or trial is active.
