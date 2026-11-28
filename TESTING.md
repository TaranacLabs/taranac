# Testing & Quality

Every Taranac release runs the **full** automated test suite — from unit through
sustained-rate load — on a dedicated CI runner before the images are published.

**Release 1.4.0 — 16065 passing, 0 failing:**

| Tier | What it proves | Passing |
|------|----------------|--------:|
| Unit + service + integration | pure logic, async DB (SAVEPOINT-isolated), full HTTP across domains | 15630 |
| End-to-end | real `tac_plus-ng` / FreeRADIUS / NAC daemons, live auth | 415 |
| Load | sustained-rate auth on all three daemons, plus config reload and dynamic-client add while the load runs | 20 |
| **Total** | | **16065 passing** |

Backend line coverage: **93%**  ·  Run 2026-11-28  ·  commit-pinned  ·  dedicated runner.

High availability is tested, and not in this count. The steady state of a
cluster is covered by the suite above; its behaviour under a real failover is
covered by scenarios that need actual Patroni, etcd and a witness host, so they
run against a stand rather than on the release runner and their results are
recorded with the scenario. They are the reason the HA claims in `HA.md` are
made — but a number in the table above would say they had run here, and they
had not.

_Seven end-to-end cases are tracked as expected-fail (documented known gaps), not
regressions — the suite reports zero unexpected failures. Five cases and two whole
files skipped on this run, each for something the run did not have:

- Three TACACS+ port cases. They prove what happens before the first render and
  after a port change over an old config; a stack whose config already names the
  port has neither window.
- One AD CS CRL replay. It replays CRLs captured from a lab CA, and radiusd checks
  their dates against the real clock; the CI replay of the same sequence ran.
- Two files that need a real Active Directory domain controller: sign-in of a
  Protected Users member over Kerberos, and the directory sync that reads an
  account's UPN for EAP-TLS. The runner has no domain controller; both run against a
  lab domain. What the NAC daemon does with a synced UPN is an end-to-end case of its
  own and ran here.

Time-window cases can skip near midnight UTC, between 21:00 and 02:00: they build
cron windows around the current hour that must still hold if the hour ticks over
mid-test, and there no window of the required shape fits without wrapping midnight.
One of them skipped on this run, which reached it after midnight: the fifth case._
