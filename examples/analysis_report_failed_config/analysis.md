# Evidence Bundle Human-Review Report

## Scope

| Field | Value |
|---|---|
| **Unit** | `example-api.service` |
| **Collected at (UTC)** | `20261213T013808Z` |
| **Collector version** | `0.11.1` |
| **Analyzer version** | `0.11.1` |
| **Collection mode** | `synthetic_fixture` |
| **Journal access** | `not_applicable_fixture` |
| **Computed manifest.tsv sha256** | `645ace85d65772c1cdbb3208a881ecf990a4b27f01446f4ffe3fa05e4106fb91` |
| **Validation status** | **valid_with_limitations** |

> This report is evidence-linked and observational, with bounded review guidance. It names no cause and authorizes no restart, reload, reset, or other state-changing action.

## Parsed State Facts

| Property | Captured value |
|---|---|
| `LoadState` | `loaded` |
| `ActiveState` | `failed` |
| `SubState` | `failed` |
| `Result` | `exit-code` |
| `MainPID` | `0` |
| `ExecMainCode` | `1` |
| `ExecMainStatus` | `1` |
| `NRestarts` | `0` |
| `Restart` | `on-failure` |
| `RestartUSec` | `100ms` |
| `User` | `example-api` |
| `Group` | `example-api` |
| `WorkingDirectory` | `/opt/example-api` |
| `FragmentPath` | `/etc/systemd/system/example-api.service` |

## Validation

### Limitations

- health.txt was written by a command that exited 22. Read it as the output of a failed command rather than as a complete answer.
- health.stderr was written by a command that exited 22. Read it as the output of a failed command rather than as a complete answer.

## Observations Requiring Human Review

### OBS-UNIT-FAILED (review)

The unit is reported as failed in the captured state evidence. Review Result, ExecMain fields, and the bounded journal window before considering a recovery action.

**Evidence:** `systemctl-show.txt`, `systemctl-status.txt`  
**Next step:** docs/review_guide.md#failed-unit

### OBS-CONFIG-LIKE (review)

The journal contains a configuration-like signal. Confirm the current configuration against a known-good baseline before considering service recovery.

**Evidence:** `journal.txt`, `systemctl-show.txt`  
**Next step:** docs/review_guide.md#configuration-signals

## Next Review Step

Work the referenced section of docs/review_guide.md in the repository that produced this report. Preserve the bundle, verify scope and safety, and treat this report as review input rather than an execution instruction.
