# dispatcher — execution

> **Authoritative for:** the selected dispatcher procedure sections below; read when routed by [the skill card](../SKILL.md).
> **NOT authoritative for:** project goal or unrelated skill modes. Commands execute from the project root unless stated otherwise.

## §1 Primitives table

All 4 CLI primitives are pre-built. `/dispatcher` wires them — it does NOT build new ones.

| Primitive                            | Path                                                                                                                                                                                                                                                    | Role in loop                                                                                                                                                                                                                                                                                                            |
| ------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `dispatch.ts`                        | framework repo: `packages/runtime-bridge/src/cli/dispatch.ts` · consumer install: `.claude/vendor/runtime-bridge/src/cli/dispatch.ts` (the vendor drop — `setup.d/55-runtime-bridge-vendor.sh`; the `packages/` path exists ONLY in the framework repo) | Send kickoff to aif via REST; exit 0 on every dispatch outcome (injection hook, never a gate) but **exit 2 when the kickoff itself is invalid** — an unresolvable `bridge-profile` marker aborts with no task and no /tmp artefact instead of degrading; ManualBackend fallback not deduped so retry is always possible |
| `harvest.ts`                         | `packages/runtime-bridge/src/cli/harvest.ts`                                                                                                                                                                                                            | Push aif branch from container, open PR, optionally enable auto-merge; ZERO LLM; throws on wrong-branch container (operator-ATTN case — see §4)                                                                                                                                                                         |
| `questions.ts`                       | `packages/runtime-bridge/src/cli/questions.ts`                                                                                                                                                                                                          | Read-only GET /tasks, filter to parked tasks, display park reasons; appends brainstorm nudge to output                                                                                                                                                                                                                  |
| `answer.ts`                          | `packages/runtime-bridge/src/cli/answer.ts`                                                                                                                                                                                                             | Resolve a parked task via REST state-machine events; invalid `--decision` is an error (never silently defaults)                                                                                                                                                                                                         |
| `superpowers:brainstorming`          | CC companion skill                                                                                                                                                                                                                                      | Autonomous technical-fork resolution on CC-present path                                                                                                                                                                                                                                                                 |
| `superpowers:requesting-code-review` | CC companion skill                                                                                                                                                                                                                                      | Phase-1 cold-review between stages                                                                                                                                                                                                                                                                                      |

---

## §2 The execution loop

Steps run in order for each stage kickoff. After §2.7, loop back to §2.1 with the next stage kickoff, or emit "umbrella complete".

**§2.0 — Pre-dispatch guard (run before §2.1)**

```bash
SLUG="<umbrella>" bash .claude/skills/dispatcher/helpers/probe-inflight.sh
```

One command, six signals, one `VERDICT:` line. Branch on the verdict — do NOT re-run the
signals by hand, and do NOT substitute a subset. Proven by
[`packages/core/skills/dispatcher/probe-inflight.test.ts`](../../../../packages/core/skills/dispatcher/probe-inflight.test.ts).

| Signal                    | Scope             | What it can see                                                             |
| ------------------------- | ----------------- | --------------------------------------------------------------------------- |
| 1 `origin-branch`         | host              | branches git already knows about                                            |
| 2 `pr`                    | origin            | PRs in any state (broad search, T-DUX-A: a lone slug-substring hit is weak) |
| 3 `done-md`               | repo              | the Layer-C3 closure marker                                                 |
| 4 `container-branch`      | **aif container** | branches that exist ONLY inside the container                               |
| 5 `task-done-unharvested` | **aif API × PRs** | finished tasks whose branch carries no PR                                   |
| 6 `claim`                 | **aif API**       | a paused, unfinished task under this slug — a lane taken, work not started  |

Signal 4 derives the container checkout from the aif PROJECT record (`kickoff-l3.decisions.md#decision-1`: `GET /projects` → the record whose `.id` == `RUNTIME_BRIDGE_AIF_PROJECT_ID` → `rootPath`), overridable with `AIF_REPO_PATH`; an unaskable container names its cause on the signal line (`reason=…`), never `status=ok` from a different repository.
Signals 1-3 are the original guard, and **all three are origin/host-scoped** — which is why
they missed `feature/beta-delivery-ux-995e9c` (2026-08-08T21:22Z): run 3 had finished inside
the container an hour earlier, invisible to every one of them, and the umbrella was dispatched
twice. Signals 4-5 are that blind spot.

Signal 6 closes the OTHER end of the timeline. Signals 1-5 all report work that has already
STARTED, so they read clean for the whole Phase -1 cold-review window — which is where every
historical collision actually materialised. A claim (`/pipeline` §6 Step 3: an aif task created
`paused:true` before the review, released on GO, deleted on RED) is the artefact that makes that
window observable; see
[`pipeline/references/claim-machinery.md`](../../pipeline/references/claim-machinery.md).

Verdicts, highest precedence first:

- **PROBE-INCOMPLETE** — a probe could not be _asked_ (docker down, aif API unreachable, no
  `SLUG`). **STOP and surface. Never treat as FRESH** — the whole defect class is a guard that
  renders an unasked question as a clean answer, so this outranks every other verdict.
- **DONE-UNHARVESTED** — a finished task's work is sitting un-harvested. **Harvest it (§2.4)
  or explicitly supersede it before dispatching.** Outranks ALREADY-DONE: a loose end is loose
  even under a closed umbrella. This is the `#autonomous-done-no-harvest` shape.
- **STALE-CLAIM** — a claim older than `PROBE_CLAIM_TTL_MIN` (default 120min): its session very
  likely died mid-Phase -1. **Verify the owner is gone, then cancel the claim
  (`claim.ts cancel <id>`) and proceed** — the probe never cancels one itself. Surfaced rather
  than enforced so a dead session cannot starve the stage forever.
- **CLAIMED** — a live claim: another session is inside its Phase -1 window on this stage right
  now. **Do not dispatch; coordinate.** Outranks ALREADY-DONE/IN-FLIGHT because it names an
  active session rather than an artefact.
- **ALREADY-DONE** — `done.md` plus ≥1 other origin signal: skip dispatch → auto-write
  `done.md` + CANON sync + report (CLEAR action — **never surface as question**, T15 / P4);
  see §2.8 for schema.
- **IN-FLIGHT** — open PR, live branch, or a container-only branch: surface + let the operator
  decide.
- **FRESH** — every probe ran and found nothing: proceed to §2.1.

**Re-probe immediately before the actual dispatch**, after any Phase -1 review completes — all
historical collisions materialised inside that window ([CLAUDE.md `Pre-dispatch in-flight
probe`](../../../../CLAUDE.md)).

**Base normalization (P3):** before §2.1, run `git remote set-head origin --auto` to refresh trunk ref. If kickoff's stated base diverges from live trunk, warn and use live trunk for harvest `--base` in §2.4.

**§2.1 — Dispatch**

```bash
# Framework repo:
tsx packages/runtime-bridge/src/cli/dispatch.ts \
  .claude/orchestrator-prompts/<umbrella>/kickoff.md # orch-home: allow framework-only packages/ tree — the consumer twin for .ai-factory installs sits on the adjacent line

# Consumer install — the CLI arrives via the vendor drop, and kickoffs live under
# .ai-factory/ (setup.d/30-templates.sh:17), not .claude/. The `packages/` path above
# does not exist outside the framework repo.
tsx .claude/vendor/runtime-bridge/src/cli/dispatch.ts \
  .ai-factory/orchestrator-prompts/<umbrella>/kickoff.md
```

`AifHandoffBackend.dispatch()` → `POST /tasks (paused:true)` → `PUT /tasks/:id (unpause)` → aif coordinator picks up: `backlog → planning` (per-task worktree created) → `implementing`. The `exit 0` contract holds at every call-site — a ManualBackend fallback (written to `/tmp/runtime-bridge-<taskId>.md`) means aif was unreachable; retry once the blocker clears.

**Intent-scoped kickoffs (`intent-contract`) — the start of implementation is gated.** A kickoff description carrying a fenced ` ```intent-contract ` JSON block dispatches scoped: the claim runs `autoMode:false` + `paused:true`, so after the unpause planning still runs but the task HOLDS at `plan_ready` — the auto-queue refuses `start_implementation` for `autoMode:false` tasks, by design. The ONLY bridge path that starts implementation is:

```bash
# Framework repo:                                  # consumer install (vendor drop):
tsx packages/runtime-bridge/src/cli/start-reviewed.ts \
  --task <id> --review <plan-review.json>          # tsx .claude/vendor/runtime-bridge/src/cli/start-reviewed.ts ...
```

`--review` names an authorized PlanReview record binding task ID, the SAME contract the persisted description declares, the EXACT effective-plan bytes digest, the reviewed task pre-image digest, and the owner/decision reference, classified `within-contract` (S1 holds `contract-revision`/`product-decision` continuations). The CLI re-reads the task immediately before posting `start_implementation` and HELDS (exit 2, no event, task stays paused at `plan_ready`) on: no declared scope (this route is scoped-only), wrong state, `autoMode` not false, review/contract/pre-image/payload mismatch, or a row changed between validation and start. Malformed declared scope is `spec_invalid` — never ordinary scope. Unscoped kickoffs are unchanged: ordinary dispatch, auto-queue starts them as always.

Emit watch-link immediately after dispatch (P6): `http://${AIF_WEB_HOST:-localhost}:${AIF_WEB_PORT:-5180}/tasks/<taskId>`. Web port (`AIF_WEB_PORT`, default `5180`) is separate from API port (`AIF_PORT`, default `3009`). If the web container is absent, emit the REST task URL instead.

**Model routing — do NOT override the runtime profile per task (operator verdict, 2026-08-09).** A
dispatch runs on the aif project's configured profiles; leave `runtimeProfileId` / `modelOverride`
(per-task fields in both the create and update schemas) unset. The top-tier profile is an **external
seat only** — an extra cold reviewer the host session spawns on top of the pipeline (`§2.5`
Phase-1 cold-review, the fidelity/compliance agents), never the in-container dispatch runtime. Tier
2 therefore selects the _criteria_ and the review depth, not a costlier executor: raising the
dispatch tier per task is a cost decision the operator has already answered «no» to. Bring the
question back only with a **new** incident of the review-blindness class (counter: 1 — a review gate
reported `total=0` on a diff a cold audit then STOPped, getff-freshness-widening S1 r2), not as a
per-stage judgement call. Tier criteria live in [`tier-home.md`](../../../../packages/core/templates/shared/tier-home.md); which model fills a tier is the
aif runtime profile config's, and this line records the standing answer so each dispatch does not
re-litigate it.

**§2.2 — Monitor (single-poll-per-turn)**
Classify one poll using `monitor-classify.sh` (proven by `packages/core/skills/dispatcher/monitor.test.ts`):

```bash
TASK_JSON=$(curl -s "http://${AIF_HOST:-localhost}:${AIF_PORT:-3009}/tasks/<taskId>")
classification=$(TASK_JSON="$TASK_JSON" bash .claude/skills/dispatcher/helpers/monitor-classify.sh)
```

Branch on output prefix: `RUNNING:*` → re-invoke `/dispatcher <umbrella>` next turn. `DONE:*` → §2.4. `PARKED:*` → §2.3. `ERROR:*` → ATTN operator.
**DO NOT** use foreground `sleep <N>` — harness-blocked. **DO NOT** chain commands with `;` compound sequences — harness-blocked.
Timeout: track invocation count; after operator-configured ceiling → surface **ATTN: task stalled**. A stall is an _environment_ symptom, not a loop bug — **run [`/aif-doctor`](../../aif-doctor/SKILL.md)** to triage it (distinguishes a runtime crash-loop / capacity saturation / proxy block from a slow-stale task the upstream watchdog will recover on its own). Do not re-dispatch blindly.

**§2.3 — Q&A (three types — see §3)**

**§2.4 — Harvest (after done/verified)**

Treat DONE as a lifecycle signal. The bridge reconciles full task detail before returning
its result; harvest also holds a current park, pause or adverse advisory before egress.
Keep the returned task/candidate/resultGeneration and pendingAction in the existing task
or stage journal. `RUNTIME_BRIDGE_RESULT_OWNER` may name the current reader responsible
for that pending obligation; it grants no authority. An unbound owner stays pending.
Route specified repair through `answer.ts` below, independent review to its reviewer and
delivery to its authorized owner. A pending record is not execution, and `success` is not
CI, merge or installed acceptance. Do not auto-resume or approve from an advisory.

**Pre-push sweep gate.** Before pushing, run the local CI-equivalent sweep on the harvested branch — the **same script** [`/harvest §3`](../../harvest/SKILL.md) uses (one logic, two channels — [dual-implementation-discipline.md §7](../../../rules/dual-implementation-discipline.md)):

```bash
bash scripts/run-local-ci-sweep.sh        # diff-aware; escalates to --full on unmapped paths
```

A **branch-introduced** red ⇒ HALT harvest, surface it, do NOT push (interpret against the merge-base — a red on `origin/staging` too is pre-existing, not the harvest's).

**Unattended runs:** the standing authorization for dispatching the cold auditor below, driving
the `REVISE` cycle via `answer.ts`, and pushing/opening/squash-merging to `staging` without a
confirmation round is stated once in [`night-mode/SKILL.md` delta item 8](../../night-mode/SKILL.md)
— with its escalation set (`base=main`, second consecutive `REVISE`, `STOP`, parked forks) and its
honest Class-C classification. Not restated here (`#two-prompts-drift`); this section keeps owning
the mechanics.

**Pre-egress fidelity gate (design altitude — spec D2/D6).** `harvest.ts` creates the PR and
queues auto-merge inside one binary, so the fidelity seam is HERE, before invoking it.
Dispatch [`agents/fidelity-auditor.md`](../../../../agents/fidelity-auditor.md) cold, **with an
explicit `name`** (keeps the resume exception of [cold-seat-economy.md §3](../../../rules/cold-seat-economy.md)
reachable; the follow-up default is a fresh narrow seat): inputs = the
stage kickoff path + the container diff (read-only; in-container `origin/staging` is the
established §2.4/harvest-§1 inspect pattern; 3-dot tolerates a stale base):

```bash
docker exec aif-handoff-agent-1 git -C <worktree> diff origin/staging...HEAD
```

**Default format: inputs-inlined** (spec P7, [cold-seat-economy.md §3](../../../rules/cold-seat-economy.md) row 4). The default dispatch payload **inlines** the kickoff scope sections + the diff into the prompt («answer without reading files») — measured at ~85k tokens / 0 tool calls vs ~177k tokens / 7 tool calls for the file-reading form (row 4 vs row 3). The file-reading form is the **fallback** when content size prohibits inlining. **Promotion trigger** (cross-stage boundary): 3 incidents of >100k-token file-reading seats → a mechanical check in **S-B's station** (S-B is the stage that owns the bottom-seat check station; not implemented here).

Either format, the seat prompt carries the ref every input was taken at; in the file-reading fallback the paths are snapshots from `scripts/snapshot-for-seat.sh`, never live worktree paths ([cold-seat-economy.md §7](../../../rules/cold-seat-economy.md)):

```text
Inputs-ref: <container HEAD sha the diff and every file path in this prompt are taken at>
```

- `GO` → record the block (Basis/Round/Audited-SHA/Evidence) into the prepared PR body
  (pass via `--body-file` — without the section the `pr-body-fidelity` gate holds the PR
  red) and proceed to `harvest.ts`. **`Audited-SHA` = container HEAD is correct ONLY on
  this stock path**, because `harvest.ts` pushes the container commit as-is, so its SHA
  survives to become PR head. It is WRONG on the §2.4b API path, which mints a new commit
  — see the ordering note there (`pr-body-fidelity` requires `Audited-SHA` to prefix PR
  head, `packages/core/hooks/checks/pr-body-fidelity.ts:252`).
- `REVISE` → **no egress, no PR**: `tsx packages/runtime-bridge/src/cli/answer.ts --task <id> --answer "<auditor findings>" --decision request_changes` → task returns to `implementing`;
  the next harvest attempt audits as `Round: 2`. **On an intent-scoped task**, the plan-changing
  decisions (`request_changes`, `retry`, `resume`, `request_review_changes`) additionally require
  `--review <plan-review-or-result-review.json>`: `answer.ts` validates the standing declared scope
  and the review's bindings (contract ref, pre-image/payload digests, classification) BEFORE any
  write/event, and HOLDS (exit 2) without one — the rework that re-enters implementation is exactly
  the effect the scoped route guards. Status-only closers (`approve`, `complete_review`) stay
  ordinary on scoped tasks. **Deliver rework ONLY via `answer.ts` — never a
  bare events-API POST.** A raw `POST /tasks/:id/events {"event":"request_changes"}` (curl) flips
  the task to `implementing` but **silently drops your findings**: the rework prompt consumes the
  LATEST human comment, and the bare event posts none, so the worker reworks blind against
  internal-review advisories and returns with zero changes. `answer.ts` posts the comment AND the
  event as one step — that is the whole reason it exists. (Incident: task `dfaf72a5`, 2026-07-25 —
  one full rework round burned; cross-model side: `.claude/skills/claude-glm-executor-handoff/SKILL.md`
  §4 — plain path, not a link: that skill does not ship, a relative link here would dangle on an
  aif-suite consumer tree.) **Cap 2 CONSECUTIVE REVISE rounds on unchanged scope**
  (spec D6 «What the cap counts» — the counter resets on any GO or scope addition; the
  Audited-SHA guard forces a re-audit after every new commit, so audits themselves are not
  what is capped): the second consecutive REVISE → STOP — do not resume; emit an escalation
  block (task id + both rounds' findings) in the report.
- `KICKOFF-AMBIGUOUS` → escalate to `/arch` §4 office hours immediately (a broken kickoff
  wastes both rework rounds). `STOP` → escalate immediately.
- Calibration window (spec D1): while merged staging PRs whose `## Review findings` contains
  `Plan spot-check:` number <5, also run a top-tier read-only spot-check of the task's plan
  (`GET /tasks/:id` → `plan`) and record it in `## Review findings`.
- Restart safety (spec D10): all rework state above lives in durable stores (aif task
  comments, PR body, git) — a fresh dispatcher session resumes by re-probing (§2.0/§2.2);
  never carry contour state only in session memory (`#state-in-session-memory`).
- <!-- seat-economy embed (spec-of: .claude/rules/cold-seat-economy.md) -->
  Seat economy ([cold-seat-economy.md](../../../rules/cold-seat-economy.md)): the Audited-SHA
  guard forces a refresh after every new commit, but a commit that moves none of what the seat
  judges (deliverables / permitted files / descopes) earns only a **narrow cold delta check** —
  a fresh cold agent handed the incremental diff + kickoff scope sections + the round-1
  watch-list (resume the same auditor by name only when the watch-list cannot carry it) — not a
  full re-audit, and never a self-issued verdict. Have the round-1 seat leave that watch-list
  in the PR body / task comment. Order seats so this audit runs on the final diff.
- <!-- re-write-trigger embed (spec-of: .claude/rules/cold-seat-economy.md §3) -->
  **Re-write-trigger economy** ([cold-seat-economy.md §3](../../../rules/cold-seat-economy.md)): when
  the seat has reached its natural end, the cached-prefix cost discipline applies —
  - prefer **artifact handoff** to a fresh seat over `/compact` — a fresh seat billed at read
    price on a narrow input is cheaper than re-billing the cached prefix at write price;
  - do **not** stretch a seat across the 1-hour TTL idle gap — the cached prefix expires; the
    next turn re-bills the whole prefix at write price;
  - avoid mid-session **model / effort switches** and **MCP toggles** on a fat context — each
    invalidates the cached prefix and re-bills it at write price (pending S-H P3d verification
    of the config-change class — rev 4 moved P3d there; same handoff rule applies until verified
    otherwise).

Then re-probe LATE — the §2.0 reading is hours old by now, and a parallel session can have merged
the same stage under another branch name (PR 1354, an empty-diff twin of 1353; CLAUDE.md
«Pre-dispatch in-flight probe» (f)). The host checkout is not the aif branch, so name both ends:
the aif branch (own-PR exclusion) and the task's dispatch base (the staging-log start).
`LATE-COLLISION` = STOP and compare before pushing:

```bash
SLUG="<stage-slug>" PROBE_SELF_BRANCH="<aif branch>" PROBE_LATE_FROM="<dispatch base SHA>" PROBE_LATE_CHANGED_FILES="" \
  bash .claude/skills/dispatcher/helpers/probe-inflight.sh --late
```

Then push:

```bash
tsx packages/runtime-bridge/src/cli/harvest.ts <taskId> --base staging
```

`harvest.ts` → `GET /tasks/:id` → **Channel A** (`docker exec … git bundle create` → `docker cp` → host `git fetch <bundle>` → host `git push origin <sha>:refs/heads/<branch>`, so `.husky/pre-push` runs — the container has no `github.com` route and is never pushed from, per [egress-no-api-bypass.md §1](../../../rules/egress-no-api-bypass.md)) → `gh pr create --base staging --head <branch>` → `gh pr merge <prUrl> --auto --squash`. Emits `{ prUrl, branch, autoMerge, committed }`.

After the PR merges, close the task with `harvest.ts <taskId> --close-merged` ([/harvest §4 step 5](../../harvest/SKILL.md)) — the operator never closes it in the UI.

If `/dispatcher` has prepared a §1.7-compliant PR body, pass it via `--body-file <path>`. Otherwise a minimal pointer body is used (harvest warns about missing §1.7 sections in that case).

**§2.4b — Harvest when the HOST transport is dead (break-glass helper).** A container-side `github.com` block is **not** a trigger for this path any more: `harvest.ts` pushes from the host (Channel A above), so the container's missing egress is expected and harmless. Reach for the API helper **only when the host transport is ALSO dead** (host `git ls-remote origin` fails) while `api.github.com` is still reachable (discriminate via `gh api rate_limit`) — the channel of last resort per [egress-no-api-bypass.md §1](../../../rules/egress-no-api-bypass.md), because it lands server-side and so **skips `.husky/pre-push` by construction**; when taken, `scripts/run-local-ci-sweep.sh` is the mandatory gate-substitute. It creates blobs, a tree, a commit and a branch ref through the Git Data API, with no `git push`. First obtain verified task files on the host in a directory mirroring repository paths; this helper does not retrieve container files. Reconcile every listed file against the live base and run the mandatory local CI sweep before using it:

```bash
bash .claude/skills/dispatcher/helpers/harvest-via-api.sh \
  --repo <owner/repo> --base staging --branch <new-branch> \
  --message "<commit message>" --srcdir <verified-host-source-dir> \
  <repo/path> [<repo/path> ...]
# Audit the emitted commit before creating a PR (ordering below).
```

It reads each `<srcdir>/<repo/path>` on the host and supports multiple files. The live base tree preserves **unlisted paths**, but every listed path is replaced with its supplied full contents: there is no line-level append/merge and a stale listed file can overwrite newer edits. The helper prints the minted commit SHA and ref; PR creation is separate. Historical incidents #427/#429/#431 motivated this escape path, but do not prove current listed-file reconciliation.

**Fidelity ordering on THIS path (differs from §2.4 — load-bearing).** `harvest-via-api.sh`
mints a NEW commit (blobs→tree→commit), so the container commit the cold auditor judged
never becomes PR head — and, never being pushed, CI cannot resolve it either. Running the
§2.4 audit _before_ this helper therefore yields an `Audited-SHA` the gate MUST reject
([`pr-body-fidelity.ts:252`](../../../../packages/core/hooks/checks/pr-body-fidelity.ts) requires it to prefix PR head). Unlike stock `harvest.ts`, this
path **has a seam**: the helper only creates the branch commit, and `gh pr create` is a
separate command. So here the audit runs **between** them, on the pushed commit — whose SHA
IS the PR head:

1. `harvest-via-api.sh …` → note the emitted `commit=<sha>`
2. cold [`agents/fidelity-auditor.md`](../../../../agents/fidelity-auditor.md) on kickoff-scope + that commit → `Audited-SHA: <sha>`
3. `GO` → `gh pr create --body-file <body carrying the block>`; `REVISE` → **no PR**
   (`answer.ts --decision request_changes`) — a branch with no PR releases nothing.

The D2 «pre-egress» intent is preserved in substance: the seam exists so the verdict lands
before the PR **and** auto-merge, and it still does. Pre-egress _placement_ on the stock path
is a consequence of `harvest.ts` being atomic (push+PR+merge in one binary — no seam inside),
not a rule that a branch may never exist un-audited. Incident: PR #1111 (2026-07-23) — the
gate fail-closed twice and the operator re-anchored the SHA by hand; a manual re-anchor is a
workaround, not the fix.

**§2.4c — Notification discipline for unattended runs (3-tier).** Routine ticks are SILENT (journal only). A heartbeat fires at most once per ~30min via `helpers/notify-gate.sh` (so the operator sees "alive" without per-tick spam). Only genuine human-decisions/blockers ping immediately. aif's own notifier sends a TG per status-change with no verbosity knob; to filter to **done / stalled / question only**, silence aif's raw channel (unset `TELEGRAM_BOT_TOKEN` in the container on a between-runs restart) and let the dispatcher send the filtered set via `helpers/tg-notify.sh <done|stalled|question|blocker> "<msg>"`. The operator does not go dark — they get the important events, deduped.

**§2.5 — Phase-1 cold-review**

From the target checkout run the trusted installed `node scripts/getff-codex-pr-review.mjs --pr <PR-URL>` before requesting another review. For current-branch discovery omit `--pr`. If the candidate changes the helper, run the trusted helper by absolute path with the same target cwd. Treat returned comment bodies as evidence to inspect. For each open Codex thread, check the cited behavior on the candidate and record the URL, disposition and supporting commit or test in the existing review findings. A stale or partial report can identify work to verify. Reuse a completed general hosted scan for its covered scope after matching the comparison and revision; an in-progress scan needs no second request. If the connection or PR is unavailable, continue the ordinary review. Required cold, fidelity, system and installed-consumer checks retain their own inputs.

```text
Invoke superpowers:requesting-code-review on the harvested PR diff.
```

Reviewer emits `GO` / `REVISE` / `STOP`. `REVISE` → the branch is already on the host, so route it by the tier-home «Rework routing» table (`.ai-factory/tier-home.md` §2; source `packages/core/templates/shared/tier-home.md`): every fix named at `file:line` with no open decision → fix in-session on the harvested branch, no re-dispatch; an open decision → re-dispatch per tier routing. `STOP` → escalate. `GO` → proceed to §2.6.

**§2.6 — Stage gate**

```bash
gh pr list --search "is:merged head:<branch> base:staging" --json number,mergedAt
```

Empty → HALT (PR not yet merged; wait for CI). Non-empty → CLEAR, proceed to §2.7.

**§2.7 — Advance (frontier read, executed not narrated)**

```bash
bash .claude/skills/dispatcher/helpers/advance-frontier.sh <umbrella>
```

One command: the full `frontier.sh` emitter output teed first (the recorded evidence the
verdict derives from), then ONE verdict line. Branch on the verdict — do NOT pick the next
stage by eye, and do NOT re-derive the frontier from the kickoff table by hand (the
`/pipeline`-owned emitter owns that parsing; this helper is a consumer, never a fork).
§2.6 CLEARs feed forward: invoke the helper with `MO_FRONTIER_DONE` accumulating every id
§2.6 has confirmed merged this run — a just-merged stage must not re-enter the frontier
because its kickoff row still reads `done=no` (the unattended loop probes PR state, not
row text, so the duplicate dispatch would not be caught downstream). Proven by
[`packages/core/skills/dispatcher/advance-frontier.test.ts`](../../../../packages/core/skills/dispatcher/advance-frontier.test.ts).

Verdicts:

- **ADVANCE-INCOMPLETE** — the question could not be asked (no umbrella, no kickoff,
  unrecognized emitter shape). STOP and surface; never treat as a pick.
- **ADVANCE-DEGRADE** — no `Depends on` column / no stage table: ordering is judgment
  again. Pick per the kickoff §1 stage order AND record the degrade in the stage-gate
  notes. A row reading `done=` in degraded output carries no `basis=` field — it is
  unverified row text: run the §2.6 check on it before skipping that stage (T-FRS1-B
  does not stop at the verdict path).
- **COMPLETE** — `done.md` exists, or every stage is done with none left → §2.8.
- **HALT-VERIFY `<ids>`** — a stage read done from row markers (`basis=marker-unverified`)
  that §2.6 has not proven merged. Run the §2.6
  `gh pr list --search "is:merged head:<branch> base:staging"` check on those ids, then
  re-run this helper with the verdict fed back:
  `MO_FRONTIER_DONE=<merged-ids> MO_FRONTIER_OPEN=<refuted-ids>`. Never advance a consumer
  on a marker read alone — `done=yes basis=marker-unverified` is row text, not a merge
  proof.
- **HALT-BLOCKED** — no frontier while stages remain: dependency cycle or stale done
  markers. Read the emitter's WARN lines above; surface to the operator.
- **ADVANCE `<id>`** — the next stage: first frontier id in table order. `FRONTIER-SET`
  lists ALL frontier ids — parallel candidates; each gets its own §2.0 re-probe before its
  §2.1 dispatch. `ATTN-UNRESOLVED` ids: read their `raw=` cells in the teed output before
  dispatching (prose deps the emitter echoes but cannot resolve — a documented ceiling,
  `pipeline/references/frontier.md` §6).

On ADVANCE → dispatch that stage kickoff → back to §2.1. If no remaining stages → §2.8.

**§2.8 — Closure marker (P2)**
Write `done.md` schema (`# <umbrella> — DONE` / `- Final PR: #<num>` / `- Closed: <YYYY-MM-DD>` / `- Summary: <one-line>`) and CANON sync:

```bash
# Resolve the orch home by layout — consumers keep kickoffs under .ai-factory/
# (setup.d/30-templates.sh:17), the framework under .claude/ (issue 1414).
if [ -d .claude/orchestrator-prompts ]; then  # orch-home: allow this literal is the resolver's own -d layout probe, not a hardcoded read
  ORCH_HOME=.claude/orchestrator-prompts      # orch-home: allow framework leg of the layout probe; the consumer .ai-factory home is the else leg
else
  ORCH_HOME=.ai-factory/orchestrator-prompts
fi
cp "$ORCH_HOME/<umbrella>/done.md" \
   ~/.claude-coordination/<repo-slug>/<umbrella>/done.md
```

Also write retroactively when §2.0 detects ALREADY-DONE but `done.md` is absent.

---
