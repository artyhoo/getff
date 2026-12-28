# runtime-bridge vendor copy (S5 A7)

> **Authoritative for:** the vendored runtime-bridge COPY delivered to a consumer at
> `.claude/vendor/runtime-bridge/` — §«What's in the copy» (which files are carried and the
> criterion that admits one), §«Env-var contract» (every env var the vendored CLIs read),
> §«Per-project dedup-log path», §«Parked forks» P1-P5 and §«How to run».
> **NOT authoritative for:** the runtime-bridge design or the framework-side CLI surface — see
> the framework's own `packages/runtime-bridge/README.md` + `DESIGN.md`. Delivery + refresh
> mechanics — see `setup.d/55-runtime-bridge-vendor.sh`. Project goal — see the framework
> `README.md` §«Why this exists».

> **Spec:** [`docs/superpowers/specs/2026-07-23-beta-program-design.md`](../../../docs/superpowers/specs/2026-07-23-beta-program-design.md) §4 A7 (lines 285-289).
> **Kickoff:** [`.claude/orchestrator-prompts/beta-delivery-ux/kickoff-s5.md`](../../../.claude/orchestrator-prompts/beta-delivery-ux/kickoff-s5.md) §3.
> **Plan:** `.ai-factory/plans/feature-beta-delivery-ux-eac3a0.md` (gitignored task plan — container-side) §3 + §4 Tasks 3-5.

## What this is — COPY, not a dependency

This directory is a **one-way COPY** of the framework's `packages/runtime-bridge/src/` subset +
the bash dispatch hook at `.claude/hooks/runtime-bridge-dispatch.sh`. The `factory` install
profile copies it into the consumer repo at `.claude/vendor/runtime-bridge/` so a consumer
(non-framework) project can dispatch aif tasks **without depending on the framework npm package**.

Spec A7 binds COPY (not symlink, not submodule, not npm dep). npm packaging of the bridge is
**deferred to U9** (post-announce) — see «U9 falsifier» below.

## What's in the copy (minimum-for-dispatch subset)

The copy is the **complete transitive import closure of `cli/dispatch.ts`** — verified at copy
time by tracing `import { ... } from '...'` chains:

| File                               | Reached from                                                                                                                                            |
| ---------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `src/cli/dispatch.ts`              | entry                                                                                                                                                   |
| `src/kickoff.ts`                   | dispatch → `../kickoff.js`                                                                                                                              |
| `src/idempotency.ts`               | dispatch → `../idempotency.js`; kickoff → `./idempotency.js`                                                                                            |
| `src/resolver.ts`                  | dispatch → `../resolver.js`                                                                                                                             |
| `src/ManualBackend.ts`             | dispatch → `../ManualBackend.js`; resolver → `./ManualBackend.js`                                                                                       |
| `src/backend.ts`                   | dispatch → `../backend.js`; transitively from most files                                                                                                |
| `src/AifHandoffBackend.ts`         | resolver → `./AifHandoffBackend.js`                                                                                                                     |
| `src/aifWsStatus.ts`               | AifHandoffBackend → `./aifWsStatus.js`                                                                                                                  |
| `src/types.ts`                     | type-only; transitively from most files                                                                                                                 |
| `src/cli/ensure-parallel.ts`       | AifHandoffBackend → `./cli/ensure-parallel.js`                                                                                                          |
| `src/cli/aifHttp.ts`               | cli/ensure-parallel → `./aifHttp.js`                                                                                                                    |
| `src/cli/park.ts`                  | cli/ensure-parallel → `./park.js`                                                                                                                       |
| `src/cli/openQuestion.ts`          | cli/park → `./openQuestion.js`                                                                                                                          |
| `src/cli/cliEntry.ts`              | every `src/cli/*.ts` → `./cliEntry.js`                                                                                                                  |
| `src/resultReview.ts`              | dispatch/answer/ManualBackend/AifHandoffBackend → `../resultReview.js` — intent-scope adapter; forced closure when the scope branch landed (2026-10-10) |
| `src/cli/start-reviewed.ts`        | admitted 2026-10-10 — promised command (see «Agent-loop entrypoints»)                                                                                   |
| `hooks/runtime-bridge-dispatch.sh` | bash PostToolUse hook (paired with this CLI)                                                                                                            |

### Agent-loop entrypoints (added 2026-08-17 — P1 resolved PARTIALLY)

Beyond the dispatch closure, the copy carries the agent-loop entrypoints that shipped skills
**instruct the consumer to run**. The admitting criterion is the one PR #1432 set for the
`reviewer` skill: _a shipped artefact that promises a command obliges the tier to deliver it_ —
otherwise the promise is a documented lie, which is the failure class this project exists to
prevent ([README.md#why-this-exists](../../../README.md#why-this-exists)).

| File                   | Promised by (shipped skills)           | Closure cost                                                   |
| ---------------------- | -------------------------------------- | -------------------------------------------------------------- |
| `src/cli/harvest.ts`   | `dispatcher`, `pipeline`               | + `src/harvest.ts` and its existing result-observation imports |
| `src/cli/answer.ts`    | `dispatcher`, `night-mode`, `pipeline` | existing answer, HTTP and result helpers                       |
| `src/cli/questions.ts` | `dispatcher`, `pipeline`               | existing entrypoint and question helpers                       |
| `src/harvest.ts`       | (closure of `cli/harvest.ts`)          | existing `aifWsStatus.ts` / HTTP result types                  |
| `src/cli/claim.ts`     | `pipeline` (§6 Step 3 claim protocol)  | none new (kickoff/resolver/backend)                            |
| `src/cli/await.ts`     | admitted S3/S4 authoritative read-back | existing backend, observation and HTTP helpers                 |

The entrypoints reuse the existing backend, HTTP and authoritative result-observation
modules in this copy. In particular, harvest imports `aifWsStatus.ts`; it is not a
zero-import module. Every runtime-relative import must resolve inside the vendor tree;
use the source-to-vendor formatter/parity check and installer consumer tests after updates.

`src/cli/await.ts` now carries default subscribed observation, `--once` read-back and the
bounded `--until-actionable --timeout-ms N` route. It reuses that existing import closure.
This adds no action executor or automatic terminated-owner receiver; source delivery,
installed consumption and applicable action authority remain separate.

`src/cli/cliEntry.ts` was admitted 2026-09-05 as the shared entrypoint plumbing every vendored
CLI now imports (the realpath main-module guard + strict argv parsing over node:util
`parseArgs`). It is closure, not a new promise: the copies it replaces were already in this
tree, one per CLI, and the naive non-realpath guard among them made a symlink-invoked CLI exit
0 having done nothing (#1597 review ledger A6-1 / A6-4 / A6-7 / R-6).

`src/cli/claim.ts` was admitted 2026-08-18 under the same criterion, on the same trigger: the
shipped `/pipeline` §6 Step 3 instructs the consumer to run it around the Phase -1 window
(two-phase dispatch, spec §5.3). Its closure was already vendored in full, so the cost was one
file. `src/backend.ts` and `src/AifHandoffBackend.ts` were re-vendored in the same pass — the
claim protocol (`claim` / `release` / `cancelClaim` + the `supportsClaims` guard) lives there,
and a vendored `claim.ts` calling into a pre-split backend would be a copy that cannot run.

`src/resultReview.ts` + `src/cli/start-reviewed.ts` were admitted 2026-10-10 (intent-first-result
S1). `resultReview.ts` is FORCED closure: the scope branch made `cli/dispatch.ts`, `cli/answer.ts`,
`ManualBackend.ts` and `AifHandoffBackend.ts` (all already vendored) import it — a copy without it
does not run. `start-reviewed.ts` is the claim.ts shape again: the shipped pipeline
(`references/dispatch.md` §5) and dispatcher (`references/execution.md` §2.1) scoped-route
contracts instruct running it, and its twin already carries half the route — the vendored
`dispatch.ts` can CREATE an intent-scoped task (`autoMode:false`, held at `plan_ready`), so a copy
that could not advance it past the hold would ship a route with no completion. Closure cost: one
file (`cliEntry`/`backend`/`aifHttp` + `resultReview` already here). The helper it validates
against ships inside the `intent` skill tree (factory delivery), not this copy.

### OCR-reuse modules (getff-ocr-reuse C1a+C1b, 2026-10-29)

| File                          | Reached from                                                                                                     |
| ----------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `src/ocrCoverage.ts`          | `src/cli/ocrTrustedReview.ts` imports `../ocrCoverage.js`.                                                       |
| `src/cli/ocrTrustedReview.ts` | The review-sidecar and `aif-review` cards use `"$PWD/node_modules/.bin/tsx"` to run the installed producer once. |

`src/ocrCoverage.ts` compares a parsed public OCR (`@alibaba-group/open-code-review`
v1.13.3 manifest shapes) result against an independent caller expectation. It is vendored
as a source candidate; C1b's `src/cli/ocrTrustedReview.ts` imports it as its final
coverage gate.

`src/cli/ocrTrustedReview.ts` is the admitted C1b producer slice: one native OCR review
invocation bound to a current, complete declared input set (identity/range/materials/
criteria minting/executable binding/inspection/T0-T1 staleness holds), extended in C2 with
the explicit local-request profile (`--request-file` + `--request-sha256`; no AIF HTTP
call, no invented task fields). The caller's
authoritative output is the machine `--json` stdout + exit code; the verdict file under
`<repo>/.ai-factory/ocr/<uuid>/trusted-review-verdict.json` is best-effort, not
guaranteed. It is a `cliEntry`-family entrypoint (family H in `docs/site/reference/H.json`),
byte-identical in source and vendor, exercised by `test/ocr-trusted-review.test.ts` against
a stub native. For an authorized local request, the caller uses the project-local loader from the review
card and passes the original findings to the reviewer. `setup.d/portable-bindings.sh`
installs the producer and its dependencies whenever it delivers the review-sidecar role or
the `aif-review` context. Python, Go and Cargo consumers receive the context and can
provide project-local `tsx` explicitly. The native binary is offered detect-first through
`setup.d/companions.manifest` (official installer).

Real-run record (operator repo, getff-ocr-reuse C2, 2026-11-01): run 1 HELD
`invocation-nonzero` — the host had no native provider config, because the route
qualification checked binary/auth/--version but never executed a review, so the tool's
documented non-secret `ocr config set provider chatgpt` step had never run. Run 2 executed
the native engine to `complete` over 5/28 paths (gpt-6.1-sol, 349k tokens) and the producer
HELD `incomplete-coverage`: the native's DEFAULT item selection skips tests, Markdown
docs, vendor twins, manifests and fingerprints (extension + default-path checks; upstream
`internal/agent/selection.go`). The full-scope route is the existing `--rule-file` with
`{"rules":[],"include":["**"]}` — a matching include is honored before the
extension/default-path checks; a non-LLM `ocr review --preview` on the C2 range showed all
28 required paths `will_review:true` (root receipts under
`upstream-public-scope-preview/`). The connection card documents this as the normal route
for mandatory-scope reviews. A real full-scope native result driven by the getff producer
on the operator repo exists (run `867a3091…`: `compatible`, 28/28 required paths, 4
findings, repairs landed — raw bytes preserved).

In a separately installed TypeScript consumer, native v1.13.3 reviewed both changed
cards over `fd9f7435..31076fdb` and returned 15 comments. Run
`44abd70c-193b-4f3f-9ecf-1d28bfe6dafa` completed with a `compatible` verdict.
That verdict covers the recorded process, inputs and file coverage. A reviewer must
still reconcile the comments. Productive Dot/OpenMaus use and independent customer
deployments remain unverified.

**Files NOT copied** (deliberate):

- `src/AifFireBackend.ts`, `src/index.ts` — referenced only outside the dispatch closure.
  Await was previously omitted under P1. The admitted S3/S4 continuation now includes it;
  the old measurement is historical and no longer describes this delivered tree. P4's manual
  copy/update mechanism and the idempotency stub remain unchanged.

## Env-var contract

The vendored CLIs read these env vars (same convention as the framework copy; resolution in
`src/resolver.ts` + `src/AifHandoffBackend.ts` for dispatch, `src/cli/harvest.ts` for egress):

| Env var                                   | Purpose                                                                                                                                                                       | Required?                |
| ----------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------ |
| `RUNTIME_BRIDGE_MODE`                     | `manual` / `aif-handoff` / `auto` (auto falls back to ManualBackend if aif-handoff unreachable)                                                                               | yes (or `--mode` flag)   |
| `RUNTIME_BRIDGE_AIF_URL`                  | aif-handoff REST/WS base (default `http://localhost:3009`)                                                                                                                    | for `aif-handoff`/`auto` |
| `RUNTIME_BRIDGE_AIF_MCP_URL`              | aif-handoff MCP base (default `http://localhost:3100`)                                                                                                                        | optional                 |
| `RUNTIME_BRIDGE_AIF_PROJECT_ID`           | project ID for the aif-handoff task queue                                                                                                                                     | for `aif-handoff`/`auto` |
| `RUNTIME_BRIDGE_DEDUP_PATH`               | per-project dedup-log path (see «Per-project dedup-log path» below)                                                                                                           | optional                 |
| `RUNTIME_BRIDGE_AIF_REPO_PATH`            | this project's base clone INSIDE the aif container; overrides what aif's own project record says                                                                              | optional (`harvest.ts`)  |
| `RUNTIME_BRIDGE_AIF_CONTAINER`            | aif container name (default `aif-handoff-agent-1`)                                                                                                                            | optional (`harvest.ts`)  |
| `RUNTIME_BRIDGE_HOST_REPO`                | host clone the egress push runs from — where `.husky/pre-push` executes (default: the cwd's checkout; refused when it is not a checkout of the repository this copy lives in) | optional (`harvest.ts`)  |
| `AIF_HOOK_LANG`                           | operator-facing language: `ru` → Russian, anything else incl. unset → English                                                                                                 | optional                 |
| `RUNTIME_BRIDGE_INTENT_ROOTS`             | path-list scope refs resolve inside (owner configuration, never taken from a reviewed record)                                                                                 | for intent-scoped tasks  |
| `RUNTIME_BRIDGE_INTENT_HELPER`            | absolute path to the shipped `check-result-review.mjs` (lives in the `intent` skill tree, not this copy); unset + scoped task ⇒ `spec_invalid` — fail closed                  | for intent-scoped tasks  |
| `RUNTIME_BRIDGE_INTENT_OBSERVED_REVISION` | current observed-input revision compared against the contract's `observedRevision` (stale ⇒ hold)                                                                             | for intent-scoped tasks  |

Intent-scoped tasks are the one surface these gate: a description carrying a fenced
` ```intent-contract ` block dispatches `autoMode:false` and holds at `plan_ready` until
`start-reviewed.ts` posts `start_implementation` on an authorized PlanReview. Unscoped
descriptions never read the intent env vars and behave exactly as before.

`harvest.ts` needs to know which directory inside the container holds this project. It asks aif
first — every project record carries the `rootPath` aif runs git in, filtered out of
`GET /projects` by `RUNTIME_BRIDGE_AIF_PROJECT_ID` — so on a consumer the answer is the
consumer's own mount, not the framework's. Order: `--repo-path` → `RUNTIME_BRIDGE_AIF_REPO_PATH`
→ aif's project record → a warned last-resort default. The re-run commands harvest prints on a
HOLD name the file by the path it was actually invoked as, so they are runnable from the
consumer install too.

## Per-project dedup-log path

A single hard-coded `/tmp/runtime-bridge-dedup.jsonl` is a global log. Vendored into N
consumers on one host it cross-contaminates dedup state — project B's identical-content kickoff
reads as «already dispatched» because project A dispatched it inside the 24h TTL — and spec A7
(lines 287-288) mandates «dedup-log path becomes per-project».

`src/idempotency.ts` therefore reads:

```ts
const DEDUP_PATH =
  process.env['RUNTIME_BRIDGE_DEDUP_PATH']?.trim() ||
  '/tmp/runtime-bridge-dedup.jsonl';
```

The default is unchanged, so nothing relocates for anyone who leaves the var unset; an empty or
whitespace-only value falls back to it rather than writing to `''`. This section used to
document the env var while no code read it, in either copy — the knob a consumer was told to
export did nothing (#1597 review ledger A5-3 / E-1). The framework copy carries the identical
read, so vendor and upstream stay content-identical.

**The env var is a stub, NOT a resolution of the underlying mechanism choice.** The actual mechanism
(env var vs relative path vs config file) is **PARKED (P3/P5)** — see below. The stub is the
minimum to make the dispatch smoke (Task 7) runnable without guessing the parked decision.

**Other hardcoded paths NOT stubbed (honest gap, in-scope of P3):**
`src/ManualBackend.ts` uses `/tmp/runtime-bridge-<taskId>.md` and `/tmp/runtime-bridge-<taskId>.response.md`
for the manual-fallback path (used when `RUNTIME_BRIDGE_MODE=manual` or auto-fallback when
aif-handoff is unreachable). These are NOT stubbed — they remain hardcoded. They are per-task
(unique taskId) so cross-consumer contamination is not a practical concern (taskIds are UUIDs),
but they DO fall under P3's "vendor/framework path-resolution" park scope. Not extended here
because the plan §3.3 explicitly scopes the stub to the dedup path only.

## Parked forks (forward pointers)

Five forks are deliberately **not resolved** in this stage; the executor proceeded only on the
unambiguous minimum-for-dispatch slice. Each park will be cited into the PR body at handoff.

- **P1 — Runtime-bridge subset boundary** (kickoff §1.1). Vendor the dispatch closure vs vendor
  all 9 entrypoints + hook (full agent loop in the consumer). Spec A7 line 286 says «CLI
  entrypoints» (plural) without deciding the boundary. **RESOLVED PARTIALLY 2026-08-17** — the
  boundary is now stated rather than left open: _vendor what a shipped skill instructs the
  consumer to run_, per the PR #1432 `reviewer` precedent. That admits `harvest`, `answer`,
  `questions` (see «Agent-loop entrypoints» above). The S3/S4 continuation now also
  admits `await` for authoritative result read-back and bounded actionable observation,
  closing the remaining await omission. This does not admit every source entrypoint;
  future additions still require their own existing promise/scope evidence. Origin of the
  reopening: the 2026-08-17 shipped-path audit found `pipeline/SKILL.md` calling the
  `harvest.ts` egress **mandatory** after `status=done` while the file reached no consumer —
  a park with no consumer-facing consequence recorded.

- **P2 — Vendor/framework import-coupling** (kickoff §3 sub-fork a). Self-contained snapshot
  (frozen, this copy) vs shared-types import (drifts with framework). Current choice: snapshot.
- **P3 — Vendor/framework path-resolution** (kickoff §3 sub-fork b). Env vars vs hardcoded
  framework paths inside the vendored `.ts` code. Current stub: env-var override for the dedup
  path ONLY (`RUNTIME_BRIDGE_DEDUP_PATH`).
- **P4 — Vendor/framework update-mechanism** (kickoff §3 sub-fork c). Manual re-vendor vs sync
  script vs never-until-U9. No choice made — copy is frozen at S5 commit.
- **P5 — Dedup-log path mechanism** (kickoff §1.2). Env var vs relative path vs config file.
  Current stub: env var (`RUNTIME_BRIDGE_DEDUP_PATH`), but explicitly NOT a resolution.

Full park statements with fork options + evidence: PR body §«Parked forks» (authored at
pre-handoff QA, Task 8) + commit C2 message body.

## U9 falsifier (spec A7 line 288-289)

> «first foreign tester blocked by vendoring → raise bridge packaging priority»

If the dispatch smoke (plan Task 7) or any foreign tester reveals a blocker the vendor copy
cannot surmount (drift too fast, subset unworkable, missing-file churn), the spec's named
escape is to **UN-defer U9 — npm-package the bridge** instead of vendoring. Such a blocker
MUST be recorded with the U9 escalation explicitly proposed; do NOT park as a generic «blocked».

## How to run

```bash
# Consumer repo, after factory-profile install placed this at .claude/vendor/runtime-bridge/
export RUNTIME_BRIDGE_MODE=auto
export RUNTIME_BRIDGE_AIF_URL=http://localhost:3009
export RUNTIME_BRIDGE_AIF_PROJECT_ID=my-consumer-project
tsx .claude/vendor/runtime-bridge/src/cli/dispatch.ts path/to/kickoff.md
```

The `tsx` runtime is a peer requirement (consumer installs `tsx` separately; `package.json`
here declares it `peerDependencies` for documentation, not as an installable dep tree).

## Update mechanism — NOT DEFINED (parked, P4)

When the framework copy at `packages/runtime-bridge/src/` changes, this vendored copy does
**not** auto-track. Re-vendor is a manual `cp -r` from `src/` (preserving the idempotency.ts
stub). A sync script or npm-package replacement is parked — see P4 above.

## Framework typecheck isolation

`packages/runtime-bridge/tsconfig.json` excludes `vendor/` from the framework's `tsc --noEmit`
pass — vendor files are a COPY for consumers, not part of the framework build. The vendor
subset is type-checked independently when the consumer runs `tsx dispatch.ts` (runtime
type-safety via tsx's transpile-on-execute). Removing the `vendor` exclude re-introduces
framework typecheck errors (vendor has its own peer-deps — `@types/node`, etc. — that live
in the consumer's tree, not the framework's).
