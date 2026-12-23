# Code-health audit: branchdam-mobile

**Scope.** The shared Go core and its gomobile binding, the Android app, the iOS app and CI at `05e01dc` (release 0.7.25).

**Status.** No fixes are in this PR. By the owner's decision every finding is filed as a Task Master issue under epic #583, including the P0 and P1 findings the audit rules would normally fix alongside the report. Security hardening findings are handled in their own PRs and are added here once those are merged.

## How the audit was run

Three parallel sub-audits each read one area against the repo skill, and tried to refute their own findings. The P0 and most P1 findings were then checked again against the source before filing. The two iOS-only P1 findings rest on the sub-audit's reading, with a second look at the change-history walk.

| Layer | Method |
|---|---|
| Go core and CI | Read `core/`, the binding and the workflows. `go test -race` and govulncheck in both modules. Timed the telemetry query on databases of 2,000 to 20,000 rows. |
| Android | Read ingest, card import, deletes, settings and the view models. Built the AAR; ran all 758 unit tests and `lintDebug`. |
| iOS | Read ingest, background sync, card import, Safe Space, Gallery and pairing. No Swift toolchain was available, so nothing was compiled or run. |

### What the code already does well

These were checked and left alone. Changing them would be a regression.

- **Reclaim gate.** `SafeSpaceReclaim` refuses on a missing row, node or baseline, a server error, a hash mismatch, a wrong tier or a trashed state. The P0 is wrong input to the gate, not a hole in it.
- **Uploads.** Claims are atomic, and an auth failure, a full server or an interruption uses no retry.
- **Downloads** verify BLAKE3 before a file is accepted.
- **Network.** Redirects are refused, TLS 1.2 is the minimum, and release builds allow HTTPS only.
- **Key rotation** stores the new key before switching.
- **Android.** The API key is only in encrypted preferences. Staging uses a part file, fsync and rename. The pending-import intent is saved before the scan cursor moves.
- **iOS.** The Keychain items stay on the device. Background tasks complete exactly once. Every resource of a photo needs a server verdict before it is deleted.
- **Tooling.** govulncheck finds nothing in either module.

## Severity model

- **P0:** loss or corruption of an original, or deleting a local copy that is not safely backed up.
- **P1:** silent library or lineage corruption, files silently never uploaded, credential exposure, or a crash or outage in normal use.
- **P2:** wrong behaviour the user can see, with a workaround; a silent failure; a resource leak; a missing guardrail or test on a data-loss path; or a maintainability hazard the next change is likely to trip over.
- **P3:** minor bugs, drift, cleanup.

## Findings

52 issues: 1 P0, 14 P1, 25 P2, 12 P3. The file and line, failure scenario and fix are in each issue. "Reproduced" means a throwaway test showed the behaviour; "traced" means it was established by reading the code and its callers.

| # | Finding | Evidence | What changed |
|---|---|---|---|
| 1 | **P0** `fix(core): keep identical photos separate when a queued upload's content changes` | Reproduced in part, rest traced | Filed as #584 |
| 2 | **P1** `feat(agent): add a stable serverId to the handshake` | Traced | Filed as s3ntin3l8/branchdam#1582 |
| 3 | **P1** `perf(core): index upload_queue.blake3_hash so telemetry does not stall every iOS sync` | Measured | Filed as #585 |
| 4 | **P1** `fix(core): never take a photo's backup status from its filename` | Reproduced in part, rest traced | Filed as #586 |
| 5 | **P1** `fix(core): don't let an unreachable server use up upload and event retries` | Reproduced in part, rest traced | Filed as #587 |
| 6 | **P1** `fix(core): re-offer the library after pairing with a different server` | Reproduced | Filed as #588 (after s3ntin3l8/branchdam#1582) |
| 7 | **P1** `fix(android): show failed uploads and stop reporting a sync against an unreachable server as successful` | Traced | Filed as #589 (after #587) |
| 8 | **P1** `fix(android): show a RAW+JPEG pair as backed up only when both files are` | Reproduced | Filed as #590 (after #586) |
| 9 | **P1** `fix(android): don't advance the scan cursor while photo access is partial` | Reproduced in part, rest traced | Filed as #591 |
| 10 | **P1** `fix(android): exclude queue.db and the encrypted prefs from device-to-device transfer` | Traced | Filed as #592 |
| 11 | **P1** `fix(android): run the card import as foreground work and report an interrupted one` | Reproduced in part, rest traced | Filed as #593 |
| 12 | **P1** `fix(android): tell the user which card files are not imported` | Traced | Filed as #594 (after #593) |
| 13 | **P1** `fix(ios): keep pending uploads valid when the app container path changes` | Reproduced in part, rest traced | Filed as #595 (after #598) |
| 14 | **P1** `fix(ios): don't let one unrecordable edit stop discovery of new photos` | Traced | Filed as #596 |
| 15 | **P1** `fix(ios): tell the user which card files are not imported` | Traced | Filed as #597 |
| 16 | **P2** `fix(core): point a pending upload at the newly staged copy when the old one is gone` | Reproduced in part, rest traced | Filed as #598 |
| 17 | **P2** `fix(core): do not trash the server copy while another phone item still uses it` | Reproduced | Filed as #599 |
| 18 | **P2** `fix(core): forget a server removal once the item is uploaded again` | Reproduced | Filed as #600 |
| 19 | **P2** `fix(core): upload the files that fit when a batch exceeds the server's free space` | Reproduced | Filed as #601 |
| 20 | **P2** `fix(ci): build a manually dispatched release from its tag` | Traced | Filed as #602 |
| 21 | **P2** `fix(android): include a motion photo's video in the Gallery backup status` | Traced | Filed as #603 (after #590) |
| 22 | **P2** `fix(android): start a sync after a card import` | Traced | Filed as #604 (after #593) |
| 23 | **P2** `fix(android): check free space before staging a card, "Import now" or a gallery selection` | Traced | Filed as #605 (after #593) |
| 24 | **P2** `feat(android): show photos waiting for an import decision inside the app` | Traced | Filed as #606 |
| 25 | **P2** `fix(android): keep scanning after an unrelated QR code` | Reproduced | Filed as #607 |
| 26 | **P2** `fix(android): record a delete before the system dialog, not after it` | Traced | Filed as #608 |
| 27 | **P2** `feat(ios): ask about server trash for deleted photos and handle server removals` | Traced | Filed as #609 |
| 28 | **P2** `fix(ios): delete a Safe Space selection with one system prompt` | Traced | Filed as #610 |
| 29 | **P2** `fix(ios): only open the engine with a confirmed server URL` | Traced | Filed as #611 |
| 30 | **P2** `fix(ios): open the engine at launch without photo access` | Traced | Filed as #612 (after #611) |
| 31 | **P2** `fix(ios): scan the camera roll inside the background task` | Traced | Filed as #613 (after #596) |
| 32 | **P2** `fix(ios): count failed uploads once and record the last sync truthfully` | Reproduced in part, rest traced | Filed as #614 (after #587) |
| 33 | **P2** `fix(ios): report failed Gallery uploads instead of "already backed up"` | Traced | Filed as #615 |
| 34 | **P2** `fix(ios): include the Live Photo video in the Gallery backup status` | Traced | Filed as #616 |
| 35 | **P2** `fix(ios): bound staging space and respect mobile data outside the backfill` | Traced | Filed as #617 |
| 36 | **P2** `feat(ios): offer photos that become visible after access is widened` | Traced | Filed as #618 (after #596) |
| 37 | **P2** `fix(ios): finish a card import in the background, report an interrupted one, and start a sync` | Traced | Filed as #619 |
| 38 | **P2** `fix(ios): correct the Gallery delete text and end failed loads` | Traced | Filed as #620 |
| 39 | **P2** `fix(ios): show an error when the camera is not allowed for QR pairing` | Traced | Filed as #621 |
| 40 | **P2** `feat(ios): list photos waiting for an import decision in the app` | Traced | Filed as #622 |
| 41 | **P3** `fix(core): map a server removal to every phone copy of the photo` | Traced | Filed as #623 (after #600) |
| 42 | **P3** `docs(core): describe what SyncBatch returns for a cancelled batch` | Traced | Filed as #624 |
| 43 | **P3** `fix(core): let cancel calls through while open or close is waiting` | Traced | Filed as #625 |
| 44 | **P3** `chore(ci): close the gaps in the Go format, coverage and gomobile version checks` | Traced | Filed as #626 |
| 45 | **P3** `fix(ci): fail the ELF alignment check when it finds nothing to check` | Traced | Filed as #627 |
| 46 | **P3** `docs: correct Makefile paths and the emulator seccomp note` | Traced | Filed as #628 |
| 47 | **P3** `fix(ci): give the release build jobs read-only tokens` | Traced | Filed as #629 (after #602) |
| 48 | **P3** `perf(android): stop the backfill from reading every status per photo` | Traced | Filed as #630 |
| 49 | **P3** `fix(android): move the remaining user-facing text to strings.xml` | Traced | Filed as #631 |
| 50 | **P3** `ci(android): make lintDebug pass and run it in CI` | Tool output | Filed as #632 (after #592) |
| 51 | **P3** `fix(ios): show lineage review save errors and review more than 200 items` | Traced | Filed as #633 |
| 52 | **P3** `fix(ios): remove or wire controls that do nothing` | Traced | Filed as #634 |

## Guardrails

Each issue names the test that must fail before the fix and pass after it. Android lint is not run in CI yet; that is one of the findings.

## Evidence

```sh
(cd core && go test -race ./...) && go test -race ./...
govulncheck ./... && (cd core && govulncheck ./...)
make mobile-build-android && make android-test
(cd android && ./gradlew lintDebug)
```

## Not covered

- Nothing ran on a device, emulator or simulator. Container moves, permission changes, phone-to-phone transfer and USB behaviour come from code and platform documentation.
- Neither app got a systematic accessibility pass.
- The Android Safe Space, server gallery, lineage review and onboarding screens were not read in full.

## Deferred backlog

Everything in the table above is open work, tracked by epic #583. GitHub's `blocked_by` holds the order where one fix builds on another.
