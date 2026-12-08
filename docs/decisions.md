# Decisions

## D1 — Separate repo, read-only use of Project 1
Project 1 (`secure-landing-zone`) stays frozen. This repo only *reads* from `log-slz-platform`
(AzureActivity, StorageBlobLogs, NTANetAnalytics). Real signal is generated through Project 1's
CI apply/destroy (caller = `id-slz-apply`) plus scripted actions in M4.

## D2 — Kusto emulator, pinned by digest, data rebuildable
`kustainer-linux:stable`, pinned by digest in `docker-compose.yml`. The emulator volume is a cache,
not a source of truth: Microsoft does not guarantee extent/metadata compatibility between emulator
versions, and retention/merge policies are not honoured. `scripts/kusto-init.sh` creates or
re-attaches `SecLab`. Committed fixtures (and gitignored exports) are the source of truth; tables are
re-loaded from them. Observed on re-create: <re-attached | already attached>.

## D3 — curl + jq client, no Kusto.CLI
`scripts/kql.sh` posts to `/v1/rest/query` or `/v1/rest/mgmt` (auto-detected by a leading `.`).
No .NET dependency, identical locally and in CI.

## D4 — Local tables mirror Log Analytics schemas exactly
Table and column names/types match the workspace (taken from `getschema` in M2), so a detection's
KQL text is byte-identical locally, in Log Analytics, and in Sentinel. Only the time window is
parameterised.

## D5 — Export via Log Analytics query REST, CSV by column position
`scripts/export-la.sh` calls `POST https://api.loganalytics.io/v1/workspaces/<id>/query` via `az rest`
(typed columns; `az monitor log-analytics query` returns untyped strings). One call per table gives
both `schemas/<Table>.kql` (committed) and `data/import/<Table>.csv` (gitignored; subscription id
masked, case-insensitive). CSV is ingested by column position, so no ingestion mappings.
Hidden columns (`_ResourceId`, `_SubscriptionId`, `_BilledSize`, ...) are not returned by a plain
query and are therefore not in the local schema; detections must not depend on them.
`NTANetAnalytics` is schema-only until a VM exists (Project 1 D19).

## D6 — Detection format: Sentinel analytics-rule YAML
One `detections/<SLZ-id>-<slug>.yaml` per rule (id GUID, severity, frequency/period, tactics,
techniques incl. sub-techniques, entity mappings, query). Terraform consumes it via `yamldecode()`
in M5. Queries carry **no** `TimeGenerated` filter; the rule's `queryPeriod` applies it in Sentinel.
Allowlists live in the `KnownPrincipals()` function (`functions/*.kql`): a stored function locally,
a Log Analytics saved function in M5, so the query text is identical everywhere (D4).
Only CI identities (`ci`) and Azure first-party services (`platform`) are allowlisted, never humans.

## D7 — Test discipline
`scripts/test-detections.py` (uv inline deps) loads fixtures into `SecLabTest` (dropped/recreated
per case, so it never touches the real data in `SecLab`). Each detection must have a fixture with
at least one positive and one negative case; fixture columns are validated against
`schemas/*.kql`, so typos fail loudly. Status filters accept both `Success` and `Succeeded`.
`--real` runs the same detections against exported workspace data.
Finding: azurerm refreshes call `listKeys` / `sharedKeys` even on Entra-only resources, so SLZ-003
allowlists CI and fires on hand applies of `platform/` and `bootstrap/` (true positive, by design).


## D8 — Allowlist roles and per-detection scope
`KnownPrincipals()` roles: `ci` (id-slz-apply/plan), `platform` (NetworkTrafficAnalyticsService,
Azure Traffic Manager and DNS, both seen in real AzureActivity), `operator` (the human running the
by-hand roots). `operator` is honoured only by SLZ-006 (state access is routine for hand applies);
RBAC, keys, policy and logging detections always fire on humans. CI is deliberately *not* exempt
from SLZ-004 (Internet-open NSG), from policy exemptions (SLZ-002), from purge attempts (SLZ-005), or
from logging deletes on persistent targets (SLZ-007): CI only legitimately destroys the ephemeral stack.
Status semantics: `Start` carries request bodies, `Accept` = async 202, final = `Success`/`Succeeded`.
Lead (to verify in M4): NetworkTrafficAnalyticsService calls ListServiceSas on the flow-log account,
which has Shared Key off, so Traffic Analytics may be unable to read flow logs (Project 1 D19).

## D9 — CI
`detections.yml` runs the repo's `docker-compose.yml` (single digest pin), lint + all fixture tests,
then a "tests must be able to fail" step with a corrupted allowlist (same idea as Project 1's
weak-must-fail). Branch protection requires the `detections` check (strict).

## D10 — Real-signal simulation and findings (2026-11-08)
`scripts/simulate.sh run <stack-rg>` performs one action per detection against the ephemeral stack
during a CI-deployed lab session and cleans up after itself; `purge` attempts a purge of the
soft-deleted vault after CI destroy; `state` makes a key-signed read of the Terraform state account
(expected to be refused); `cleanup` recovers from a partial run. Evidence:
`docs/evidence/m4-real-run.txt` (UPN and IP last octet masked).

Results: SLZ-001/002/003/004/005/007 fired on real logs. SLZ-007 also caught two historical true
positives (hand deletion of `ala-slz-service-health-incidents` during Project 1 S2-4).

Findings:
- A purge refused by purge protection (HTTP 405 `MethodNotAllowed`) *is* logged:
  `ActivityStatusValue=Failure`, scope = subscription.
- **Logging gap:** storage writes no `StorageBlobLogs` record for requests rejected with
  `KeyBasedAuthenticationNotPermitted` (verified by request id). SLZ-006's non-Entra branch therefore
  only fires if Shared Key is re-enabled (successful AccountKey requests are logged). The observable
  signal for a Shared Key attack on state is the control-plane listKeys on the state account (SLZ-003).
  Follow-up: detect Shared Key / public access being re-enabled (SLZ-008), and raise SLZ-003
  severity when the target is the state account (Sentinel dynamic severity, M5).
- NSG simulation priority must be free: the stack NSG uses 4000 for `deny-internet-inbound`.
- D19 lead (Traffic Analytics ListServiceSas vs Shared Key off) cannot be checked from the laptop;
  stays open until a VM exists.

## D11 — Closing the D10 gap
SLZ-008 alerts on a succeeded storage write that enables Shared Key, enables anonymous blob access,
or lowers TLS below 1.2 (request body on the Start event, joined to Success). No allowlist: the
weak stack demo (`hardened=false`) through CI is a true positive. Policy-denied writes never succeed
and do not alert. SLZ-003 emits `AlertSeverity` (High for `stslztfstate*` targets) and maps it with
`alertDetailsOverride.alertSeverityColumnName`; fixtures assert it with `expect_values`, and the lint
checks that the override column is produced by the query.

## D12 — Sentinel root
`sentinel/` is a persistent root applied by hand (like Project 1 `platform/`); state in the Project 1
state account, key `kql-sentinel.tfstate`. It onboards Sentinel on `log-slz-platform`, deploys
`functions/KnownPrincipals.kql` as a saved function (alias `KnownPrincipals`), and creates one
scheduled rule per `detections/*.yaml` via `yamldecode()`: GUID `id` as rule name, durations mapped
to ISO 8601 (unknown values fail the plan), parent techniques in `techniques`, sub-techniques in
`sub_techniques`, `AlertPerResult` event grouping (needed for SLZ-003 per-row severity), incident
grouping on all entities within 5 h. The workspace ID is built from names: a workspace data source
reads shared keys on refresh and would trigger SLZ-003 on every operator apply. A 90 s `time_sleep`
lets the new function index before Sentinel validates the queries. Sentinel free trial (10 GB/day,
31 days) covers the lab; as the tenant's first Sentinel workspace it is auto-onboarded to the
Defender portal, where incidents appear. Teardown: destroy `sentinel/` before Project 1 `platform/`.

## D13 — Sentinel validation (M5c)
Re-ran the D10 simulation with the rules live. Sentinel raised alerts for SLZ-001/002/003/004/005/007;
SLZ-003 produced Medium and High alerts in one run (per-row `AlertSeverity` via
`alertDetailsOverride`), and entity mapping yielded account, ip and azure-resource entities.
SLZ-006 stays silent by design (D10 logging gap); SLZ-008 had nothing to see (all writes hardened).
Incidents: grouped per rule on all entities within 5 h; the Defender portal correlation engine may
merge further, so alert counts are the acceptance check. Evidence: `docs/evidence/m5-sentinel-incidents.txt`.
`scripts/la-query.sh` runs KQL against the real workspace via the query REST API.

## D14 — Detections for the ticket-triage stack (SLZ-009, SLZ-010)
Project 3 (ticket-triage-agent) deploys through the same two CI identities, so `KnownPrincipals()`
needed no change. Its stack is Entra-only, which makes two control-plane actions worth an alert.
**SLZ-009**: keys or connection strings of Service Bus, Cosmos DB, Event Grid, Azure OpenAI and
Communication Services, and Function App host/function keys, listed or regenerated by anyone but CI
(azurerm refreshes list them with the plan identity; the code deploy reads the host keys with the
apply identity). With local auth off those keys are useless, so the listing is Medium; Function App
keys are High because the function key still authenticates the ingest API. The operator fetches that
key for every manual test (`az functionapp keys list`): an expected true positive, like the SLZ-001
hits on bootstrap applies. Kept apart from SLZ-003 so the storage/state rule and its severity logic
stay as they are; a storage listing fires SLZ-003 only (fixture).
First run on real logs (M9): Event Grid's first-party service principal (`Microsoft.EventGrid`,
object id `fe96f09d-…`, owned by Microsoft's tenant) lists the Function App host keys when it
creates or validates a subscription to an Azure Function endpoint, and lists an account SAS while
validating a storage dead-letter destination (SLZ-003). Added to `KnownPrincipals()` as `platform`;
a fixture case in SLZ-009 and SLZ-003 each keeps it allowlisted.
**SLZ-010**: federated identity credential written to or deleted from a user-assigned identity. No
allowlist: only the hand-applied bootstrap root creates them, and a CI identity adding one would be
a pipeline giving itself (or another repository) a way back in. High on `id-slz-*`, Medium elsewhere.
Role assignments to or by identities stay with SLZ-001. Not covered: an identity being attached to
another resource (`userAssignedIdentities/assign/action`; not verified to appear as an Activity Log
event of its own) and the federated subject in the alert (expected in the request body of the Start
event; left out to keep the rule on the Success event alone).

## D15 — AKS's first-party service principal allowlisted (arabic-voice-assistant, M8)
Project 4 (arabic-voice-assistant) deploys an AKS cluster through the same CI identities. Its first
real session (2026-11-20) raised SLZ-001: `AzureContainerService` (object id `24a1e91c-…`, owned by
Microsoft's tenant `f8cdef31-…`) writes a role assignment in the node resource group while the
cluster is created and deletes its role assignments there while it is deleted — AKS managing its own
identities (the five role assignments the stack asks for were all written by `id-slz-apply`). Real
logs of both M8 evenings: 6 such hits (2 writes, 4 deletes). Benign true positives on every cluster
create and delete, so it joins `KnownPrincipals()` as `platform`, with a write and a delete fixture
case in SLZ-001 that keep it allowlisted. The two SLZ-001 hits left in the same window
(`p4-m8-real-run.txt`) are the operator's hand-applied Project 1 bootstrap change for this repo's CI
identities (2026-11-19 15:43): expected true positives, as D14 describes for bootstrap applies.
The same session raised SLZ-010 for the gateway's federated credential (`id-voice-azure-gateway`,
written by `id-slz-apply`): no allowlist by design (D14), so it stays an expected Medium on every
apply and destroy of that stack — close as Benign Positive. D14's "only the hand-applied bootstrap
root creates them" no longer holds: workload-identity stacks create one per apply.

## D16 — Project 7 M8: the AKS platform's tables, exported from its real evenings (no new Azure)
Project 7 (secure-ai-platform) M8 adds detections for its AKS platform: image pulls from the registry, Key Vault
secret reads, Kubernetes RBAC changes, and exec/attach/port-forward into tenant namespaces (SLZ-011 to SLZ-014, D17).
Salman's call (2026-12-04): no new Azure spend, so no deployment evening and no apply of `sentinel/`. The rules are
proven on fixtures and, with `--real`, on the logs of Project 7's evenings (2026-12-02/03) still in `log-slz-platform`.
Reading those is a free query.
`export-la.sh` now filters per table: `ContainerRegistryRepositoryEvents`, `AzureDiagnostics` (Key Vault rows only:
it holds every service's Azure-diagnostics-mode logs) and `AKSAuditAdmin` (RBAC and exec/attach/port-forward rows
only: its request and response objects are large). A table with no rows keeps its committed schema. `AKSAudit` has
`AKSAuditAdmin`'s columns (Microsoft Learn); the platform doesn't send it, so its schema is derived.
**Network origin, not identity:** the kubelet's and the tenants' identities are created by each apply, so their object
ids change every evening and `KnownPrincipals()` can't list them. The registry and the vaults answer only their
private endpoints (the cluster's node subnet) and, publicly, the operator's ISP ranges (Project 7 D39, D41, D48). So
a pull or a secret read from a public address is never the kubelet or a tenant.
**The exec blind spot:** current kubectl runs exec, attach and port-forward over WebSockets, which start with an HTTP
GET that the API server audits as verb `get`. `kube-audit-admin`, the only audit category the platform sends, drops
`get` and `list`. So an interactive exec on the platform's cluster leaves no row. Sending `kube-audit` would close
it, at the highest log cost of AKS's categories (Microsoft's own warning), so the platform keeps it off and the exec
rule (D17) reads `AKSAudit` and `AKSAuditAdmin` alike, ready for the day it is on.

## D17 — Detections for the AKS platform (SLZ-011 to SLZ-014, Project 7 M8)
Four rules on the tables D16 added, each built on what Project 7's real evenings logged (2026-11-30, 2026-12-02/03),
read with free queries before any rule was written:
- **SLZ-011, the registry used from outside the private network** (`ContainerRegistryRepositoryEvents`). Real: every
  pull came from a private address (containerd, the kubelet), every push and import from a public one (the operator's
  crane, docker, `az acr import`). So a successful pull from a public address is High; pushes and imports are an
  expected Medium on every evening, kept because a tampered image is how a supply-chain attack starts; deletes High.
  The status is in `ResultDescription` (`ResultType` is the literal `HttpStatusCode`).
- **SLZ-012, a Key Vault secret read from outside the private network** (`AzureDiagnostics`, Key Vault). Real: 346
  successful `SecretGet`s, all from private addresses (the CSI driver as each tenant); from public addresses only the
  operator's `SecretGet` 404 then `SecretSet` (`aks.sh keys`), and CI's `VaultGet`/`VaultDelete` from its runners. So
  "public" is not only the operator, and CI never reads a secret. A successful read of a value from a public address
  is High, a listing Medium. Silent on the real evenings, as it should be. Not covered: the 32 `SecretGet Forbidden`
  from private addresses at the end of evening 2, which match the destroy removing the tenants' roles while their
  pods still ran; a cross-tenant read attempt would look the same.
- **SLZ-013, Kubernetes RBAC changed by anyone but AKS** (`AKSAuditAdmin`). Real: 2,713 writes by `aksService` (AKS's
  own control plane: the eno add-on reconciler, cluster create and delete), and 89 by the operator's object id (Helm,
  kubectl). Only `aksService` is left out, by name; service accounts are not, since a stolen token binding itself is
  the point. Humans always fire (as in SLZ-001), named through `KnownPrincipals()` as a label, not an allowlist. A
  cluster-wide binding created or changed is High. Counts one row per request (`Stage == "ResponseComplete"`).
- **SLZ-014, exec, attach or port-forward into a pod** (`AKSAudit` and `AKSAuditAdmin`). Real: no row, as D16's blind
  spot predicts. The rule matches verbs `get` (WebSockets) and `create` (SPDY), one alert per `AuditId`, High in a
  tenant namespace. With `kube-audit-admin` alone it only sees SPDY.
Identities are never allowlisted in these four: the kubelet's and the tenants' object ids change with every apply,
and the private endpoints make the network origin the stronger signal. Fixtures: 21 cases shaped like the real rows,
85 in all. Evidence: `--real` on the exported evenings (`m8-real-run.txt`). Not deployed: `sentinel/` would create
them on its next apply, which Salman isn't making (D16), so none has raised a live alert.

## D18 — The real run corrected two of M8's assumptions (updates D16, D17)
`--real` on the 30-day export (`m8-real-run.txt`, first run 2026-12-04) reached back to Project 4's evenings
(2026-11-19/20), which Part 1's probe (from 2026-11-28) had not looked at:
- **SLZ-011 is scoped to registries behind a private endpoint** (`LoginServer startswith "craiplatazure"`, Project 7).
  The first run gave 48 hits, 34 of them on Project 4's three `acrvoiceazure*` registries. Those had no private
  endpoint, so their kubelets pulled from AKS's public outbound addresses: 10 pulls called High, wrongly. D16's
  premise ("a public address is never the kubelet") holds only where a private endpoint exists. A new negative
  fixture case keeps Project 4's shape out. A registry added behind a private endpoint must join the prefix.
- **D16's exec blind spot is wrong as written.** The real logs hold three execs by Project 4's CI (`id-slz-apply`,
  2026-11-20, its network-policy probe pod in `voice`, `kubectl/v1.37.2`) in `AKSAuditAdmin` with verb **`create`**.
  So current kubectl's exec reaches `kube-audit-admin`, which keeps it. D16 reasoned from the WebSocket handshake
  being an HTTP GET; Kubernetes 1.35 began requiring the `create` permission for connection upgrades, which fits what
  the API server logged. SLZ-014 keeps matching `get` as well, for clients that still show up that way. Its three
  real hits are expected true positives: CI testing its own network policy, High because `voice` is a tenant
  namespace.
- **SLZ-013: 71 hits, not the 89 operator writes the probe counted.** The probe counted every row; the rule counts
  only accepted requests (`2xx`) at `ResponseComplete`. The other 18 are the operator's requests that the API server
  refused or that weren't at that stage (`m8-real-run.txt` ends with the split).
After the fix: SLZ-011 14 (all Project 7's, the operator's pushes and import, Medium), SLZ-012 0, SLZ-013 71
(18 High), SLZ-014 3 (High). 86 fixture cases.

## D19 — Retired (2026-12-08): the Sentinel root destroyed, the workspace with the platform
- `log-slz-platform` was disconnected from the Defender portal, then `sentinel/` was destroyed with Terraform (the
  10 live rules, the `KnownPrincipals` saved function, its wait, the onboarding); the workspace went with Project 1's
  `platform/` (secure-landing-zone D28). SLZ-011 to SLZ-014 were never deployed.
- What still works: the YAML detections, the fixtures and `test-detections.py` on the Kusto emulator, in CI too.
  What doesn't: exporting real logs (`export-la.sh`), `--real` runs on new data, `simulate.sh`, `la-query.sh`. The
  evidence files (`m4-real-run.txt`, `m5-sentinel-incidents.txt`, `m9-*`, `p4-m8-real-run.txt`, `m8-real-run.txt`)
  stand for the runs they record.
