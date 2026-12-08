# KQL Threat Detection Lab

Detections for the Azure landing zone built in
[secure-landing-zone](https://github.com/salmanamn/secure-landing-zone), developed and tested
locally on the Kusto emulator against real exported logs, mapped to MITRE ATT&CK, and shipped as
Microsoft Sentinel analytics rules.

| ID | Detection | Table | ATT&CK | Severity |
|---|---|---|---|---|
| SLZ-001 | Role assignment changed outside CI | AzureActivity | T1098.003 | Medium |
| SLZ-002 | Policy assignment/definition removed, or exemption created | AzureActivity | T1562 | High |
| SLZ-003 | Storage/workspace keys or SAS listed outside CI | AzureActivity | T1552 | Medium |
| SLZ-004 | NSG rule opens inbound from the Internet | AzureActivity | T1562.007 | High |
| SLZ-005 | Key Vault deleted outside CI, or purge attempted | AzureActivity | T1485 | High |
| SLZ-006 | Terraform state: unexpected principal or non-Entra auth | StorageBlobLogs | T1530, T1552.001 | High |
| SLZ-007 | Logging or alerting removed | AzureActivity | T1562.008 | High |
| SLZ-008 | Storage account weakened (Shared Key, public blob, legacy TLS) | AzureActivity | T1562 | High |
| SLZ-009 | Data-service or Function keys listed outside CI | AzureActivity | T1552 | Medium / High |
| SLZ-010 | Federated credential added to or removed from a managed identity | AzureActivity | T1098.001 | Medium / High |

## Local lab
    docker compose up -d
    ./scripts/kusto-init.sh
    ./scripts/export-la.sh && ./scripts/load-local.sh     # real data from log-slz-platform
    ./scripts/test-detections.py                          # fixtures (SecLabTest)
    ./scripts/test-detections.py --real                   # real data (SecLab)
    docker compose down

Design decisions: [docs/decisions.md](docs/decisions.md). The story in one page:
[docs/case-study.md](docs/case-study.md).
Status: **done.** 14 detections, 86 fixture tests in CI. SLZ-001 to SLZ-008 fired on real Azure
logs (M4, [evidence](docs/evidence/m4-real-run.txt)) and as live Sentinel alerts/incidents (M5,
[evidence](docs/evidence/m5-sentinel-incidents.txt)). SLZ-009 and SLZ-010 cover the
[ticket-triage-agent](https://github.com/salmanamn/ticket-triage-agent) stack, which deploys through
the same CI identities (D14). Known gap: rejected Shared Key requests are not logged by storage
(D10), covered by SLZ-003 (High on state) and SLZ-008. The [arabic-voice-assistant](https://github.com/salmanamn/arabic-voice-assistant) AKS stack added AKS's first-party service principal to `KnownPrincipals()` (D15). The [secure-ai-platform](https://github.com/salmanamn/secure-ai-platform) AKS platform added SLZ-011 to SLZ-014: the registry and Key Vault used from outside their private endpoints, Kubernetes RBAC changes, and exec into pods, built on its real evenings' logs and run on them ([evidence](docs/evidence/m8-real-run.txt), D16, D17). Not deployed to Sentinel.

**Retired on 2026-12-08** ([D19](docs/decisions.md)): the Sentinel rules and the `log-slz-platform` workspace are
gone, with the rest of the lab's Azure footprint. The detections and their 86 fixture tests still run on the local
emulator and in CI; `export-la.sh`, `--real` and `simulate.sh` need a workspace that no longer exists. The committed
evidence records what they found while it did.
