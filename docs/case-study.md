# Case study: KQL threat detection lab

Project 2 of the Cloud AI Architect portfolio: the detections that watched
[secure-landing-zone](https://github.com/salmanamn/secure-landing-zone) and every stack deployed through it, up to
the AKS platform of [secure-ai-platform](https://github.com/salmanamn/secure-ai-platform). The rules are in the
[README](../README.md); every decision is in [decisions.md](decisions.md), every number below links to the run that
produced it.

## The problem

The landing zone could refuse a weak configuration, but nothing told anyone when someone changed it: a role assigned
by hand, a policy exemption, a key listed, logging switched off. The detections had to be written as code, tested
before they ran anywhere, and proven on the logs this subscription actually produced, not on what the documentation
says a log should hold. Every later project changed what "normal" looked like, so each one had to be absorbed
without turning the rules into an allowlist of everyone.

## What was built

- **14 detections** (SLZ-001 to SLZ-014) on AzureActivity, storage, Key Vault, registry and AKS audit logs, each a
  Sentinel analytics-rule YAML with severity, ATT&CK tactics and techniques, and entity mappings
  ([D6](decisions.md)).
- **A local lab:** the Kusto emulator pinned by digest, tables with the workspace's exact schemas, real logs exported
  through the query API with identities masked, and 86 fixture cases, each detection with a positive and a negative
  ([D2–D5](decisions.md), [D7](decisions.md)).
- **An allowlist that names machines, never people:** `KnownPrincipals()` holds the CI identities and Azure's own
  first-party services. Humans always fire, and CI is not exempt from the destructive rules: an Internet-open NSG, a
  policy exemption, a purge ([D8](decisions.md)).
- **Sentinel as code:** a Terraform root that onboards the workspace, deploys the allowlist as a saved function and
  one scheduled rule per YAML file ([D12](decisions.md)).

## Three decisions

1. **One query text, from the laptop to Sentinel** ([D4](decisions.md), [D6](decisions.md), [D12](decisions.md)).
   The local tables copy the workspace's column names and types, the queries carry no time filter (the rule's period
   applies it), and the allowlist is a function in both places. So the KQL that passes the fixtures on the emulator
   is byte for byte the KQL Sentinel runs, and CI can prove a rule without a workspace. CI also breaks the allowlist
   on purpose and requires the tests to fail ([D9](decisions.md)).
2. **When the log doesn't exist, detect the change that would make it possible** ([D10](decisions.md),
   [D11](decisions.md)). The plan was to catch Shared Key access to the Terraform state. The real run showed that
   storage writes no log line for a request it refuses because Shared Key is off, so that rule (SLZ-006) can only
   fire once Shared Key is back on. The answer was two rules on the control plane: SLZ-008 for Shared Key, public
   blob access or old TLS being re-enabled, and SLZ-003 for key listings, raised to High when the target is the state
   account.
3. **Network origin, not identity, on the AKS platform, and the real logs overrule the reasoning**
   ([D16–D18](decisions.md)). The kubelet's and the tenants' identities are new on every apply, so no allowlist can
   name them; but the registry and the vaults answered only their private endpoints, so a public caller is never the
   cluster. The run on the real evenings corrected two assumptions before anything shipped: Project 4's registries
   had no private endpoint, so their kubelets pulled from public addresses and 10 pulls were wrongly High (SLZ-011 is
   now scoped to registries behind one), and an exec that "had to" be invisible was logged as `create`, which the
   audit category keeps.

## Results

| What | Result | Evidence |
|---|---|---|
| Fixtures, every rule, in CI | 86 cases; the run with a broken allowlist must fail | [tests/fixtures](../tests/fixtures), [detections.yml](../.github/workflows/detections.yml) |
| The landing zone's real logs | SLZ-001, 002, 003, 004, 005 and 007 fired on a scripted attack session, plus two real hand deletions of an alert | [m4-real-run](evidence/m4-real-run.txt) |
| Live in Sentinel | alerts and incidents for the same six rules; SLZ-003 Medium and High in one run, from its per-row severity | [m5-sentinel-incidents](evidence/m5-sentinel-incidents.txt) |
| Ticket triage's stack | SLZ-009 and SLZ-010 alerting live; Event Grid's own principal found listing host keys and allowlisted | [m9-sentinel-alerts](evidence/m9-sentinel-alerts.txt), [m9-real-run](evidence/m9-real-run.txt) |
| The voice assistant's AKS | SLZ-001 from 8 hits to 2 once AKS's first-party principal was allowlisted; the 2 left are the operator's | [p4-m8-real-run](evidence/p4-m8-real-run.txt) |
| The AKS platform's evenings | SLZ-011 14 (the operator's pushes), SLZ-012 0 of 346 secret reads, SLZ-013 71 (18 High), SLZ-014 3 | [m8-real-run](evidence/m8-real-run.txt) |

## Cost

Nothing billed that this repo can point to. Sentinel ran on its free trial (10 GB a day for 31 days), which covered
the lab's few megabytes a day ([D12](decisions.md)). Reading the workspace for exports and for building the last four
rules was free, which is why those rules were built on real logs without a new evening ([D16](decisions.md)). The
one cost decision on the record went the other way: AKS's full `kube-audit` category would have shown every read,
and stayed off as the most expensive of its logs ([D16](decisions.md)). The rules and the workspace were retired on
2026-12-08 ([D19](decisions.md)); the fixtures still run.

## What I would change

- **See SLZ-011 to SLZ-014 alert live.** They were proven on real logs but never deployed, so none has raised an
  incident ([D17](decisions.md), [D19](decisions.md)).
- **Handle expected true positives before a person sees them.** Every bootstrap apply raises SLZ-001, every
  workload-identity stack raises SLZ-010 on apply and destroy, the operator's Helm raises SLZ-013 dozens of times
  ([D14](decisions.md), [D15](decisions.md), [D18](decisions.md)). Automation rules that close them against a known
  change window, and email only what's left, would keep the High ones readable.
- **Close SLZ-012's gap.** 32 forbidden secret reads from private addresses matched a destroy removing roles while
  pods still ran; a cross-tenant read attempt would look the same ([D17](decisions.md)).
- **Deploy the rules from CI, not by hand.** The Sentinel root was applied from the laptop like Project 1's
  persistent roots ([D12](decisions.md)); the exact-plan pipeline the later projects used would fit it as well.
