#!/usr/bin/env bash
# install.sh — Deploy rules-as-tests-aif into the current project.
#
# Usage:
#   ./install.sh ts-server                      # default safe install
#   ./install.sh react-next --force             # overwrite existing files
#   ./install.sh react-next --dry-run           # preview without writing
#   ./install.sh react-next --dry-run --force   # preview overwrite plan
#   ./install.sh ts-server --full               # also auto-install dev-deps (no prompts; stack required)
#   ./setup -y ts-server                        # recommended one-shot path (wrapper: --full + companions)
#   ./install.sh ts-server --wire-ci            # also auto-wire missing CI gates via yq (opt-in, detect-first)
#   ./install.sh ts-server --with-aif-suite     # also ship the AIF operator suite (aif-handoff runtime required)
#   ./install.sh ts-server --all                # everything: --full + --with-aif-suite (operator machines)
#   ./install.sh python                         # Python toolchain lane (non-npm; ast-grep + ruff, no package.json — see INSTALL-FOR-AI.md)
#   ./install.sh ts-server --profile core       # rules + tests + guards + killer payload only (below the default)
#   ./install.sh ts-server --profile env        # DEFAULT: core + the operator contour (/arch, /orchestrator, /pipeline, /reviewer, night-mode/SDD)
#   ./install.sh ts-server --profile factory    # env + AIF operator suite (dispatcher/harvest/aif-doctor + runtime-bridge + GLM one-button)
#
# What it does:
#   1. Copies skills/ + the consumer-facing core skill set
#      .claude/skills/{template-audit,ai-doc,rule-research}/ → .claude/skills/ (always).
#      With --with-aif-suite, also ships the AIF operator suite
#      {dispatcher,aif-doctor,harvest,story,claude-glm-executor-handoff}/ (F7, owner GO 2026-07-10) —
#      those presuppose the aif-handoff operator runtime + `story`'s lang-pack (#934), so they
#      are opt-in, not default (see setup.d/10-skills.sh + --with-aif-suite below).
#      (all shipped from .claude/skills/ as single source of truth; ONLY self-reflection is
#       intentionally NOT shipped — repo-internal §1.7 self-review discipline per build-first-reuse-default.md §1.1 shipped-axis;
#       cross-refs to repo-internal paths get sed-transformed to GitHub blob URLs —
#       see UPSTREAM_BLOB_URL + transform_internal_refs() below;
#       per .claude/rules/dual-implementation-discipline.md §7 SSOT)
#   2. Copies agents/  → .claude/agents/ (consumer-facing set; orchestrator-worker-discipline +
#      reviewer-discipline are AIF-suite-gated — F7 agents arm; authoring-only probers never ship)
#   3. Copies factory templates → .ai-factory/  (templates: as-is, you fill in placeholders)
#   4. Copies packages/core/audit-self/ + packages/preset-*/audit-self/ → scripts/
#   5. Copies packages/core/templates/shared/ + packages/preset-*/templates/ → project root
#
# Safety: by default never overwrites existing files. Use --force to overwrite.
# Use --dry-run to preview the plan without touching disk.
# Use --full to also run the consumer's package manager to install the dev-deps the shipped
# hooks/scripts need (default is to ask [y/N], default No — a mutating step is opt-in).
# Use --wire-ci to also auto-wire any CI-orphan rule-enforcement gate (§6c) into your existing
# workflow via yq (used-if-present, never installed by us; default is the non-destructive WARN +
# paste-block — wiring edits your kept workflow in place, so it is opt-in). No effect in --dry-run.
# Use --with-aif-suite to also ship the AIF operator suite: the five skills (dispatcher,
# aif-doctor, harvest, story, claude-glm-executor-handoff) PLUS the two suite agents (orchestrator-worker-discipline,
# reviewer-discipline) and their aif-orchestrator-discipline skill-context. Those presuppose the
# aif-handoff operator runtime and story's lang-pack (#934); default installs only the
# consumer-facing core set. Opt-in + reversible (delete the six .claude/skills/ dirs, the two
# .claude/agents/ files and the skill-context dir to undo) — same posture as companions.manifest.
# Use --all as the operator shorthand for --full + --with-aif-suite («everything»).

set -euo pipefail

# §4d-4: use ${BASH_SOURCE[0]} not $0 — correct when sourced (lib-only mode).
PKG_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(pwd)"

# Source all safe-helpers from lib.sh (defines transform_internal_refs, copy_safe, etc.).
# lib.sh also sets UPSTREAM_BLOB_URL and the PRETTIERIGNORE_* constants.
# shellcheck source=setup.d/lib.sh
source "$PKG_ROOT/setup.d/lib.sh"

# Library-only mode: when INSTALL_SH_LIB_ONLY=1, source this file to expose
# all helpers (defined in setup.d/lib.sh, now in dispatcher scope) without running
# the install pipeline (which would `read -rp` interactively + write files). Used by
# tests/install-sh/*.test.sh. §4d-4: guard is AFTER sourcing lib.sh so ALL helpers
# (including copy_safe/mkdir_safe/chmod_safe) are exposed in lib-only mode.
if [ "${INSTALL_SH_LIB_ONLY:-}" = "1" ]; then
  return 0 2>/dev/null || true
fi

# ─── consumer-refresh-integrity R1 — flush the delivery baseline on EVERY exit path ───────────
# Ledger A1-2: setup.d/99-finalize.sh ends a deps-incomplete `--full` with `exit 1` (GH #974:
# an install that promised a toolchain and did not deliver one must not report green). That file
# is SOURCED, so its `exit` is install.sh's exit — and it fired BEFORE the explicit
# refresh_baseline_flush at the end of this script, so the R1 manifest was never written. With
# copy_safe skipping every already-present file on the next run, the manifest could then stay
# absent indefinitely and the issue-1481 divergence guard read «unknown» for every delivered
# path. The trap makes «record what we delivered» independent of how this process ends.
#
# Safe to pair with the explicit calls: refresh_baseline_flush clears its staging lists, so a
# second invocation is a no-op, and it never returns non-zero. An EXIT trap that does not call
# `exit` itself leaves the triggering status intact, so GH #974's rc=1 is preserved.
trap 'refresh_baseline_flush' EXIT

STACK=""
STACK_NAME=""  # W2 honest framework name; STACK stays in preset/generic space.
# P0.3 (ultrareview): distinguish an EXPLICIT positional stack (the user typed `./setup ts-server`)
# from a stack that was auto-detected or menu-picked. The multi-stack monorepo config placement
# (setup.d/40-configs.sh via _resolve_workspace_stacks) consults this to honor the explicit choice
# for signal-free workspaces — the observed pnpm-hoisting bug ignored the positional arg entirely.
# Set ONLY on the positional-arg branch below; the auto-detect + interactive-menu paths leave it "".
STACK_EXPLICIT=""
FORCE=""
DRY_RUN=""
FULL=""
WIRE_CI=""
REFRESH=""
# python-delivery-v0 S2: the getff Python toolchain lane. TOOLCHAIN="" = the default npm lane;
# TOOLCHAIN="python" routes to the pure-bash Python delivery (setup.d/45-python.sh) instead of the
# npm stack pipeline. Set by an explicit `install.sh python` positional (always wins — the
# auto-detect block below is gated on `[ -z "$TOOLCHAIN" ]`, so a non-empty TOOLCHAIN already IS the
# "explicit wins" signal; no separate _EXPLICIT flag needed) OR by auto-detect (pyproject.toml
# present + no package.json → OFFER; non-interactive declines). The npm flow is untouched when
# TOOLCHAIN stays "" (byte-identical baselines are the gate).
TOOLCHAIN=""
# F7 (owner GO 2026-07-10): the AIF operator suite (dispatcher aif-doctor harvest story
# claude-glm-executor-handoff) ships ONLY under this explicit opt-in. Those five presuppose the aif-handoff
# operator runtime and `story` crashes on landing until its lang-pack ships (#934) — a consumer
# without that runtime should not get them by default. Opt-in + reversible, same posture as the
# companions.manifest flow (.claude/rules/companion-install-principle.md; BFR §1.1 integrate-
# never-hard-depend). The consumer-facing core set (template-audit ai-doc rule-research) stays
# default. See setup.d/10-skills.sh for the split.
WITH_AIF_SUITE=""
# PROFILE_RAW holds the literal `--profile <value>` until the resolution block below normalises
# it to one of {core, env, factory} (case-insensitive). PROFILE is the resolved variable that
# setup.d layers read; set later. Empty PROFILE_RAW = no --profile flag passed (resolved to the
# TTY-menu / non-TTY-default path in the resolution block).
PROFILE_RAW=""
# while-loop (not `for arg in "$@"`) so value-taking flags like `--profile <name>` can consume
# their value via shift without snapshot-vs-positional skew. The `*)` no-op preserves
# forward-compat for unknown flags (today they're silently ignored; future flags can be added
# without rewriting the loop).
while [ "$#" -gt 0 ]; do
  arg="$1"
  case "$arg" in
    --dry-run)              DRY_RUN="--dry-run" ;;
    --force)                FORCE="--force" ;;
    --full)                 FULL="--full" ;;
    --wire-ci)              WIRE_CI="--wire-ci" ;;
    --refresh)              REFRESH="--refresh" ;;
    --with-aif-suite)       WITH_AIF_SUITE="--with-aif-suite" ;;
    # --global: allow machine-global companions under --full (critical-review S1-4) — read by
    # setup.d/engine.sh companion_step via GETFF_GLOBAL; ./setup exports it for --global / --all.
    --global)               export GETFF_GLOBAL=1 ;;
    # --profile <name> — install depth (kickoff §0 + design spec §4 A1, beta-delivery-ux S1).
    # Three values, monotonic depth: core (rules-only, no operator contour) → env (the default;
    # multi-model contour surface as placeholders, no AIF runtime) → factory (env + the AIF
    # operator suite + runtime-bridge wiring + GLM one-button placeholder). The flag LAYERS OVER
    # the existing flag machinery (kickoff §4 item 3: every flag that worked before still works).
    # Mutually-aware with --with-aif-suite: if both are passed and disagree → WARN + --profile
    # wins (explicit depth signal overrides the escape hatch). --all stays as the legacy alias
    # for `--full --with-aif-suite` AND additionally sets PROFILE=factory (factory = env + AIF
    # suite per §2.1 of the inventory, so the legacy alias maps cleanly to the deepest profile).
    # Case-insensitive: normalised to lower-case in the resolution block below.
    --profile)
      shift
      # Fail-loud if --profile is the last arg OR the next arg is itself a flag
      # (cold-QA MINOR 1 fix: previously `--profile --dry-run` consumed --dry-run
      # as the value and emitted a misleading "unknown value" error).
      if [ "$#" -eq 0 ] || [ "${1#-}" != "${1:-}" ]; then
        echo "❌ --profile requires a value (core|env|factory)" >&2
        exit 1
      fi
      PROFILE_RAW="$1"
      ;;
    --profile=*)            PROFILE_RAW="${arg#--profile=}" ;;
    # --all = everything: --full (dev-deps, no prompts) + the AIF operator suite. Operator
    # convenience alias (owner directive 2026-07-11); consumer default (-y/--full) stays curated.
    # Under --profile semantics (S1): --all additionally implies --profile factory, since
    # factory = env + AIF suite per inventory §2.1 (the AIF suite IS the factory-only payload).
    --all)                  FULL="--full"; WITH_AIF_SUITE="--with-aif-suite"; export GETFF_GLOBAL=1 ;;
    ts-server|react-next|react-spa|react-native)   STACK="$arg"; STACK_NAME="$arg"; STACK_EXPLICIT="1" ;;
    # generic = no stack getff knows (P2 G1, operator log entry 26 point 2): the same layer loop
    # with every npm-bound layer gated off, each named in NOT wired. Also what an undetectable
    # stack lands on under --full / --dry-run, instead of exiting.
    generic)                STACK="generic"; STACK_NAME="generic"; STACK_EXPLICIT="1" ;;
    astro|svelte-kit|svelte) STACK="generic"; STACK_NAME="$arg"; STACK_EXPLICIT="1" ;;
    # python = a TOOLCHAIN lane, not a fifth npm stack. Explicit positional → always wins over
    # auto-detect (python-delivery-v0 S2 §1). Routed to do_python_lane below, before the npm
    # package.json precondition + stack pick, then early-exits (never touches the npm layer loop).
    python)                 TOOLCHAIN="python" ;;
    # cargo = the Rust TOOLCHAIN lane (ecosystem-wiring W4), same shape as python: explicit
    # positional wins over auto-detect, routed to do_cargo_lane below, early-exits.
    cargo)                  TOOLCHAIN="cargo" ;;
    # go = the Go TOOLCHAIN lane (adapter-jig J3), same shape as python/cargo: explicit
    # positional wins over auto-detect, routed to do_go_lane below, early-exits.
    go)                     TOOLCHAIN="go" ;;
    # An unknown FLAG stays a no-op (forward-compat). An unknown POSITIONAL is a misspelt stack:
    # before `generic` it fell through to auto-detect and exited there; now auto-detect would
    # land a typo on `generic`, so a wrong name is an error, not a stack.
    -*|"")                  ;;
    *)                      echo "❌ Unknown stack: $arg (use ts-server, react-next, react-spa, react-native, generic, astro, svelte-kit, svelte, python, cargo, or go)"; exit 1 ;;
  esac
  shift
done
SKIPPED=()
# critical-review wave 1: framework pieces deliberately NOT wired because the consumer already owns
# that surface (their own core.hooksPath, their own lint config under another name). Each entry is
# one line: what was left alone and why — never a manual step (operator directive 2026-09-28, Q4.7).
# Printed by 99-finalize.
NOT_WIRED=()
# Q4.7: consumer-owned files getff added its block to (by insertions, original kept in
# .ai-factory/before-getff/), project-relative. Filled + printed by 99-finalize.
GETFF_ADDED_TO=()

# Refuse to install into the package itself
if [ "$PKG_ROOT" = "$PROJECT_ROOT" ]; then
  echo "❌ Refusing to install into the package directory itself."
  echo "   cd to your target project and run: ${PKG_ROOT}/install.sh"
  exit 1
fi

# ─── Pre-install: verify shipped artefacts carry Authoritative-for headers ──
# Author-side fail-loud check (Wave 3 of §13.21 closure, see
# docs/meta-factory/research-patches/2026-05-09-§13.21-l3-revision.md).
# Mirrors the canonical list at
# packages/core/principles/09-doc-authority-hierarchy.test.ts
# (REQUIRED_HEADER_DOCS Wave 2 + Wave 5.1 + memory-codification-auditor + orchestrator-worker-discipline — 18 shipped surfaces).
# Runs in --dry-run too, so preview also catches drift between PR-side
# (principle 09 CI) and release-time copy. Positioned before package.json
# check + stack picker so framework-author drift fails fastest, before any
# interactive prompt.
# SHIPPED_DOCS is the SINGLE SOURCE OF TRUTH for both the header-verify loop (below) AND the
# §3 skill-context copy step (which derives its skill-context entries from this very array —
# see the `*/skill-context/*/SKILL.md` case there). Adding a skill-context doc here wires it
# into verify AND deploy in one edit → the two lists cannot drift (FQA S1-A P2: aif-orchestrator-
# discipline was header-verified but absent from the hand-maintained copy step, so consumers
# landed 2/3). Keep all three skill-context entries listed explicitly (static-parseable by
# principle 09's SHIPPED_DOCS↔REQUIRED_HEADER_DOCS check).
SHIPPED_DOCS=(
  "packages/core/templates/shared/AGENTS.md.template"
  "packages/core/templates/shared/CLAUDE.md.template"
  "packages/core/templates/shared/DESCRIPTION.template.md"
  "packages/core/templates/shared/ARCHITECTURE.ts-server.md"
  "packages/core/templates/shared/integration-rules.md"
  "packages/core/templates/shared/tier-home.md"
  "packages/core/templates/shared/AI-USAGE-GUIDE.md"
  "packages/preset-next-15-canonical/RULES.md"
  "packages/preset-next-15-canonical/RULES.react-next.md"
  "packages/preset-next-15-canonical/templates/ARCHITECTURE.react-next.md"
  "packages/preset-react-spa/RULES.md"
  "packages/preset-react-spa/RULES.react-spa.md"
  "packages/preset-react-spa/templates/ARCHITECTURE.react-spa.md"
  "packages/preset-react-native/RULES.md"
  "packages/preset-react-native/RULES.react-native.md"
  "packages/preset-react-native/templates/ARCHITECTURE.react-native.md"
  "packages/core/templates/shared/skill-context/aif-review/SKILL.md"
  "packages/core/templates/shared/skill-context/aif-rules-check/SKILL.md"
  "packages/core/templates/shared/skill-context/aif-orchestrator-discipline/SKILL.md"
  "agents/review-sidecar.md"
  "agents/living-docs-auditor.md"
  "agents/compliance-verifier.md"
  "agents/memory-codification-auditor.md"
  "agents/orchestrator-worker-discipline.md"
  "agents/aif-init.md"
  "agents/rule-researcher.md"
  "agents/capability-reuse-auditor.md"
  "agents/rule-test-author.md"
  "skills/tool-bootstrapping/SKILL.md"
  "skills/tool-bootstrapping/references/decision-format.md"
)
echo "▶ Verifying shipped artefacts carry Authoritative-for headers"
verify_fail=0
for rel in "${SHIPPED_DOCS[@]}"; do
  abs="$PKG_ROOT/$rel"
  if [ ! -f "$abs" ]; then
    echo "  ❌ FAIL: $rel missing from package (expected at $abs)" >&2
    verify_fail=1
    continue
  fi
  if ! grep -qE '^> \*\*Authoritative for:\*\*' "$abs"; then
    echo "  ❌ FAIL: $rel missing Authoritative-for header (see .claude/rules/doc-authority-hierarchy.md §3)" >&2
    verify_fail=1
  fi
done
if [ "$verify_fail" -ne 0 ]; then
  echo "" >&2
  echo "Aborting install: shipped artefacts failed Authoritative-for header verification." >&2
  echo "This is a framework-author bug; principle 09 CI should also be red." >&2
  exit 1
fi
echo "  ✓ all ${#SHIPPED_DOCS[@]} shipped artefacts carry valid headers"

# ─── getff toolchain lanes (python / cargo / go) — table-driven (ledger 1597 S-3) ────────────
# A NON-npm entry per toolchain lane: delivers the pre-rendered lint bundle (setup.d/45-python.sh /
# 46-cargo.sh / 47-go.sh) into a consumer project, then proves it fires. Each lane runs the pure-bash
# delivery under the env-var contract GETFF_TOOLCHAIN=<lane> and EXITS — it never enters the npm
# package.json precondition, stack pick, or the setup.d layer loop, so no npm-assuming step fires on
# these lanes.
#
# LANE TABLE. Every per-lane difference is a COLUMN, so the lane bodies and the detection walk
# cannot drift (ledger S-3: the routing was copy-pasted three times, differing only in marker log,
# owned file, manifest and prompt; precedence was implicit in block order plus an undocumented
# asymmetric guard on the go block). Columns (|:|-delimited, no field contains a |):
#   1  lane          — the GETFF_TOOLCHAIN value + the `install.sh <lane>` positional.
#   2  display       — the human name in the banner/prompt lines.
#   3  detect file   — the consumer manifest whose presence (+ no package.json + exclusions clear)
#                      triggers the fresh-install OFFER.
#   4  exclude files — SPACE-separated OTHER lanes' detect files; the OFFER fires only when NONE is
#                      present (the mutual-exclusion set a fourth lane previously had to re-derive
#                      by hand — now it is a column edit).
# The install-log MARKER filename and the lane-exclusive fallback artefact live in lib.sh
# getff_lane_installed (the SSOT this walk consults), NOT here — one list, not two.
# Lane ORDER is the DETECTION PRECEDENCE, made explicit: python → cargo → go. Later lanes are
# consulted after earlier lanes; bare refresh collects all installed markers, while fresh
# offers retain precedence (fresh-install offers — and an actively-DECLINED offer unmasks the lanes after it: _lane_detect
# returns 2 and the walker drops that lane's detect file from the remaining lanes' exclusion sets;
# the full rule + the ledger instance it fixes are documented at _lane_detect below). An explicit
# `install.sh <lane>` positional always wins over every auto-detect arm (TOOLCHAIN is set in arg
# parsing; the walk below is gated on -z "$TOOLCHAIN").
LANE_TABLE='python|Python|pyproject.toml|
cargo|Rust/cargo|Cargo.toml|pyproject.toml
go|Go|go.mod|pyproject.toml Cargo.toml'

# _lane_source_layer <lane> — source the setup.d delivery layer for <lane> (its activation guard
# runs deliver_<lane>_toolchain) and return 1 when the layer file is missing, so the caller can
# fail loudly instead of half-running a lane with no delivery code.
_lane_source_layer() {
  local num
  case "$1" in
    python) num="45-python" ;;
    cargo)  num="46-cargo" ;;
    go)     num="47-go" ;;
    *)      echo "  ✗ getff: unknown toolchain lane '$1'" >&2; return 1 ;;
  esac
  local layer="$PKG_ROOT/setup.d/$num.sh"
  if [ ! -f "$layer" ]; then
    echo "  ✗ getff: no delivery layer at $layer (lane '$1')" >&2
    return 1
  fi
  # shellcheck source=/dev/null
  source "$layer"
}

# do_toolchain_lane <lane> <display> — the SHARED lane body (S-3): export the env-var contract,
# banner, source the delivery layer (its activation guard runs deliver_<lane>_toolchain, reusing
# copy_safe/refresh_safe from lib.sh already in scope), firing self-check (the layer DEFINES
# _<lane>_firing_self_check without auto-running it — calling it here makes the firing proof an
# install-flow concern, parity with 99-finalize.sh's capstone self-verify), then the
# consumer-refresh-integrity R1 baseline flush (fail-open; setup.d/lib.sh). The lane entrypoints
# below stay as named callers: the seams are load-bearing (cargo-entry-lane.test.sh arm (16)
# greps the do_cargo_lane completion line; python-rules-lock.test.sh cites do_python_lane).
do_toolchain_lane() {
  local lane="$1" display="$2"
  export GETFF_TOOLCHAIN="$lane"
  [ -n "$REFRESH" ] && export GETFF_TOOLCHAIN_REFRESH=1
  if [ -n "$REFRESH" ]; then
    echo "▶ Refreshing getff ${display} toolchain artefacts in $PROJECT_ROOT"
  else
    echo "▶ Installing getff ${display} toolchain into $PROJECT_ROOT"
  fi
  # NOT `_lane_source_layer … || return 1`: a function call in a `||` list runs with set -e
  # SUPPRESSED through its whole call chain, which would silently swallow a mid-delivery
  # failure the pre-S-3 shape let abort the install. Called plainly (like the pre-S-3
  # `source` statements were), a real failure in the layer still fails the lane loudly; the
  # missing-layer arm inside _lane_source_layer returns 1 with its own ✗ line first.
  _lane_source_layer "$lane"
  if [ "$DRY_RUN" != "--dry-run" ]; then
    case "$lane" in
      python) _py_firing_self_check ;;
      cargo)  _cargo_firing_self_check ;;
      go)     _go_firing_self_check ;;
    esac
  else
    echo "  [dry-run] would run the getff firing self-check (plant a violation in an OS temp dir → assert the delivered config fires RED)"
  fi
  # HO-3 (one-button w2 docs hand-over): the shared curated agent surface — passport with its
  # marked region, rule-research skills/agents, hooks, .mcp.json, AGENTS.md, the docs gate. Same
  # slot the python lane's own body delivers it (after the firing self-check, before the closers).
  _lane_deliver_agent_surface "$lane"
  # The lane exits before 99-finalize, so it writes its own (empty) project-checks record (P2 C7).
  # Bare multi-layer refresh preserves the project's already armed checks.
  if [ -z "${_REFRESH_LANES_PRESENT:-}" ] \
     || ! grep -qxF '<!-- aif:project-checks:begin -->' "$PROJECT_ROOT/.ai-factory/tool-decisions.md" 2>/dev/null; then
    record_lane_checks "$lane"
  fi
  # consumer-refresh-integrity R1: persist the delivery baseline (fail-open; setup.d/lib.sh).
  install_portable_bindings
  refresh_baseline_flush
  # The lane exits before 99-finalize, so it prints its own NOT-wired summary (Q4.7).
  print_not_wired
}

# The python lane keeps its own body: its flow carries two python-specific steps the other lanes do
# not have — the rules-lock emit (_py_write_rules_lock, a .getff/-namespace variant with a
# content-aware idempotent skip) and the curated agent-surface delivery (D8 /
# getff-any-stack-trace S2: skills / agents / hooks / .mcp.json / AGENTS.md / .ai-factory/, the
# subset of the npm setup.d layer loop install.sh's early exit would otherwise strand) — each with
# its own dry-run gate. Folding those into column data would strain the table (effort-worthiness
# §1 test 2: a mechanism without a second consumer is theatre).
do_python_lane() {
  export GETFF_TOOLCHAIN=python
  [ -n "$REFRESH" ] && export GETFF_TOOLCHAIN_REFRESH=1
  if [ -n "$REFRESH" ]; then
    echo "▶ Refreshing getff Python toolchain artefacts in $PROJECT_ROOT"
  else
    echo "▶ Installing getff Python toolchain into $PROJECT_ROOT"
  fi
  # Source the delivery layer: its activation guard (GETFF_TOOLCHAIN=python) runs
  # deliver_python_toolchain, reusing copy_safe/refresh_safe from lib.sh (already in scope). The layer
  # also DEFINES _py_firing_self_check (helper) without auto-running it — we call it below so the
  # firing proof is an install-flow concern (parity with 99-finalize.sh's capstone self-verify).
  # shellcheck source=setup.d/45-python.sh
  source "$PKG_ROOT/setup.d/45-python.sh"
  # Emit the python rules-lock variant (machine-reproducibility record of the DELIVERED rule set —
  # ledger 2 the rule-tests skill reads: emittedAt/sourceFingerprint). Rides the .getff/ namespace the
  # seam already owns (NO new delivery channel). Skipped under --dry-run (nothing was written to lock).
  if [ "$DRY_RUN" != "--dry-run" ]; then
    _py_write_rules_lock
  fi
  # Post-install firing self-check: always-run with graceful degrade (matches the 99-finalize.sh
  # capstone UX — no separate opt-in flag; an absent tool degrades loudly, never silently green).
  # Skipped only under --dry-run (nothing was written to fire against).
  if [ "$DRY_RUN" != "--dry-run" ]; then
    _py_firing_self_check
  else
    echo "  [dry-run] would run the getff firing self-check (plant a violation in an OS temp dir → assert ast-grep + ruff fire RED)"
  fi
  # D8 / getff-any-stack-trace S2: deliver the curated agent surface (skills / agents / hooks /
  # .mcp.json / AGENTS.md / .ai-factory/) the npm-lane setup.d layer loop would have delivered.
  # install.sh EXITS at this point (exit 0 below) BEFORE the layer loop, so the python lane would
  # otherwise ship rules without a runnable agent — the one-beat loop S3 depends on has nothing to
  # run against. _py_deliver_agent_surface (defined in setup.d/45-python.sh, sourced above)
  # replicates the curated subset of the layer list — see its docstring for the per-layer mapping.
  _py_deliver_agent_surface
  # The lane exits before 99-finalize, so it writes its own project-checks record (P2, one-button):
  # each check the delivered pre-push hook runs is probed once on the tree as it stands — green
  # arms, red records its reason, an absent tool records a structural «not wired:» (_py_record_
  # project_checks, setup.d/45-python.sh; also delivers scripts/run-armed.sh, the record's reader).
  # Bare multi-layer refresh preserves the project's already armed checks.
  if [ -z "${_REFRESH_LANES_PRESENT:-}" ] \
     || ! grep -qxF '<!-- aif:project-checks:begin -->' "$PROJECT_ROOT/.ai-factory/tool-decisions.md" 2>/dev/null; then
    _py_record_project_checks
  fi
  # consumer-refresh-integrity R1: persist the delivery baseline now that every lane delivery
  # (and its post-copy mutations) has run. Fail-open — never fails the lane (setup.d/lib.sh).
  install_portable_bindings
  refresh_baseline_flush
  # The lane exits before 99-finalize, so it prints its own NOT-wired summary (Q4.7).
  print_not_wired
  echo ""
  if [ "${PROFILE:-core}" = "factory" ]; then
    echo "  Python profile: factory (curated)"
    echo "  Skills: getff, tool-bootstrapping, rule-research, rule-tests"
    echo "  Agents: rule-researcher, rule-test-author"
    echo "  /intent and /arch are unavailable in the Python lane."
    echo "  For those workflows, use a separate planning directory (not the Python project):"
    printf '    cd /path/to/separate-planning-directory && bash %q generic --profile factory\n' "$PKG_ROOT/install.sh"
    echo ""
  fi
  echo "✅ getff Python toolchain + agent surface ${REFRESH:+re-}delivery complete."
}

do_cargo_lane() {
  # Plain call, no `|| return 1`: a `||` list suppresses set -e through the callee's whole
  # chain, which would swallow a mid-delivery failure (see do_toolchain_lane's note on
  # _lane_source_layer). A real failure propagates and aborts the lane loudly, as pre-S-3.
  do_toolchain_lane cargo "Rust/cargo"
  echo ""
  echo "✅ getff Rust/cargo toolchain ${REFRESH:+re-}delivery complete."
}

do_go_lane() {
  # Plain call, no `|| return 1` — same set -e-suppression reasoning as do_cargo_lane above.
  do_toolchain_lane go "Go"
  echo ""
  echo "✅ getff Go toolchain ${REFRESH:+re-}delivery complete."
}

# ─── Toolchain-lane detection (LANE_TABLE walk; before the npm package.json precondition) ────
# For each lane in LANE_TABLE order (= the documented precedence python → cargo → go):
#   (a) explicit `install.sh <lane>` positional → TOOLCHAIN already "<lane>" (always wins; the
#       walk is gated on -z "$TOOLCHAIN").
#   (b) bare --refresh collects EVERY installed lane, then refreshes each in isolation and
#       the installed npm/generic payload once. Explicit stack/toolchain arguments stay scoped
#       (S2 round 1). Presence is captured before any lane writes shared agent/doc files.
#   (c) fresh auto-detect: <detect file> present + NO package.json + NONE of the exclusion set →
#       OFFER. Interactive prompt defaults No; the non-interactive (-y/--full) and --dry-run paths
#       DECLINE (npm lane) — the explicit `<lane>` positional is the non-interactive opt-in
#       (kickoff §1 detect order).
# A DECLINED offer does NOT claim TOOLCHAIN, and — the S-3 precedence fix, the ONE documented
# behaviour change in this refactor — it no longer MASKS the later lanes either: _lane_detect
# returns 2 on an actively-declined offer, and the walker then drops that lane's detect file from
# every remaining lane's exclusion set. On a polyglot consumer (Cargo.toml + go.mod, no
# package.json) where the cargo offer is declined, the go offer now fires. Pre-S-3 the go block's
# Cargo.toml exclusion hard-skipped it, so go was NEVER offered after a declined cargo — the
# exclusion-set asymmetry the ledger verifier corrected (with Cargo.toml+go.mod cargo IS prompted;
# the defect was the missing go offer after that prompt is declined).
# The rule is UNIFORM, not a cargo→go special case: ANY actively-declined offer unmasks every
# later lane whose only blocker was the declined lane's detect file. The pyproject→cargo
# application: a pyproject.toml+Cargo.toml consumer whose python offer is declined now gets the
# cargo offer too (pre-S-3 the pyproject exclusion in the cargo block masked it) — pinned by
# go-entry-lane.test.sh arm 11e, with the across-two-declines accumulation pinned by 11f. One
# rule, one code path; the ledger instance (cargo declined → go offered) is one application.
# The exclusion column still
# guards the never-prompted case (a pyproject+go.mod consumer sees ONLY the python offer; the go
# offer fires just if python is declined), and a declined-everything consumer falls through to the
# npm lane exactly as before.
# EOF-safe read (review fix, S2 round 1): a bare `read` returns non-zero at EOF (non-tty
# invocation with a closed stdin, e.g. this script run without -y in CI or a scripted harness) —
# under `set -euo pipefail` that used to abort the whole script right here with a message-less
# `exit 1`, instead of falling through to the documented "decline → npm lane → clean
# no-package.json abort" behaviour. `|| _lane_ans=""` makes the read EOF-safe: a closed stdin is
# treated as an empty (declining) answer, same as an explicit empty Enter-press.
# Return codes: 0 = TOOLCHAIN claimed; 1 = not this lane (nothing offered); 2 = OFFERED and
# actively declined (the walker unmasks the later lanes).
_lane_detect() {
  local lane="$1" display="$2" detect="$3" excludes="$4" exf prompt
  # (b) Collect all prior installs; no first-marker exit on a polyglot refresh.
  if [ -n "$REFRESH" ] && [ -z "$STACK_EXPLICIT" ] && getff_lane_installed "$lane"; then
    _REFRESH_LANES+=("$lane")
    _REFRESH_LANES_PRESENT=1
    return 1
  fi
  # (c) fresh auto-detect OFFER. Skipped under --refresh: an offer on a refresh pass would
  # re-prompt a consumer who already declined; marker arm (b) above is the refresh router.
  [ -n "$REFRESH" ] && return 1
  [ -f "$PROJECT_ROOT/package.json" ] && return 1
  [ -f "$PROJECT_ROOT/$detect" ] || return 1
  for exf in $excludes; do
    # _LANE_DECLINED holds the detect files of lanes whose offer was already declined this run
    # (space-delimited). A declined lane's manifest no longer masks this one — the consumer has
    # already said "not cargo"; a live Cargo.toml must not silently answer "then not go either".
    case " ${_LANE_DECLINED:-} " in
      *" $exf "*) continue ;;
    esac
    [ -f "$PROJECT_ROOT/$exf" ] && return 1
  done
  if [ -n "$FULL" ] || [ "$DRY_RUN" = "--dry-run" ]; then
    # K5 (P2, advisor verdict 2026-09-29): non-interactive / dry-run CLAIMS the detected lane. It used
    # to decline, which left a pyproject/Cargo/go.mod project with no package.json at the npm
    # lane's «No package.json» exit — the one pre-launch question was already the consent. The
    # lanes are alpha; the line says so.
    echo "▶ Detected $detect (no package.json) — claiming the getff ${display} toolchain lane (alpha)."
    TOOLCHAIN="$lane"
    return 0
  fi
  # Banner + the OFFER's per-lane "(…)" fragment. The fragments name the delivered surface (prompt
  # text, not routing facts), so they live in this case rather than as more table columns.
  case "$lane" in
    python)
      prompt="ast-grep + ruff rules"
      echo "▶ Detected a Python project (pyproject.toml present, no package.json)."
      ;;
    cargo)
      prompt="clippy bans + cargo-deny"
      echo "▶ Detected a Rust project (Cargo.toml present, no package.json)."
      ;;
    go)
      prompt="golangci-lint forbidigo bans"
      # Post-S-3 this banner can fire with pyproject.toml/Cargo.toml ON DISK (their offers were
      # shown and declined, unmasking this one), so the only still-invariant exclusion is
      # package.json — the walk is hard-gated on it at _lane_detect's (c) arm. The text names
      # THAT fact: a banner must stay true on every path that can print it.
      echo "▶ Detected a Go project (go.mod present, no package.json)."
      ;;
  esac
  read -rp "  Install the getff ${display} toolchain lane (${prompt})? [y/N]: " _lane_ans || _lane_ans=""
  case "$_lane_ans" in
    [yY]|[yY][eE][sS]) TOOLCHAIN="$lane"; return 0 ;;
  esac
  # ACCUMULATE, never reset: the set must keep EVERY earlier decline's detect file, or a third
  # lane stays masked by the FIRST lane's on-disk manifest once a second offer is declined
  # (triple-manifest n,n,y — pinned by go-entry-lane.test.sh arm 11f).
  _LANE_DECLINED="${_LANE_DECLINED:-} $detect"
  return 2
}

_REFRESH_LANES=()
_REFRESH_LANES_PRESENT=""
# These payloads are installed by the npm/generic layer, never by a toolchain lane.
# A package.json or RULES.md alone proves no prior npm install (Python also ships RULES.md).
_REFRESH_FRAMEWORK=""
for _rf in scripts/audit-ai-docs.sh packages/core/hooks/pre-push.bundle.mjs eslint-rules-local/index.mjs \
  .ai-factory/ARCHITECTURE.ts-server.md .ai-factory/ARCHITECTURE.react-next.md \
  .ai-factory/ARCHITECTURE.react-spa.md .ai-factory/ARCHITECTURE.react-native.md; do
  [ ! -f "$PROJECT_ROOT/$_rf" ] || _REFRESH_FRAMEWORK=1
done
if [ -z "$TOOLCHAIN" ]; then
  # _lane_detect is called in a CONDITION (not as a statement): its "not this lane" return-1 and
  # its "offered + declined" return-2 are both non-zero and must not trip install.sh's
  # `set -euo pipefail` — the pre-S-3 blocks held every one of these tests inside `if` conditions
  # for exactly this reason, and a bare call here would abort the script message-less on the
  # first non-matching lane (the S2-round-1 EOF-read defect class). rc=0 (TOOLCHAIN claimed)
  # ends the walk; rc=2 (declined) records the detect file in _LANE_DECLINED and the walk
  # CONTINUES with the later lanes unmasked (see _lane_detect).
  # LANE_TABLE above is the ONLY copy of the rows (S-3: one table, not a table plus a restated
  # list — the draft's inline row literals were a fresh two-lists drift of the class S-3
  # removes). This walk consumes it in TWO passes. Pass 1 builds the _lt_rows array from
  # $LANE_TABLE with a heredoc-fed `while read` — that IS the stdin-hazard shape described
  # below, but this loop's body is an array append and touches no stdin, so there is no offer
  # here to mis-feed. Pass 2 is a `for` over the array, NOT a heredoc-fed `while read`: the
  # OFFER's `read -rp` inside _lane_detect must see the CONSUMER's stdin (terminal / piped y-n
  # answers / closed EOF), and a heredoc-fed walk would redirect stdin to the table text — the
  # first offer would silently consume the remaining LANE_TABLE rows as its answer and every
  # later lane would see EOF (the exact silent-reroute class this walk exists to prevent).
  _lt_rows=()
  while IFS= read -r _lt_spec; do
    _lt_rows+=("$_lt_spec")
  done <<EOF
$LANE_TABLE
EOF
  for _lt_spec in "${_lt_rows[@]}"; do  # bash32-safe: a heredoc yields >= 1 line, so >= 1 row
    IFS='|' read -r _lt_lane _lt_display _lt_detect _lt_excludes <<SPEC
$_lt_spec
SPEC
    if _lane_detect "$_lt_lane" "$_lt_display" "$_lt_detect" "$_lt_excludes"; then
      break
    fi
  done
fi

# ─── Why this block sits ABOVE the lane dispatch ─────────────────────────────
# The python / cargo / go lanes dispatch-and-exit a few lines below. While this block
# sat under them, every `--profile` on those lanes was a silent no-op: `--profile bogus`
# exited 0 instead of failing loud, and `--profile factory` shipped none of the factory-
# gated payload the same flag ships on the npm lane (setup.d/45-python.sh reads PROFILE
# through the same `${PROFILE:-core}` contract as setup.d/20-agents.sh:39). Resolving the
# depth before the dispatch is what makes the flag mean the same thing on every lane.
#
# The TTY MENU, however, stays npm-only — see its own guard below. A non-npm lane reached
# this point either by an explicit positional (`install.sh python`, which sets TOOLCHAIN
# but NOT STACK_EXPLICIT) or by the lane-detect offer just above, and both paths already
# spent the consumer's stdin; inserting a second `read -rp` in front of them is the exact
# answer-eating hazard the menu guard documents for the §8 dev-deps prompts. Those lanes
# take the non-interactive default instead, the same one agents and CI get on npm.
# ─── Profile resolution (beta-delivery-ux S1, design spec §4 A1) ──────────────
# Resolve the install depth: core (default) | env (core + multi-model contour
# placeholders, no AIF runtime) | factory (env + AIF operator suite + runtime-bridge
# + GLM one-button placeholder). The flag is the agent/CI surface; the TTY menu is
# the human surface; non-TTY defaults to env (core for --refresh). The variable exported here (PROFILE)
# is read by setup.d/10-skills.sh (F7 split is now profile-driven) and by setup.d/
# companions.manifest (@profile: factory comment marker for the aif-handoff row).
#
# Mutual-awareness with --with-aif-suite: factory-depth installs the AIF suite, so
# `--with-aif-suite` is the explicit escape that selects factory-equivalent skill
# scope. If both are passed and they disagree → WARN + --profile wins (explicit
# depth signal overrides the escape hatch). `--all` is the legacy alias for
# `--full --with-aif-suite`; we additionally derive PROFILE=factory from it for
# downstream consistency (factory = env + AIF suite per inventory §2.1).
#
# The flag LAYERS OVER the existing flag machinery: every flag that worked before
# still works (kickoff §4 item 3). Profiles are an additive surface, not a
# replacement for --with-aif-suite / --all.
PROFILE=""
# Normalise --profile value to lower-case + validate against the allowed set.
if [ -n "$PROFILE_RAW" ]; then
  # to-lower via tr; pure-bash ${var,,} would also work but tr is portable across
  # the bash 3.2 (macOS default) / bash 4+ split that has bitten this script before.
  PROFILE="$(printf '%s' "$PROFILE_RAW" | tr '[:upper:]' '[:lower:]')"
  case "$PROFILE" in
    core|env|factory) ;;
    *)
      echo "❌ --profile: unknown value '$PROFILE_RAW' (allowed: core | env | factory)" >&2
      exit 1
      ;;
  esac
fi
# If --with-aif-suite was passed without an explicit --profile, derive factory (the
# AIF suite IS the factory-only payload per inventory §2.1 — the escape hatch selects
# the deeper profile). If both were passed and disagree, WARN + --profile wins.
if [ -n "$WITH_AIF_SUITE" ] && [ -z "$PROFILE" ]; then
  PROFILE="factory"
elif [ -n "$WITH_AIF_SUITE" ] && [ "$PROFILE" != "factory" ]; then
  echo "⚠  --with-aif-suite is factory-depth, but --profile $PROFILE was also passed." >&2
  echo "   --profile wins (explicit depth signal); --with-aif-suite is ignored for depth routing." >&2
  echo "   (The AIF suite will still be installed only if your profile is factory.)" >&2
fi
# No --profile flag at all → TTY menu (interactive human) or non-TTY default.
# The TTY menu is the HUMAN surface. The non-interactive contract used everywhere
# else in this script (--full/-y at install.sh:699 take `generic` instead of showing
# the stack menu; --full/--dry-run at :520 claim the detected python/cargo/go
# lane without a prompt) MUST also skip this menu. Otherwise `bash /tmp/getff/setup
# -y <stack>` attached to a terminal — the exact invocation the INSTALL-FOR-AI.md
# prompt tells an AI to run (its `setup -y <detected-stack>` line) — hangs on
# `read -rp` here, regressing kickoff §4 item 3 (existing flag back-compat) and
# breaking the INSTALL-FOR-AI.md profiles note "Every flag that worked before
# still works". The flag
# LAYERS OVER the menu; it does not replace it.
#
# Round-3 gate (rework MAJOR): the menu MUST also skip when a positional stack
# arg was supplied (STACK_EXPLICIT=1). Per the reviewer's binding constraint
# («existing interactive prompt order must keep working»), the §8 dev-deps
# prompt in setup.d/70-deps.sh is the existing interactive flow for
# `install.sh <stack>`; inserting the profile menu in front of it intercepts the
# first positional answer meant for §8 (e.g. 'n') and exits 1 at the `*)` branch
# below. tests/install-sh/install-no-tsx-step.test.sh Arm D feeds `n` under a
# real pty — when the menu ate `n` it exited 1 (16/3 red, when the arm lived in
# the since-retired gh-636-ensure-tsx-root test). A positional stack signals the user is already on the existing flow;
# depth selection via `--profile <name>` still works as a flag in that case.
# The menu only fires for the no-stack-arg path (`./install.sh` bare at a TTY). REFRESH also skips it: a refresh keeps the depth already on disk (the arm below) — letting the Enter default answer the menu would deepen a deliberate `core` install to `env` (ultra review of #1597, re-verified live 2026-10-05); `--refresh --profile env` is the explicit way up.
if [ -z "$PROFILE" ]; then
  if [ -t 0 ] && [ -z "$DRY_RUN" ] && [ -z "$FULL" ] && [ -z "$STACK_EXPLICIT" ] && [ -z "$TOOLCHAIN" ] && [ -z "$REFRESH" ]; then
    echo "What install depth do you want?"
    echo "  1) core    — rules + tests + guard hooks + killer payload only. No operator contour, no AIF runtime."
    echo "  2) env     — core + the operator working contour (/arch, /orchestrator, /pipeline, /reviewer, night-mode/SDD, tier criteria); no AIF runtime. THE DEFAULT."
    echo "  3) factory — env + the AIF operator suite (dispatcher/harvest/aif-doctor + runtime-bridge + GLM one-button placeholder) — full aif-handoff runtime stack."
    read -rp "Choose [1/2/3] (default 2): " _profile_ans || _profile_ans=""
    case "$_profile_ans" in
      1) PROFILE="core" ;;
      3) PROFILE="factory" ;;
      "") PROFILE="env" ;;
      2) PROFILE="env" ;;
      *) echo "❌ Invalid choice (use 1, 2, or 3)"; exit 1 ;;
    esac
  else
    # Non-TTY (piped stdin, --dry-run, or closed stdin) OR non-interactive flag
    # (-y/--full): take the same default the menu offers, with a one-line notice.
    # Never blocks; CI / agents / `./install.sh < /dev/null` / `./setup -y` always
    # proceed. `factory` stays an explicit opt-in (--profile factory) because it
    # presupposes the aif-handoff runtime; `core` is the explicit way down.
    #
    # --refresh is the ONE exception and keeps `core`. Refresh is not an install:
    # the env/factory arms of do_refresh carry a presence clause, so with PROFILE=core
    # a refresh updates whatever tiers are already on disk and creates none. Defaulting
    # a refresh to `env` would silently deepen a consumer who deliberately chose core —
    # exactly what install.sh:1037 already forbids for the factory arm. A consumer who
    # wants the new default on an existing install asks for it: `--refresh --profile env`.
    if [ -n "$REFRESH" ]; then
      PROFILE="core"
      echo "[profile] core (refresh keeps the depth already on disk; --profile env deepens it)"
    else
      PROFILE="env"
      echo "[profile] env (non-interactive default; --profile core for rules-only, --profile factory for the AIF suite)"
    fi
  fi
fi
export PROFILE
echo "[profile] $PROFILE"

# Bare refresh runs prior lanes only. A subshell keeps exported toolchain contracts,
# log sinks and lane-local globals from leaking into later lanes or the npm refresh.
# Calls stay plain: set -e must propagate a failed delivery rather than continue green.
if [ -n "$REFRESH" ] && [ -z "$STACK_EXPLICIT" ] && [ -z "$TOOLCHAIN" ] \
   && [ -n "$_REFRESH_LANES_PRESENT" ]; then
  for _refresh_lane in ${_REFRESH_LANES[@]+"${_REFRESH_LANES[@]}"}; do
    (
      case "$_refresh_lane" in
        python) do_python_lane ;;
        cargo) do_cargo_lane ;;
        go) do_go_lane ;;
      esac
    )
  done
  [ -n "$_REFRESH_FRAMEWORK" ] || exit 0
fi

if [ "$TOOLCHAIN" = "python" ]; then
  do_python_lane
  exit 0
fi

if [ "$TOOLCHAIN" = "cargo" ]; then
  do_cargo_lane
  exit 0
fi

if [ "$TOOLCHAIN" = "go" ]; then
  do_go_lane
  exit 0
fi


# No package.json and no stack named → `generic` (P2 G1): the stack-free part, never an exit.
# The one exception keeps today's exit: an interactive run whose toolchain-lane offer the consumer
# just DECLINED (python-entry-lane.test.sh arm 4) — they said «not that», and nothing else was asked.
if [ ! -f "$PROJECT_ROOT/package.json" ] && [ -z "$STACK" ] \
   && { [ -z "${_LANE_DECLINED:-}" ] || [ -n "$FULL" ] || [ "$DRY_RUN" = "--dry-run" ]; }; then
  STACK="generic"
  STACK_NAME="generic"
fi

# An npm stack needs a project (has package.json) — but in dry-run we just warn so the user can preview.
if [ ! -f "$PROJECT_ROOT/package.json" ] && [ "$STACK" != "generic" ]; then
  if [ "$DRY_RUN" = "--dry-run" ]; then
    echo "⚠  No package.json found in $PROJECT_ROOT — proceeding with dry-run preview anyway."
  else
    echo "❌ No package.json found in $PROJECT_ROOT"
    echo "   Run this from your project root."
    exit 1
  fi
fi

# For --refresh: auto-detect the stack from the consumer's existing files so the
# interactive prompt is skipped (refresh is non-interactive by design — opt-in flag).
# M1 dispatch repair (Root 8707663; arm-16 live RED 2026-10-29, 247 pass / 16 fail): the
# installer-OWNED project-checks record is consulted FIRST — the `stack:` line inside the
# <!-- aif:project-checks:begin/end --> block of .ai-factory/tool-decisions.md (written by
# this installer: setup.d/lib.sh record_project_checks / record_unrun_checks /
# setup.d/99-finalize.sh) names the stack the install actually used. The fence scope is
# load-bearing (Root 2067-MAPPING-R9-STACK-READER-OWNED-FENCE): record_project_checks
# preserves every line outside its block byte-for-byte, so another tool's `stack:` line
# elsewhere in the same file — before the owned block, after it, or with no owned block at
# all — is not this installer's record and must not steer dispatch; a missing, foreign-only
# or malformed owned record keeps the heuristic chain below byte-identical (its promised
# legacy fallback).
# K1 (fidelity round 1; resolved by the Root generic-only addendum 2026-11-01): the record
# exception is GENERIC-ONLY — the ONLY recorded value that outranks the file-based
# classifier. Why generic alone: since route B (drivable generic, 40-configs) delivers the
# eslint-rules-local barrel, the #2047 file heuristic below reads getff's OWN barrel as an
# npm passport and misroutes a recorded-generic project to ts-server, where the npm-bound
# refresh arm rewrites .husky/pre-commit with no ownership gate and never reaches the
# generic M1/M2/R6 gates at all — that one misroute produced every arm-16 refresh failure
# (the workflow ones as stale-fresh-pin cascades: the npm arm delivers no getff-rules.yml).
# That barrel misroute exists ONLY on the generic side: every other recorded stack is
# already resolved correctly by the file-based passports below (RULES.react-*.md /
# ARCHITECTURE.*.md — the legacy npm consumers' classifier contract), so a recorded
# non-generic value gains NO independent precedence and runs the ORIGINAL heuristic order
# unchanged. An explicit positional STACK (parsed above) still outranks the record; a
# foreign, missing, unreadable or invalid owned value selects no exception at all.
if [ -n "$REFRESH" ] && [ -z "$STACK" ]; then
  _refresh_record_stack=""
  if [ -f "$PROJECT_ROOT/.ai-factory/tool-decisions.md" ]; then
    # Same fence semantics as the established record reader (setup.d/lib.sh
    # record_add_unlisted): only lines between the owned begin/end markers are this
    # installer's record — the first `stack:` line INSIDE that block wins, everything
    # outside the fence is foreign text the writer preserves but the reader ignores.
    # FID2-D1 (fidelity round 2; addendum «Required dispatch behavior» item 4): the
    # record is OPTIONAL dispatch input — an unreadable owned value selects no exception
    # and keeps the original fallback below. Under set -euo pipefail (install.sh:52) an
    # unguarded assignment would propagate awk's read failure (exit 2, e.g. EACCES on a
    # regular-but-unreadable file) and abort plain --refresh BEFORE the classifier chain
    # (measured on 5d67de0e723: refresh exit 2, no stack resolution at all).
    # `|| _refresh_record_stack=""` converts a failed or partial read into «no recorded
    # value» — empty never matches `generic)` — and 2>/dev/null makes the unreadable
    # case as silent as the missing-file case above.
    _refresh_record_stack=$(awk -v b='<!-- aif:project-checks:begin -->' -v e='<!-- aif:project-checks:end -->' '
      {sub(/\r$/,"")} $0==b{f=1;next} $0==e{f=0} f && /^stack:/ {sub(/^stack:[[:space:]]*/,""); print; exit}' \
      "$PROJECT_ROOT/.ai-factory/tool-decisions.md" 2>/dev/null) || _refresh_record_stack=""
  fi
  case "$_refresh_record_stack" in
    generic)
      echo "  ▶ Refresh stack from the installer-owned project-checks record: stack: $_refresh_record_stack (.ai-factory/tool-decisions.md)"
      STACK="$_refresh_record_stack"
      ;;
    *)
  if [ -f "$PROJECT_ROOT/.ai-factory/RULES.react-next.md" ] || \
     [ -f "$PROJECT_ROOT/.ai-factory/ARCHITECTURE.react-next.md" ]; then
    STACK="react-next"
  elif [ -f "$PROJECT_ROOT/.ai-factory/RULES.react-native.md" ] || \
       [ -f "$PROJECT_ROOT/.ai-factory/ARCHITECTURE.react-native.md" ]; then
    STACK="react-native"
  elif [ -f "$PROJECT_ROOT/.ai-factory/RULES.react-spa.md" ] || \
       [ -f "$PROJECT_ROOT/.ai-factory/ARCHITECTURE.react-spa.md" ]; then
    STACK="react-spa"
  elif [ ! -f "$PROJECT_ROOT/.ai-factory/ARCHITECTURE.ts-server.md" ] \
    && [ ! -f "$PROJECT_ROOT/packages/core/hooks/pre-push.bundle.mjs" ] \
    && { [ ! -f "$PROJECT_ROOT/eslint-rules-local/index.mjs" ] \
         || { [ "$(_detect_stack_name)" != "unknown" ] \
              && [ "$(_name_to_preset "$(_detect_stack_name)")" = "unknown" ]; }; }; then
    # W2 + #2047: the generic proof/plugin barrel (40-configs places it on a drivable generic) is
    # not a ts-server passport when the project's own files name a preset-less stack — but on a
    # bare or preset-shaped project the barrel still proves a prior npm install (#2047 sparse
    # evidence refreshes the npm layer). Preset passports still win.
    # A generic install places no npm passport and must not acquire ESLint on refresh.
    STACK="generic"
  else
    STACK="ts-server"
  fi
  esac
  if [ "$STACK" != "generic" ]; then
    STACK_NAME="$STACK"
  else
    STACK_NAME="$(_detect_stack_name)"
    [ "$STACK_NAME" = "unknown" ] && STACK_NAME="generic"
  fi
fi

# Pick stack when none was supplied. An explicit positional STACK (parsed above) always wins.
# Otherwise auto-detect from the consumer's repo signals so a fresh `./setup -y` installs without
# a hand-typed stack — GH #780. REUSE the lib.sh SSOT (node-free): _detect_stack_name reads the
# project's FILES + manifest keys (W2); _name_to_preset projects the name onto the preset
# selector, so a named framework getff has no preset for installs like `generic` — never a preset
# whose shape the project does not have (a SvelteKit app listing `typescript` is svelte-kit, not
# the ts-server Node-server preset). Fall back to the interactive menu / `--full` arm ONLY when
# detection is genuinely `unknown` — never a silent wrong install on doubt.
if [ -z "$STACK" ]; then
  STACK_NAME="$(_detect_stack_name)"
  STACK="$(_name_to_preset "$STACK_NAME")"
  if [ "$STACK" = "unknown" ]; then
    STACK=""   # reset so the --full / --dry-run arm or the interactive menu below handles it
    if [ "$STACK_NAME" != "unknown" ]; then
      # W2: a NAMED framework with no getff preset — the stack-free install (generic shape), the
      # name carried for the report / research key / NOT-wired lines (entry 26 point 4: design for
      # any stack, promise only what was run; the agent does the stack-bound part from the docs).
      echo "  ▶ Detected stack $STACK_NAME from the project's files — no getff preset for it → the stack-free part (generic)"
      STACK="generic"
    elif [ -n "$FULL" ] || [ "$DRY_RUN" = "--dry-run" ]; then
      # P2 G1: an undetectable stack is `generic` (the stack-free part), never an exit. It used to
      # exit 1 here, so `./setup -y` on a plain-JS / unknown project delivered nothing.
      echo "  ▶ No stack signal in package.json (no react-native / next / react / typescript dependency) → generic"
      STACK="generic"
      STACK_NAME="generic"
    else
      echo "What stack does this project use?"
      echo "  1) ts-server    — Node.js + Fastify/Hono/Express (server only)"
      echo "  2) react-next   — React 19 + Next.js 15 App Router"
      echo "  3) react-spa    — React 19 + Vite SPA (Feature-Sliced Design)"
      echo "  4) react-native — React Native / Expo (Expo or bare-RN baseline)"
      echo "  5) generic      — none of these: the stack-free part only (skills, agents, docs)"
      read -rp "Choose [1/2/3/4/5]: " choice || choice=""
      case "$choice" in
        1) STACK="ts-server"; STACK_NAME="ts-server" ;;
        2) STACK="react-next"; STACK_NAME="react-next" ;;
        3) STACK="react-spa"; STACK_NAME="react-spa" ;;
        4) STACK="react-native"; STACK_NAME="react-native" ;;
        5) STACK="generic"; STACK_NAME="generic" ;;
        *) echo "❌ Invalid choice"; exit 1 ;;
      esac
    fi
  else
    # Preset detected (name == preset); the line's text is byte-identical to the pre-W2 install
    # (baseline stability for the four npm presets).
    echo "  ▶ Auto-detected stack from package.json: $STACK"
  fi
fi

if [ "$STACK" != "ts-server" ] && [ "$STACK" != "react-next" ] && [ "$STACK" != "react-spa" ] && [ "$STACK" != "react-native" ] && [ "$STACK" != "generic" ]; then
  echo "❌ Unknown stack: $STACK (use ts-server, react-next, react-spa, react-native, or generic)"
  exit 1
fi
if [ "$STACK" = "generic" ]; then
  # The one line --dry-run shows (and P1's pre-launch question quotes) for a project getff has no
  # stack for: what lands and what is left to the agent.
  echo "  stack: generic — stack-free part only; stack-bound part: not done (the agent researches it)"
  if [ -n "$STACK_NAME" ] && [ "$STACK_NAME" != "generic" ]; then
    echo "  detected stack: $STACK_NAME (named from the project's files; getff has no preset for it)"
  fi
fi

if [ -n "$REFRESH" ]; then
  echo "▶ Refreshing rules-as-tests-aif framework artefacts in $PROJECT_ROOT (stack: $STACK)"
else
  echo "▶ Installing rules-as-tests-aif into $PROJECT_ROOT (stack: $STACK)"
fi

# do_refresh — re-copy all framework-owned artefacts (agents, skills, hooks, scripts,
# skill-context overrides) to the consumer. Called only when --refresh is passed.
# Framework-owned = artefacts the framework authors, header-verifies, and ships with no
# consumer-specific data. Consumer-authored files (AGENTS.md, RULES.md, ci.yml,
# eslint.config.mjs, tsconfig.json, .prettierrc, etc.) are NEVER in this set.
# Boundary derivation: SHIPPED_DOCS ∪ copy_safe'd framework artefacts; override signal =
# sibling .override.md (Layer 3 per INSTALL-FOR-AI.md §Three-layer).
# @sync-with-layers: do_refresh mirrors the layer-by-layer install but for refresh semantics.
# When layers (10-skills, 20-agents, etc.) evolve, this function needs a hand-sync check.
# O4-b: kept in entry (dispatcher) scope, not split into per-layer MODE args, to avoid
# behaviour drift mid-S1 refactor (refactor-only posture).
do_refresh() {
  echo "▶ Mode: --refresh (framework-owned artefacts; consumer files preserved)"
  echo "  Skips any file with a sibling .override.md (Layer-3 consumer ownership)"

  # ── Sub-agents ──────────────────────────────────────────
  echo "▶ Sub-agents → .claude/agents/"
  for f in "$(role_source_root)"/*.md; do
    case "$(basename "$f")" in
      manual-rule-liveness-prober.md) continue ;;
      shipped-agent-liveness-prober.md) continue ;;
      backward-sweep-auditor.md) continue ;;  # authoring-only tool (§1.7 backward-check cold-sweep, T21)
      dual-channel-drift-auditor.md) continue ;;  # authoring-only tool (dual-implementation-discipline §8 semantic half — @dual-pair group drift/copy audit)
      adapter-jig-reviewer.md) continue ;;  # authoring-only tool (framework-side adapter-wiring conformance review, adapter-jig J1)
      dispatch-input-checker.md) continue ;;  # authoring-only station (arch-v2 S-B contract v2, dispatch-input reality-check)
      getff-cold-run-prober.md) continue ;;  # framework-only (S4 one-beat cold-run protocol — run BY framework against consumer, not shipped; spec §9.3)
      orchestrator-worker-discipline.md|reviewer-discipline.md)
        # F7 companion split (agents arm) — parity with setup.d/20-agents.sh: factory-only
        # (or legacy --with-aif-suite), or keep refreshing a copy already on disk (presence =
        # prior opt-in).
        if [ "${PROFILE:-core}" != "factory" ] && [ -z "${WITH_AIF_SUITE:-}" ] \
          && [ ! -e "$PROJECT_ROOT/.claude/agents/$(basename "$f")" ]; then continue; fi ;;
    esac
    _dst="$PROJECT_ROOT/.claude/agents/$(basename "$f")"
    refresh_safe "$f" "$_dst"
    # Transform freshly-refreshed copies only (override-kept files untouched) — parity with
    # setup.d/20-agents.sh. Without this, --refresh reintroduces dangling rules/ links and the
    # consumer's next push after an upgrade goes red on pre-push §8 lychee (cold-review of
    # 081447838, reproduced: 35 broken links post-refresh).
    if [ "$DRY_RUN" != "--dry-run" ] && [ ! -e "${_dst%.md}.override.md" ] && [ -f "$_dst" ]; then
      transform_internal_refs "$_dst"
    fi
  done

  # ── Skills (plain copy + internal-ref transform) ────────
  # Payload root matters: this loop copies from $PKG_ROOT/skills/, which holds getff +
  # tool-bootstrapping ONLY. `rule-tests` used to be listed here too — its payload lives under
  # .claude/skills/, so the `[ -d "$_src" ] || continue` guard below dropped it on every run
  # while the header claimed it shipped (#1312, honest-signals defect: the operator reads the
  # line and believes it landed). It now refreshes with its tier peers in the orchestration
  # loops below. The header renders FROM the list so the two cannot diverge again; the
  # announce↔deliver assertion lives in tests/install-sh/consumer-upgrade-path.test.sh TEST 10.
  _PLAIN_SKILLS="getff tool-bootstrapping"
  echo "▶ Skills ($_PLAIN_SKILLS) → .claude/skills/"
  for _slug in $_PLAIN_SKILLS; do
    _src="$(procedure_source "$_slug")"
    _dst="$PROJECT_ROOT/.claude/skills/$_slug"
    _override="${_dst}.override.md"
    [ -d "$_src" ] || continue
    if [ -e "$_override" ]; then
      if [ "$DRY_RUN" = "--dry-run" ]; then
        echo "  [dry-run] would skip: .claude/skills/$_slug (.override.md — consumer-owned)"
      else
        echo "  ⊝ .claude/skills/$_slug (.override.md — consumer-owned, keeping)"
      fi
      continue
    fi
    if [ "$DRY_RUN" = "--dry-run" ]; then
      # W1-A review MAJOR 2: read-only divergence preview — the real run's _copy_tree_with
      # _transform runs its guard before the wipe, but the dry-run arm above never reaches it,
      # so a diverged plain-skill file showed only "would refresh" while the real run DID
      # flag+preserve it. Preview the guard here (transform parity: the delivered tree's .md
      # are post-processed); writes nothing under --dry-run.
      if [ -e "$_dst" ]; then _pre_overwrite_guard "$_src" "$_dst" transform; fi
      echo "  [dry-run] would refresh: $_src → $_dst"
      continue
    fi
    # Same wipe-recopy-transform sequence as the install path (setup.d/10-skills.sh) —
    # install/refresh parity, one helper (setup.d/lib.sh).
    _copy_tree_with_transform "$_src" "$_dst"
    echo "  ✓ .claude/skills/$_slug/ (refreshed, cross-refs rewritten to ${UPSTREAM_BLOB_URL})"
  done

  # ── Orchestration skills (with internal-ref transform) ──
  # Three tiers, three gates — the slug LISTS are the shared constants from setup.d/lib.sh
  # (GETFF_SKILLS_CORE / _ENV / _FACTORY), read by this arm and by the install arm
  # (setup.d/10-skills.sh) alike. Hand-maintained copies drifted three times before #1312.
  #
  # Gate shape, uniform across every depth-gated refresh arm in this function:
  #   the install arm's OWN profile predicate  OR  the artefact is already on disk.
  # The presence half is the brownfield upgrade path (#1312): a consumer who opted into a
  # deeper depth keeps receiving fixes from a bare `--refresh`, with no --profile to repeat
  # (PROFILE resolves to core on a non-interactive run). The profile half is what keeps
  # refresh from DEEPENING a core project by accident (#1334) — absence + shallower profile
  # = never installed → refresh must not create it.
  echo "▶ Orchestration skills → .claude/skills/"
  for _skill in $GETFF_SKILLS_CORE; do
    refresh_skill_with_transform "$_skill"
  done
  for _skill in $GETFF_SKILLS_ENV; do
    # env+ contour surface — parity with setup.d/10-skills.sh:173 (env | factory |
    # WITH_AIF_SUITE), plus the presence clause.
    if [ "${PROFILE:-core}" = "env" ] || [ "${PROFILE:-core}" = "factory" ] || [ -n "${WITH_AIF_SUITE:-}" ] \
      || [ -e "$PROJECT_ROOT/.claude/skills/$_skill" ]; then
      refresh_skill_with_transform "$_skill"
    fi
  done
  for _skill in $GETFF_SKILLS_FACTORY; do
    # AIF operator suite — parity with setup.d/10-skills.sh:179 (factory | WITH_AIF_SUITE),
    # plus the presence clause. Never created on a shallower profile: the suite presupposes
    # the aif-handoff runtime, so refresh must not silently opt a consumer into it.
    if [ "${PROFILE:-core}" = "factory" ] || [ -n "${WITH_AIF_SUITE:-}" ] \
      || [ -e "$PROJECT_ROOT/.claude/skills/$_skill" ]; then
      refresh_skill_with_transform "$_skill"
    fi
  done
  _AIF_HELPERS="$PROJECT_ROOT/.claude/skills/aif-doctor/helpers"
  if [ "$DRY_RUN" != "--dry-run" ] && [ -d "$_AIF_HELPERS" ]; then
    chmod_safe +x "$_AIF_HELPERS/heal.sh" "$_AIF_HELPERS/refresh-aif-base.sh" "$_AIF_HELPERS/aif-agent-target.sh" 2>/dev/null || true
  fi

  # ── Skill-rename orphan reclaim (framework-owned) ───────
  # getff-honest-signals S5 / kickoff §1 + §2: a consumer that installed before the
  # `rules-as-tests` → `getff` rename ends up with BOTH `.claude/skills/rules-as-tests/`
  # (stale, framework-owned) AND `.claude/skills/getff/` (modern) after refresh. The
  # superseded dir looks like a live skill but isn't — an "honest signals" defect.
  # Asymmetry (load-bearing, T-S5-A): this RECLAIMS a framework-owned dir ONLY.
  # The consumer-owned `.lintstagedrc.json` reconciliation (next block) is OFFER-ONLY.
  echo "▶ Skill-rename orphan reclaim → .claude/skills/rules-as-tests/ (framework-owned)"
  _LEGACY_SKILL_DIR="$PROJECT_ROOT/.claude/skills/rules-as-tests"
  _MODERN_SKILL_DIR="$PROJECT_ROOT/.claude/skills/getff"
  _LEGACY_OVERRIDE="${_LEGACY_SKILL_DIR}.override.md"
  if [ -d "$_MODERN_SKILL_DIR" ] && [ -d "$_LEGACY_SKILL_DIR" ]; then
    # Decision tree (kickoff §2 DECIDES ownership — no per-consumer probe):
    #   1. override sibling present  → KEEP, say so (consumer opt-out, Layer-3)
    #   2. no override               → RECLAIM (rm -rf), say so (dry-run honoured)
    # The consumer's escape hatch is the `.override.md` sibling — works identically
    # for git, Mercurial, SVN, and no-VCS consumers. Ownership is decided by the
    # KICKOFF §2 («framework-owned — do not redesign»), not probed per-consumer: a
    # tracked-ness probe disables the reclaim for ANY consumer who commits `.claude/`
    # (falsifier: 68 tracked files under .claude/skills/ in the framework's own dogfood
    # repo). T17/T18 still honoured — the override is the named preservation seam.
    if [ -e "$_LEGACY_OVERRIDE" ]; then
      echo "  ⊝ $_LEGACY_SKILL_DIR (.override.md — consumer-owned opt-out, keeping)"
    else
      if [ "$DRY_RUN" = "--dry-run" ]; then
        echo "  [dry-run] would reclaim: $_LEGACY_SKILL_DIR (renamed → getff; superseded)"
      else
        rm -rf "$_LEGACY_SKILL_DIR"
        echo "  ♻ reclaimed superseded framework skill dir $_LEGACY_SKILL_DIR (renamed → getff)"
      fi
    fi
  elif [ -d "$_LEGACY_SKILL_DIR" ] && [ ! -d "$_MODERN_SKILL_DIR" ]; then
    # Do NOT remove the legacy dir if the modern dir is absent — that would leave
    # the consumer with NO skill at all (T17: preserve future-value content).
    echo "  · $_LEGACY_SKILL_DIR kept ($_MODERN_SKILL_DIR/ not delivered — removal would leave no skill)"
    echo "    this looks like a pre-rename install: the framework version that ran did not deliver $_MODERN_SKILL_DIR/, so the old skill stays until one that does runs"
  else
    echo "  · no legacy $_LEGACY_SKILL_DIR present (fresh install or already reclaimed)"
  fi
  unset _LEGACY_SKILL_DIR _MODERN_SKILL_DIR _LEGACY_OVERRIDE

  # ── Stale `.lintstagedrc.json` reconciliation (consumer-owned — OFFER ONLY) ─
  # getff-honest-signals S5 / kickoff §1 + §2: the shipped `.lintstagedrc.json`
  # template evolves; a consumer who diverged must NOT be silently overwritten
  # (T-S5-A — destroys consumer work irreversibly). Print a migration offer; the
  # consumer decides whether to apply it.
  #
  # LOAD-BEARING GUARDRAIL (T-S5-A): this block is READ-ONLY against the consumer
  # file. It MUST NOT call cp/mv/rm/> redirect (or any other mutation) against
  # $PROJECT_ROOT/.lintstagedrc.json. The asymmetry vs the skill-reclaim block
  # above is the entire point of this stage — framework-owned vs consumer-owned.
  echo "▶ Stale .lintstagedrc reconciliation (consumer-owned — offer only, never overwrite)"
  _CONSUMER_LINTSTAGED="$PROJECT_ROOT/.lintstagedrc.json"
  _TEMPLATE_LINTSTAGED="$PKG_ROOT/packages/core/templates/shared/.lintstagedrc.json"
  if [ ! -f "$_CONSUMER_LINTSTAGED" ]; then
    echo "  · no consumer .lintstagedrc.json — skipping (consumer may have opted out of lint-staged)"
  elif [ ! -f "$_TEMPLATE_LINTSTAGED" ]; then
    # Defensive: framework template missing — don't even attempt the comparison.
    echo "  · framework template $_TEMPLATE_LINTSTAGED not found — skipping reconciliation"
  else
    if cmp -s "$_CONSUMER_LINTSTAGED" "$_TEMPLATE_LINTSTAGED"; then
      echo "  ✓ .lintstagedrc.json matches framework template — no offer needed"
    else
      # PARK-P-2: migration-offer wording fork (kickoff §4c names this explicitly).
      # The spec does not fix the format. Two defensible shapes:
      #   Option A (verbose, instructive): print the literal diff + a cp command.
      #   Option B (terse, advisory): one-line INFO + pointer to docs.
      # Implementer MUST NOT pick — surface to maintainer via blocked_external.
      # Until P-2 resolves, print a NEUTRAL placeholder that:
      #   (a) honestly labels itself as a placeholder (not a real offer);
      #   (b) names the consumer-owned file by absolute path (consumer can act);
      #   (c) names the framework template by absolute path (consumer can compare);
      #   (d) does NOT embed a recommended action (would tacitly pick A).
      echo "  ⚠ $_CONSUMER_LINTSTAGED differs from framework template"
      echo "    framework template: $_TEMPLATE_LINTSTAGED"
      echo "    consumer-owned — never overwritten; getff's template differs from it."
    fi
  fi
  unset _CONSUMER_LINTSTAGED _TEMPLATE_LINTSTAGED

  # ── Claude hooks ────────────────────────────────────────
  echo "▶ Claude hooks → .claude/hooks/"
  _HOOK_SRC="$PKG_ROOT/packages/core/hooks/deps-hash-check.sh"
  _HOOK_DST="$PROJECT_ROOT/.claude/hooks/deps-hash-check.sh"
  if [ -f "$_HOOK_SRC" ]; then
    refresh_safe "$_HOOK_SRC" "$_HOOK_DST"
    if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_HOOK_DST" ]; then
      chmod_safe +x "$_HOOK_DST" 2>/dev/null || true
    fi
    # Refresh sweep 2026-09-29 G1: the install registers this hook (setup.d/10-skills.sh §1b); a
    # refresh that only re-copies the file leaves a consumer who lost the registration with a hook
    # that never runs. Same command string as the install, so the marker finds either registration.
    if [ "$DRY_RUN" != "--dry-run" ]; then
      register_cc_hook "$PROJECT_ROOT/.claude/settings.json" "UserPromptSubmit" "bash .claude/hooks/deps-hash-check.sh" "deps-hash-check"
    fi
  fi

  # GH #934: refresh coverage for the end-of-turn session-recap Stop hook + lang pack (parity with
  # the fresh-install delivery in setup.d/10-skills.sh §1c — closes the refresh-drift class #869/#890).
  # A brownfield consumer that installed before #934 gets the hook + the Stop registration via --refresh.
  _EOT_SRC="${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/end-of-turn-reminder.sh"
  _EOT_DST="$PROJECT_ROOT/.claude/hooks/end-of-turn-reminder.sh"
  if [ -f "$_EOT_SRC" ]; then
    refresh_safe "$_EOT_SRC" "$_EOT_DST"
    # if-then (not `A && B || true`) to stay SC2015-clean under the pinned shellcheck 0.9.0 gate
    # — parity with the deps-hash block above.
    if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_EOT_DST" ]; then chmod_safe +x "$_EOT_DST" 2>/dev/null || true; fi
    mkdir_safe "$PROJECT_ROOT/.claude/hooks/lang"
    for _lp in en.sh ru.sh check-parity.sh; do
      [ -f "${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/lang/$_lp" ] && refresh_safe "${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/lang/$_lp" "$PROJECT_ROOT/.claude/hooks/lang/$_lp"
    done
    # D29: the Stop hook sources lib/residue-dir.sh (the handoff-currency gate's residue
    # cascade) — delivered BY NAME like the lang packs above, because grep finds no
    # hooks/lib copy step anywhere else in the delivery surface. The hook degrades to its
    # inline fallback without it; this line is what makes the lib the operative path.
    if [ -f "${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/lib/residue-dir.sh" ]; then
      mkdir_safe "$PROJECT_ROOT/.claude/hooks/lib"
      refresh_safe "${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/lib/residue-dir.sh" "$PROJECT_ROOT/.claude/hooks/lib/residue-dir.sh"
    fi
    if [ "$DRY_RUN" != "--dry-run" ]; then chmod_safe +x "$PROJECT_ROOT/.claude/hooks/lang/check-parity.sh" 2>/dev/null || true; fi
    if [ "$DRY_RUN" != "--dry-run" ]; then
      register_cc_hook "$PROJECT_ROOT/.claude/settings.json" "Stop" 'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/end-of-turn-reminder.sh"' "end-of-turn-reminder"
      # Refresh sweep G8 (operator decision 2026-09-29): `--refresh --full` arms the recap gate the
      # way `--full` on the install does (setup.d/10-skills.sh §1c); a bare --refresh leaves it, and
      # a value the consumer set (an explicit "0") is kept and named.
      if [ "${FULL:-}" = "--full" ]; then arm_recap_gate "$PROJECT_ROOT/.claude/settings.json" refresh; fi
    fi
  fi

  # GH #934: refresh coverage for the two session-UX hooks (setup.d/10-skills.sh §1d/§1e parity) —
  # ask-question-reminder (PreToolUse:AskUserQuestion) + inject-matching-rule (register_imr_hooks: three events).
  # A brownfield consumer installed before #934 gets both hooks + their matcher-scoped registration
  # via --refresh (not --force-only). ask-question-reminder reuses the lang pack refreshed above.
  _AQR_SRC="${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/ask-question-reminder.sh"
  _AQR_DST="$PROJECT_ROOT/.claude/hooks/ask-question-reminder.sh"
  if [ -f "$_AQR_SRC" ]; then
    refresh_safe "$_AQR_SRC" "$_AQR_DST"
    if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_AQR_DST" ]; then chmod_safe +x "$_AQR_DST" 2>/dev/null || true; fi
    if [ "$DRY_RUN" != "--dry-run" ]; then
      register_cc_hook "$PROJECT_ROOT/.claude/settings.json" "PreToolUse" 'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/ask-question-reminder.sh"' "ask-question-reminder" "AskUserQuestion"
    fi
  fi
  _IMR_SRC="${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/inject-matching-rule.sh"
  _IMR_DST="$PROJECT_ROOT/.claude/hooks/inject-matching-rule.sh"
  if [ -f "$_IMR_SRC" ]; then
    refresh_safe "$_IMR_SRC" "$_IMR_DST"
    if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_IMR_DST" ]; then chmod_safe +x "$_IMR_DST" 2>/dev/null || true; fi
    if [ "$DRY_RUN" != "--dry-run" ]; then
      register_imr_hooks "$PROJECT_ROOT/.claude/settings.json"
    fi
  fi
  # GH #934 batch B: refresh coverage for the output-language SessionStart hook (UserPromptSubmit before
  # 2026-09-29 — the stale registration is removed so a refresh moves it, never doubles it) (setup.d/10-skills.sh
  # §1f parity). A brownfield consumer installed before batch B gets it + the registration via --refresh.
  _OLH_SRC="${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/inject-output-language.sh"
  _OLH_DST="$PROJECT_ROOT/.claude/hooks/inject-output-language.sh"
  if [ -f "$_OLH_SRC" ]; then
    refresh_safe "$_OLH_SRC" "$_OLH_DST"
    if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_OLH_DST" ]; then chmod_safe +x "$_OLH_DST" 2>/dev/null || true; fi
    if [ "$DRY_RUN" != "--dry-run" ]; then
      unregister_cc_hook "$PROJECT_ROOT/.claude/settings.json" "UserPromptSubmit" "inject-output-language"
      register_cc_hook "$PROJECT_ROOT/.claude/settings.json" "SessionStart" 'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/inject-output-language.sh"' "inject-output-language" "startup|resume|clear|compact"
    fi
  fi

  # GH #934 (per-hook audit follow-up): refresh coverage for the doc-authority-header PostToolUse gate
  # (setup.d/10-skills.sh §1g parity). A brownfield consumer installed before this batch gets the hook +
  # the Edit|Write|MultiEdit registration via --refresh (closes the refresh-drift class #869/#890).
  _DAH_SRC="${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/check-doc-authority-header.sh"
  _DAH_DST="$PROJECT_ROOT/.claude/hooks/check-doc-authority-header.sh"
  if [ -f "$_DAH_SRC" ]; then
    refresh_safe "$_DAH_SRC" "$_DAH_DST"
    if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_DAH_DST" ]; then chmod_safe +x "$_DAH_DST" 2>/dev/null || true; fi
    if [ "$DRY_RUN" != "--dry-run" ]; then
      register_cc_hook "$PROJECT_ROOT/.claude/settings.json" "PostToolUse" 'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/check-doc-authority-header.sh"' "check-doc-authority-header" "Edit|Write|MultiEdit"
    fi
  fi
  # GH #934 batch D: refresh coverage for the project-anchor digest injector (setup.d/10-skills.sh §1h)
  # + the memory-codification reminder (§1i). The HOOKS are framework-owned → refresh_safe (overwrite).
  # The .claude/session-bootstrap.md TEMPLATE is a consumer-owned seed → copy_safe (never clobber a
  # filled anchor); it is on the refresh-covers EXCLUDED list.
  _PDG_SRC="${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/inject-project-digest.sh"
  _PDG_DST="$PROJECT_ROOT/.claude/hooks/inject-project-digest.sh"
  if [ -f "$_PDG_SRC" ]; then
    refresh_safe "$_PDG_SRC" "$_PDG_DST"
    if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_PDG_DST" ]; then chmod_safe +x "$_PDG_DST" 2>/dev/null || true; fi
    [ -f "$PKG_ROOT/.claude/templates/session-bootstrap.md" ] && copy_safe "$PKG_ROOT/.claude/templates/session-bootstrap.md" "$PROJECT_ROOT/.claude/session-bootstrap.md"
    if [ "$DRY_RUN" != "--dry-run" ]; then
      unregister_cc_hook "$PROJECT_ROOT/.claude/settings.json" "UserPromptSubmit" "inject-project-digest"
      register_cc_hook "$PROJECT_ROOT/.claude/settings.json" "SessionStart" 'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/inject-project-digest.sh"' "inject-project-digest" "startup|resume|clear|compact"
      register_cc_hook "$PROJECT_ROOT/.claude/settings.json" "SubagentStart" 'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/inject-project-digest.sh"' "inject-project-digest"
    fi
  fi
  _MCF_SRC="${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/inject-memory-codification.sh"
  _MCF_DST="$PROJECT_ROOT/.claude/hooks/inject-memory-codification.sh"
  if [ -f "$_MCF_SRC" ]; then
    refresh_safe "$_MCF_SRC" "$_MCF_DST"
    if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_MCF_DST" ]; then chmod_safe +x "$_MCF_DST" 2>/dev/null || true; fi
    if [ "$DRY_RUN" != "--dry-run" ]; then
      register_cc_hook "$PROJECT_ROOT/.claude/settings.json" "PostToolUse" 'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/inject-memory-codification.sh"' "inject-memory-codification" "Write"
    fi
  fi
  # Spec 2026-09-28 D12: the shared hooks refreshed above source lib/hook-live.sh (the liveness
  # mark the plugin copy claims before it stays silent) — refreshed BY NAME like residue-dir.sh,
  # parity with setup.d/10-skills.sh §1i′.
  if [ -f "${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/lib/hook-live.sh" ]; then
    mkdir_safe "$PROJECT_ROOT/.claude/hooks/lib"
    refresh_safe "${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/lib/hook-live.sh" "$PROJECT_ROOT/.claude/hooks/lib/hook-live.sh"
  fi

  # ── Vendored runtime-bridge subset (factory depth; spec A7) — #869 refresh parity ──
  # setup.d/55-runtime-bridge-vendor.sh delivers BOTH halves at install time, and neither could
  # reach a brownfield consumer non-destructively: the dispatch hook via copy_safe (skip-if-exists,
  # the #869 mechanism), and the vendor payload only by re-running the whole installer. So a factory
  # consumer could never receive a vendor fix through --refresh — the same drift class #1412 closed
  # for the skill slugs, the worktree scripts and tier-home, deliberately left out of that PR's scope.
  #
  # Same uniform gate as every depth-gated arm above: the delivery site's OWN profile predicate
  # (55-runtime-bridge-vendor.sh:65 — factory | WITH_AIF_SUITE) OR presence on disk (prior opt-in).
  # The vendor DIRECTORY is the presence probe: layer 55 writes both halves in one gated block, so
  # its presence is what «this consumer opted into the bridge» means. refresh_safe REPLACES a
  # directory payload rather than nesting into it (#873), so the dir is deliverable as-is.
  if [ "${PROFILE:-core}" = "factory" ] || [ -n "${WITH_AIF_SUITE:-}" ] \
    || [ -e "$PROJECT_ROOT/.claude/vendor/runtime-bridge" ]; then
    _RBV_SRC="$PKG_ROOT/packages/runtime-bridge/vendor"
    if [ -d "$_RBV_SRC" ]; then
      echo "▶ Runtime-bridge vendor → .claude/vendor/runtime-bridge/"
      # ONE delivery for this destination (ledger A1-1). A second, policy-free `rm -rf`/`cp -r`
      # arm used to run later in this function purely because refresh_safe does not transform
      # shipped markdown: it re-wiped the tree this call had just decided to keep, so a consumer
      # with .claude/vendor/runtime-bridge.override.md saw the Layer-3 skip printed and their
      # edits (plus every consumer-only file under the tree) deleted anyway, with no
      # refresh-conflicts copy and no dry-run preview of the wipe. refresh_tree_with_transform
      # carries the transform itself, so that reason is gone. CI had observed the opposite
      # failure too (run 32022158836: the delivered README reverting to its untransformed
      # source across --refresh), which is why the transform must stay on this path.
      refresh_tree_with_transform "$_RBV_SRC" "$PROJECT_ROOT/.claude/vendor/runtime-bridge"
      _RBV_HOOK_DST="$PROJECT_ROOT/.claude/hooks/runtime-bridge-dispatch.sh"
      refresh_safe "$_RBV_SRC/hooks/runtime-bridge-dispatch.sh" "$_RBV_HOOK_DST"
      if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_RBV_HOOK_DST" ]; then
        chmod_safe +x "$_RBV_HOOK_DST" 2>/dev/null || true
        # Same registration + aif project wiring as the install arm (55-runtime-bridge-vendor.sh),
        # so a consumer installed before it gets both through --refresh (#869 class).
        # shellcheck source=setup.d/bridge-guided.sh
        BRIDGE_LIB_ONLY=1 . "$PKG_ROOT/setup.d/bridge-guided.sh"
        bridge_register_dispatch_hook "$PROJECT_ROOT"
      fi
    fi
  fi

  # ── Skill-gated gate script (consumer-refresh-integrity R3, issues 1482 + 1485) ──
  # scripts/run-local-ci-sweep.sh: its consumers are DELIVERED SKILLS, not this repo — harvest
  # §3 gates on run-local-ci-sweep.sh (factory tier). The delivery site is setup.d/10-skills.sh
  # (factory suite arm); breadth is the REFERENCING tier union measured there (kickoff RI-4):
  # factory+. NOT an entry in the ungated _pair loop below: that loop is profile-blind and would
  # deliver the script on a core --refresh — the #1334 depth-boundary defect class (see the #931
  # run-mutation and worktree-scripts gated arms for the precedent). Same uniform gate as every
  # depth-gated arm: the delivery site's own profile predicate OR presence on disk (prior
  # opt-in) — with PROFILE defaulting to core on --refresh (install.sh:709-711), the presence
  # clause is what keeps an installed tier updated.
  # Sources stay at root scripts/ AS-IS (RI-4: session-bus v2 §9, pre-push.ts:2427-2430).
  #
  # scripts/check-ask-files.sh is NO LONGER DELIVERED (ledger C-2, #1597): the pre-push
  # ask-file-schema section is maintainer-only (owner: 'maintainer' in
  # packages/core/hooks/pre-push.ts) and composeSections() drops maintainer sections on
  # consumers, so this arm's refresh maintained a gate that never ran there (the delivery site,
  # setup.d/50-hooks.sh, was removed in the same commit). A copy already on disk from a prior
  # delivery is a stale artefact — report it and leave it alone (never refresh it, never delete
  # a consumer-tree file). The report is read-only, so it prints identically under --dry-run.
  if [ -e "$PROJECT_ROOT/scripts/check-ask-files.sh" ]; then
    echo "  ⚠ ORPHAN: scripts/check-ask-files.sh is no longer delivered (its pre-push ask-file gate is maintainer-only and never ran on consumers — ledger C-2)."
    echo "    Stale artefact from a PRIOR installer version — left in place, because the installer never deletes files in the project."
  fi
  if [ "${PROFILE:-core}" = "factory" ] || [ -n "${WITH_AIF_SUITE:-}" ] \
    || [ -e "$PROJECT_ROOT/scripts/run-local-ci-sweep.sh" ]; then
    if [ -f "$PKG_ROOT/scripts/run-local-ci-sweep.sh" ]; then
      refresh_safe "$PKG_ROOT/scripts/run-local-ci-sweep.sh" "$PROJECT_ROOT/scripts/run-local-ci-sweep.sh"
      if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$PROJECT_ROOT/scripts/run-local-ci-sweep.sh" ]; then
        chmod_safe +x "$PROJECT_ROOT/scripts/run-local-ci-sweep.sh" 2>/dev/null || true
      fi
    fi
  fi

  # ── Worktree + workspace scripts → scripts/ (S2, spec A9) ──
  # setup.d/85-worktree-scripts.sh copy_safe's these on the --full env+ path. Without a refresh
  # arm a brownfield env+ consumer gets NONE of them on --refresh — the #869 class this gate
  # exists to catch, and the reason `refresh-covers-full-delivery` was RED on this branch.
  # The list is duplicated deliberately and the duplication is asserted: the delivery site is a
  # setup.d module sourced only on the install path, so do_refresh cannot read its array, and a
  # silent divergence is exactly what the paired check in
  # tests/install-sh/refresh-covers-full-delivery.test.sh now forbids.
  # Depth gate (#1334): this arm carried NO profile check, so ANY --refresh on a `core` project
  # delivered all four env+ scripts — the inverse of #1312 and a depth-boundary defect, since
  # `--profile` is the product's promise about what lands on disk (delivery site:
  # setup.d/85-worktree-scripts.sh:19-22 documents `PROFILE=core → skip`). Same uniform shape as
  # the skills arms above: the delivery site's own predicate (env | factory | WITH_AIF_SUITE) OR
  # presence. create-worktree.sh is the presence probe — the cluster's load-bearing entry point,
  # present in every version of it, and the four ship together by construction (they form one
  # call chain), so probing the entry point covers a consumer who opted in before getff-work.sh
  # was added to the cluster.
  if [ "${PROFILE:-core}" = "env" ] || [ "${PROFILE:-core}" = "factory" ] || [ -n "${WITH_AIF_SUITE:-}" ] \
    || [ -e "$PROJECT_ROOT/scripts/create-worktree.sh" ]; then
    echo "▶ Worktree scripts → scripts/"
    for _ws in create-worktree.sh worktree-node-modules.sh link-coordination.sh getff-work.sh; do
      [ -f "$PKG_ROOT/scripts/$_ws" ] || continue
      refresh_safe "$PKG_ROOT/scripts/$_ws" "$PROJECT_ROOT/scripts/$_ws"
      chmod_safe +x "$PROJECT_ROOT/scripts/$_ws" 2>/dev/null || true
    done
  fi

  # ── npm-bound arms (P2 G1) ──────────────────────────────
  # From here to «end of the npm-bound arms» every arm re-delivers a file that exists only on an npm
  # stack: check scripts, the pre-push bundle, ESLint rules and fixtures, husky dispatchers,
  # .prettierignore. Stack «generic» has none of them (setup.d/40-configs.sh, 50-hooks.sh), so there
  # it refreshes only its two stack-free scripts and names each skipped arm in the NOT wired summary.
  # The stack-free arms (skills, agents, Claude hooks, worktree scripts, .ai-factory docs) sit
  # outside this block and run for every stack. The block keeps its indentation so the diff stays
  # the if/else alone.
  if [ "$STACK" = "generic" ]; then
    echo "▶ Scripts → scripts/ (stack-free only: stack «generic»)"
    for _gs in audit-ai-docs.sh ci-available-probe.sh; do
      refresh_safe "$PKG_ROOT/packages/core/audit-self/$_gs" "$PROJECT_ROOT/scripts/$_gs"
      if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$PROJECT_ROOT/scripts/$_gs" ]; then
        chmod_safe +x "$PROJECT_ROOT/scripts/$_gs" 2>/dev/null || true
      fi
    done
    _g40_linter=$(project_linter "$PROJECT_ROOT")
    _g40_drivable=""
    if { [ "$_g40_linter" = "eslint" ] || [ "$_g40_linter" = "oxlint" ]; } \
       && [ -n "$(project_lint_command "$PROJECT_ROOT")" ]; then
      _g40_drivable=1
      refresh_safe "$PKG_ROOT/packages/core/audit-self/prove-rules.mjs" "$PROJECT_ROOT/scripts/prove-rules.mjs"
      refresh_safe "$PKG_ROOT/packages/core/synthesizer/run-generated-rule-mutation.sh" "$PROJECT_ROOT/scripts/run-generated-rule-mutation.sh"
      [ ! -f "$PROJECT_ROOT/scripts/run-generated-rule-mutation.sh" ] || chmod_safe +x "$PROJECT_ROOT/scripts/run-generated-rule-mutation.sh" 2>/dev/null || true
      # R1: the record runner — validate (CI's gate step) / probe / fold (the generic pre-commit).
      refresh_safe "$PKG_ROOT/packages/core/audit-self/run-armed.sh" "$PROJECT_ROOT/scripts/run-armed.sh"
      # R11-KEEP (Root 0494f7b6): the old `-f` guard was this arm's R6 leak — a kept regular
      # .override.md-backed runner and a kept external/custom link's regular target BOTH
      # satisfy -f, and chmod then flips the consumer's mode (through the link on the link
      # arm). chmod only after an ACTUAL owned write — the same gate shape as the R6
      # hook/workflow arms below: not --dry-run, no .override.md sibling, no refused link.
      if [ "$DRY_RUN" != "--dry-run" ] \
        && [ ! -e "$PROJECT_ROOT/scripts/run-armed.sh.override.md" ] \
        && { [ ! -L "$PROJECT_ROOT/scripts/run-armed.sh" ] \
             || _canonical_link_target "$PROJECT_ROOT/scripts/run-armed.sh" >/dev/null 2>&1; } \
        && [ -f "$PROJECT_ROOT/scripts/run-armed.sh" ]; then
        chmod_safe +x "$PROJECT_ROOT/scripts/run-armed.sh" 2>/dev/null || true
      fi
      mkdir_safe "$PROJECT_ROOT/eslint-rules-local"
      for _rl in "$PKG_ROOT"/packages/core/eslint-rules/*.ts; do
        case "$_rl" in *.test.ts|*.d.ts|*/index.ts) continue ;; esac
        _rlstem="${_rl%.ts}"; _rlbn="$(basename "$_rlstem")"
        refresh_safe "$_rl" "$PROJECT_ROOT/eslint-rules-local/$_rlbn.ts"
        [ ! -f "$_rlstem.mjs" ] || refresh_safe "$_rlstem.mjs" "$PROJECT_ROOT/eslint-rules-local/$_rlbn.mjs"
        [ ! -f "$_rlstem.d.ts" ] || refresh_safe "$_rlstem.d.ts" "$PROJECT_ROOT/eslint-rules-local/$_rlbn.d.ts"
      done
      generate_eslint_barrel
      # R2: the persistence pre-commit (N1, probe→fold — never blocking). Ownership preflight
      # first (M1, Root review 8707663): the keep decision must GATE the write, not merely log
      # it. husky_note_consumer_hooks lists a .husky/pre-commit whose bytes are neither the
      # shipped template nor a marker-carried getff delivery — a listed hook is the consumer's,
      # kept byte-for-byte exactly as the fresh path keeps it (50-hooks.sh F2: copy_safe
      # skip-if-exists); a refresh_safe backup copy does not preserve the ACTIVE destination.
      # The generic template carries the '@aif-shield: pre-commit' identity marker since this
      # change, so getff's OWN generic delivery stays framework-owned and refreshes while a
      # consumer's own hook never does. Then activate core.hooksPath (the same helper the npm
      # lane below runs, refresh sweep G2). No dispatcher, no fallback, no bundle.
      mkdir_safe "$PROJECT_ROOT/.husky"
      husky_note_consumer_hooks "$PKG_ROOT" "$PROJECT_ROOT"
      _g40_pc_consumer=0
      # shellcheck disable=SC2031  # the "modification" is bridge-guided.sh's isolated ( . lib.sh ) top-level init seen in the merged -x flow; this lane's value comes from the caller-scope call above
      case " ${HUSKY_CONSUMER_HOOKS:-} " in *" pre-commit "*) _g40_pc_consumer=1 ;; esac
      # shellcheck disable=SC2031  # same bridge-guided.sh subshell-init attribution as the case above — the iterated value is caller-scope
      for _ch in ${HUSKY_CONSUMER_HOOKS:-}; do
        case "$_ch" in
          pre-commit) _ch_what="the armed-record persistence (run-armed probe→fold)" ;;
          *)          _ch_what="getff's rule checks (packages/core/hooks/pre-push.bundle.mjs)" ;;
        esac
        note_not_wired "framework $_ch shield — your own .husky/$_ch is kept and runs none of the framework checks ($_ch_what); getff does not change a git hook the project already has"
      done
      if [ "$_g40_pc_consumer" = "1" ]; then
        # M1: read-only keep — identical under --dry-run (neither mode touches the file).
        echo "  ⊝ $PROJECT_ROOT/.husky/pre-commit (consumer-owned — kept, not refreshed)"
      else
        refresh_safe "$PKG_ROOT/packages/core/templates/shared/husky-pre-commit-generic.sh" "$PROJECT_ROOT/.husky/pre-commit"
        # R6 (Root 68bf3519, delegate-keep parity): the identity marker is metadata ownership,
        # not proof an owned write happened — refresh_safe itself KEEPS (returns 0 without
        # writing) a sibling .husky/pre-commit.override.md (Layer 3) and an external/custom
        # compatibility link (lib.sh _canonical_link_target refusal). chmod after such a keep
        # would alter a file the delegate just preserved — and on a link chmod FOLLOWS it,
        # touching the consumer's target outside the tree. chmod only after an ACTUAL owned
        # write: the same gate shape as the agent-refresh postprocessing above (not dry-run,
        # no .override.md sibling, regular file), plus the link term transform_internal_refs
        # carries internally (lib.sh) but a bare chmod cannot.
        if [ "$DRY_RUN" != "--dry-run" ] \
          && [ ! -e "$PROJECT_ROOT/.husky/pre-commit.override.md" ] \
          && { [ ! -L "$PROJECT_ROOT/.husky/pre-commit" ] \
               || _canonical_link_target "$PROJECT_ROOT/.husky/pre-commit" >/dev/null 2>&1; } \
          && [ -f "$PROJECT_ROOT/.husky/pre-commit" ]; then
          chmod_safe +x "$PROJECT_ROOT/.husky/pre-commit" 2>/dev/null || true
        fi
      fi
      activate_husky_hookspath
      # R3: the CI workflow through the same delivery path as the fresh install (F1b):
      # deliver_getff_workflow substitutes the default branch. M1 (Root review 8707663): a
      # pre-existing getff-rules.yml WITHOUT the getff identity header ('generated by getff' —
      # the same marker report_getff_orphans greps) is the consumer's; the fresh path keeps it
      # (copy_safe skip-if-exists), so the refresh keeps it too — the write is SKIPPED, not
      # backup-then-replace. M2: the GETFF-SUBST-NODE pin follows EVERY owned workflow
      # write/refresh — gating it on the destination being absent left the SECOND refresh of a
      # no-.nvmrc project holding the literal template's node-version-file: '.nvmrc' (setup-node
      # would stop before dependency installation). Every owned refresh re-pins '20' unless the
      # project's own .nvmrc wins; a consumer-kept file is never transformed; --dry-run never
      # rewrites bytes.
      mkdir_safe "$PROJECT_ROOT/.github/workflows"
      _g40_wf_dst="$PROJECT_ROOT/.github/workflows/getff-rules.yml"
      _g40_wf_consumer=0
      if [ -e "$_g40_wf_dst" ] && ! grep -q 'generated by getff' "$_g40_wf_dst" 2>/dev/null; then
        _g40_wf_consumer=1
      fi
      if [ "$_g40_wf_consumer" = "1" ]; then
        # M1: read-only keep — identical under --dry-run (neither mode touches the file).
        echo "  ⊝ $_g40_wf_dst (consumer-owned — kept, not refreshed)"
      else
        GETFF_TOOLCHAIN_REFRESH=1 deliver_getff_workflow "$PKG_ROOT/packages/core/templates/shared/getff-rules-generic.yml" "$_g40_wf_dst"
        # R6 (Root 68bf3519, delegate-keep parity): deliver_getff_workflow has no keep path of
        # its own — every no-write outcome is the refresh_safe delegate KEEP (a sibling
        # getff-rules.yml.override.md, Layer 3; or an external/custom compatibility link), and
        # the 'generated by getff' header is metadata ownership, not proof of an actual owned
        # write. The M2 pin runs only after an ACTUAL owned write: the same gate shape as the
        # agent-refresh postprocessing above, plus the link term transform_internal_refs carries
        # internally (lib.sh). Without it the sed/cat below rewrites a kept .override.md file
        # (discarding the consumer's Layer-3 node-version choice) or writes THROUGH a custom
        # link into its target; --dry-run and an own .nvmrc never rewrite bytes, as before.
        if [ "$DRY_RUN" != "--dry-run" ] \
          && [ ! -e "${_g40_wf_dst}.override.md" ] \
          && { [ ! -L "$_g40_wf_dst" ] || _canonical_link_target "$_g40_wf_dst" >/dev/null 2>&1; } \
          && [ -f "$_g40_wf_dst" ] && [ ! -f "$PROJECT_ROOT/.nvmrc" ]; then
          sed "s#node-version-file: '.nvmrc'.*#node-version: '20'#" \
            "$_g40_wf_dst" > "$PROJECT_ROOT/.github/workflows/.getff-rules.g40.tmp"
          cat "$PROJECT_ROOT/.github/workflows/.getff-rules.g40.tmp" > "$_g40_wf_dst"
          rm -f "$PROJECT_ROOT/.github/workflows/.getff-rules.g40.tmp"
        fi
      fi
    fi
    for _ga in "check scripts (rule, fence and lint-staged gates, run-armed.sh and the project-checks record)" \
               "pre-push bundle (packages/core/hooks/pre-push.bundle.mjs)" \
               "git hooks (.husky/pre-commit, .husky/pre-push)" \
               ".prettierignore managed block" \
               "package.json scripts (getff's lint, typecheck, test, check:* and validate scripts)"; do
      case "$_ga" in
        # R5: the drivable subset refreshes exactly these two — name them only for a plain generic.
        "check scripts"*) [ -n "$_g40_drivable" ] && continue ;;
        "git hooks"*)
          if [ -n "$_g40_drivable" ]; then
            note_not_wired "git hooks (.husky/pre-push) — not refreshed: stack «generic» delivers no pre-push (CI is the blocking channel); .husky/pre-commit is refreshed above only when getff owns it (a consumer-owned hook is kept, M1)"
            continue
          fi ;;
      esac
      note_not_wired "$_ga — not refreshed: stack «generic» has no npm toolchain getff placed, so --refresh skips it"
    done
    if [ -z "$_g40_drivable" ]; then
      note_not_wired "ESLint rules (eslint-rules-local/, its barrel and scripts/fences-fire-fixtures) — not refreshed: stack «generic» has no npm toolchain getff placed, so --refresh skips it"
    fi
  else
  # ── Scripts ─────────────────────────────────────────────
  echo "▶ Scripts → scripts/"
  for _pair in \
    "packages/core/audit-self/audit-ai-docs.sh:scripts/audit-ai-docs.sh" \
    "packages/core/probes/audit-r4.ts:scripts/audit-r4.ts" \
    "packages/core/audit-self/check-rule-globs.sh:scripts/check-rule-globs.sh" \
    "packages/core/audit-self/check-rule-enforced.sh:scripts/check-rule-enforced.sh" \
    "packages/core/audit-self/detect-r2-boundary.sh:scripts/detect-r2-boundary.sh" \
    "packages/core/audit-self/r2-na-marker.sh:scripts/r2-na-marker.sh" \
    "packages/core/audit-self/check-arch-boundaries.sh:scripts/check-arch-boundaries.sh" \
    "packages/core/audit-self/check-lintstaged-resolves.sh:scripts/check-lintstaged-resolves.sh" \
    "packages/core/audit-self/check-fences-fire.sh:scripts/check-fences-fire.sh" \
    "packages/core/audit-self/check-shields-up.sh:scripts/check-shields-up.sh" \
    "packages/core/audit-self/run-armed.sh:scripts/run-armed.sh" "packages/core/audit-self/prove-rules.mjs:scripts/prove-rules.mjs" \
    "packages/core/audit-self/check-ci-pins.sh:scripts/check-ci-pins.sh" \
    "packages/core/audit-self/check-doc-links.sh:scripts/check-doc-links.sh" \
    "packages/core/audit-self/check-zcode-mirror.sh:scripts/check-zcode-mirror.sh" \
    "packages/core/synthesizer/run-generated-rule-mutation.sh:scripts/run-generated-rule-mutation.sh" \
    "packages/core/synthesizer/run-rule-tests-firing.sh:scripts/run-rule-tests-firing.sh" \
    "packages/core/audit-self/pre-merge-local.sh:scripts/pre-merge-local.sh" \
    "packages/core/audit-self/ci-available-probe.sh:scripts/ci-available-probe.sh"; do
    _s="${_pair%%:*}"; _d="${_pair##*:}"
    refresh_safe "$PKG_ROOT/$_s" "$PROJECT_ROOT/$_d"
    case "$_d" in
      *.sh) if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$PROJECT_ROOT/$_d" ]; then
              chmod_safe +x "$PROJECT_ROOT/$_d" 2>/dev/null || true; fi ;;
    esac
  done
  # P2 C2: the refreshed pre-push hook reads the record through scripts/run-armed.sh (just delivered);
  # record_unrun_checks writes it after the package.json merge below, which can add a check script.
  # #931: scripts/run-mutation.sh is monorepo-conditional — setup.d/40-configs.sh only copy_safe's
  # it inside the per-workspace (multi-stack) branch, never on the flat/single-stack branch. Guard
  # the refresh with the SAME signal 40-configs.sh uses to decide whether to enter that branch
  # (_resolve_workspace_stacks non-empty, lib.sh) so a flat-install consumer's --refresh doesn't
  # plant an orphaned wrapper script it never had. Closes refresh-covers-full-delivery.test.sh.
  if [ -n "$(_resolve_workspace_stacks "$PROJECT_ROOT")" ]; then
    _rm_dst="$PROJECT_ROOT/scripts/run-mutation.sh"
    refresh_safe "$PKG_ROOT/templates/ts-server/run-mutation.sh.tmpl" "$_rm_dst"
    if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_rm_dst" ]; then
      chmod_safe +x "$_rm_dst" 2>/dev/null || true
    fi
  fi
  if [ "$STACK" = "react-next" ]; then
    _rn_src="$PKG_ROOT/packages/preset-next-15-canonical/audit-self/audit-ai-docs.react-next.sh"
    _rn_dst="$PROJECT_ROOT/scripts/audit-ai-docs.react-next.sh"
    refresh_safe "$_rn_src" "$_rn_dst"
    if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_rn_dst" ]; then
      chmod_safe +x "$_rn_dst" 2>/dev/null || true
    fi
  fi
  if [ "$STACK" = "react-spa" ]; then
    _rs_src="$PKG_ROOT/packages/preset-react-spa/audit-self/audit-ai-docs.react-spa.sh"
    _rs_dst="$PROJECT_ROOT/scripts/audit-ai-docs.react-spa.sh"
    refresh_safe "$_rs_src" "$_rs_dst"
    if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_rs_dst" ]; then
      chmod_safe +x "$_rs_dst" 2>/dev/null || true
    fi
  fi
  if [ "$STACK" = "react-native" ]; then
    _rnat_src="$PKG_ROOT/packages/preset-react-native/audit-self/audit-ai-docs.react-native.sh"
    _rnat_dst="$PROJECT_ROOT/scripts/audit-ai-docs.react-native.sh"
    refresh_safe "$_rnat_src" "$_rnat_dst"
    if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_rnat_dst" ]; then
      chmod_safe +x "$_rnat_dst" 2>/dev/null || true
    fi
  fi

  # ── Core hook (prebuilt pre-push bundle) ────────────────
  # The TS-core pre-push hook ships as ONE prebuilt .mjs (scripts/build-runtime-bundles.mjs;
  # delivery site setup.d/50-hooks.sh) that plain `node` runs. Earlier versions shipped
  # pre-push.ts + its import graph + the packages/core/eslint-rules barrel + a hooks-scoped
  # {"type":"module"} marker (#735, GH #532/#635). In a project that owns its eslint.config /
  # tsconfig those .ts files are linted and type-checked as the project's own code and keep lint,
  # typecheck and build RED — so a copy left by a prior delivery is reported, never refreshed and
  # never deleted (the installer never deletes consumer-tree files; same shape as the
  # check-ask-files.sh ORPHAN above). The report is read-only, so it prints identically under
  # --dry-run.
  echo "▶ Core hook (prebuilt) → packages/core/hooks/pre-push.bundle.mjs"
  refresh_safe "$PKG_ROOT/packages/core/hooks/pre-push.bundle.mjs" \
               "$PROJECT_ROOT/packages/core/hooks/pre-push.bundle.mjs"
  _stale_hook_src=""
  for _stale in \
    packages/core/hooks/pre-push.ts \
    packages/core/hooks/utils/run-check.ts \
    packages/core/hooks/utils/git.ts \
    packages/core/hooks/checks/prior-art.ts \
    packages/core/hooks/checks/s17.ts \
    packages/core/hooks/checks/docs-card.ts \
    packages/core/hooks/checks/unpinned-tool-install.ts \
    packages/core/hooks/checks/guard-liveness.ts \
    packages/core/hooks/checks/cmd-script-liveness.ts \
    packages/core/hooks/package.json \
    packages/core/eslint-rules/index.ts \
    packages/core/eslint-rules/no-unsafe-zod-parse.ts \
    packages/core/eslint-rules/no-direct-time-randomness.ts \
    packages/core/eslint-rules/require-otel-span.ts \
    packages/core/eslint-rules/restricted-syntax-audit-exempt.ts; do
    [ -e "$PROJECT_ROOT/$_stale" ] && _stale_hook_src="$_stale_hook_src $_stale"
  done
  if [ -n "$_stale_hook_src" ]; then
    echo "  ⚠ ORPHAN: the pre-push hook now ships as packages/core/hooks/pre-push.bundle.mjs — these copies from a PRIOR installer version are no longer used:"
    for _stale in $_stale_hook_src; do echo "      $_stale"; done
    echo "    Your own eslint and tsc check them as project code (TS5097, unresolved imports). They are left in place, because the installer never deletes files in the project."
  fi

  # ── Custom ESLint rules plugin → eslint-rules-local/ (#869-class: framework-owned) ──
  # 40-configs.sh copy_safe's framework-authored rules into eslint-rules-local/ as PRE-COMPILED
  # .mjs + .d.ts + .ts (fix #752): the CORE rules (always) PLUS the stack's PRESET rules
  # (react-next → no-server-imports-in-client; react-spa → require-error-boundary). All are
  # framework-namespace files a consumer never owns (setup.d/lib.sh:2313). A rule-logic fix must reach a
  # brownfield consumer non-destructively; copy_safe skip-if-exists cannot deliver it. Iterate the
  # SAME source dirs (core + per-stack presets) the _copy_rule delivery loops in 40-configs.sh iterate
  # so the refresh set tracks delivery — the refresh-covers-full-delivery gate Check 3 enforces this
  # source-dir parity (a core-only refresh silently stranded preset rules on react-next/react-spa
  # consumers before this — the exact #869 class, verified live).
  echo "▶ Custom ESLint rules → eslint-rules-local/"
  _rule_dirs="packages/core/eslint-rules"
  if [ "$STACK" = "react-next" ]; then _rule_dirs="$_rule_dirs packages/preset-next-15-canonical/eslint-rules"; fi
  for _rdir in $_rule_dirs; do
    for _rl in "$PKG_ROOT/$_rdir"/*.ts; do
      case "$_rl" in
        *.test.ts|*.d.ts|*/index.ts) continue ;;
      esac
      [ -e "$_rl" ] || continue   # empty-glob guard (nullglob off → literal *.ts)
      _rlstem="${_rl%.ts}"; _rlbn="$(basename "$_rlstem")"
      refresh_safe "$_rl" "$PROJECT_ROOT/eslint-rules-local/$_rlbn.ts"
      [ -f "$_rlstem.mjs" ]  && refresh_safe "$_rlstem.mjs"  "$PROJECT_ROOT/eslint-rules-local/$_rlbn.mjs"
      [ -f "$_rlstem.d.ts" ] && refresh_safe "$_rlstem.d.ts" "$PROJECT_ROOT/eslint-rules-local/$_rlbn.d.ts"
    done
  done

  # ── fences-fire fixtures (directory payload) → scripts/ (#873) ──
  # Directory payload: refresh_safe now replaces (not nests) an existing dir (setup.d/lib.sh, #873).
  # CONSUMER-EXTENSIBLE destination (declared 2026-09-06, ledger L-4f): a consumer may add their own
  # <name>.{bad,good}.<ext> + <name>.manifest.json triple here — check-fences-fire.sh enumerates the
  # dir by mask, not by an allowlist, so a consumer fixture is probed like a shipped one (its header
  # is the consumer-facing statement). Hence the 2-arg (shared-ownership) form is deliberate and
  # `framework-exclusive` MUST NOT be added: it would delete the consumer's own fixtures, and unlike
  # .getff/astgrep-rules there is no durable home to rebuild this dir from. The cost is that residue
  # of a prior getff version is equally unattributable and survives; _refresh_dir_payload names every
  # such file instead (ledger L-4b/L-4c). Whole-dir ownership: scripts/fences-fire-fixtures.override.md.
  refresh_safe "$PKG_ROOT/packages/core/audit-self/fixtures/fences-fire" "$PROJECT_ROOT/scripts/fences-fire-fixtures"

  # ── Regenerate the eslint-rules-local barrel + prune stack-absent fixtures (#876) ──
  # do_refresh re-delivers individual rule files above but the GENERATED index.mjs barrel would keep
  # its old import list → a newly-shipped rule lands unregistered. Regenerate from the on-disk rule
  # set (matches whatever this stack's refresh loop just delivered). Runs AFTER the fixtures refresh
  # so the #838 prune inside the helper sees the freshly-delivered fixtures. SSOT helper (setup.d/lib.sh).
  # #882 (fixed): --refresh with a DIFFERENT stack than the original install used to leave a PRIOR
  # stack's preset rule stranded on disk, silently re-registered into the regenerated barrel. Fixed
  # inside generate_eslint_barrel() itself (setup.d/lib.sh) — it now prunes any eslint-rules-local/*.ts
  # not valid for the CURRENT $STACK before generating barrel content, so this call covers both the
  # --force and --refresh paths without any change needed here.
  generate_eslint_barrel

  # ── ESLint wiring: R2 + getff's rules into the configs (refresh sweep G4) ──
  # The install's three passes (setup.d/eslint-wire.sh), in the install's order, after the rule files
  # and the barrel above are current: R2's boundary globs into getff's own root config, getff's rules
  # (synth-wire, live-research snippet) into root and workspace configs, R2 into per-package and
  # per-workspace configs. A config getff placed and nobody edited is written as on the install; one
  # the consumer owns gets additions only, its original kept at .ai-factory/before-getff/; whatever
  # cannot land (no ts-morph in node_modules — refresh installs none) is named in NOT wired. Before
  # this, a fix to any of the three reached fresh installs only (#1881, #1884).
  _GETFF_RUN="this --refresh"
  # shellcheck source=setup.d/eslint-wire.sh
  source "$PKG_ROOT/setup.d/eslint-wire.sh"
  eslint_wire_r2_root
  eslint_wire_synth
  eslint_wire_r2_configs

  _fb_src="$PKG_ROOT/packages/core/hooks/pre-push.fallback.sh"
  _fb_dst="$PROJECT_ROOT/packages/core/hooks/pre-push.fallback.sh"
  refresh_safe "$_fb_src" "$_fb_dst"
  if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$_fb_dst" ]; then
    chmod_safe +x "$_fb_dst" 2>/dev/null || true
  fi

  # ── Husky hook dispatchers → .husky/ (#869-class: framework-owned) ──
  # 50-hooks.sh:70-71 copy_safe's these framework-authored dispatchers into .husky/ (skip-if-
  # exists). They are NOT consumer config — husky-pre-push.sh is "the TS-core dispatcher shipped
  # by install.sh". Its routing changes with the hook it starts (a tsx-ESM probe for pre-push.ts,
  # #636/#638; plain `node` for pre-push.bundle.mjs since 2026-09-28), and a brownfield consumer
  # whose .husky/pre-push predates such a change can only receive it non-destructively via
  # --refresh — copy_safe never updates it. refresh_safe honours a sibling
  # .husky/pre-push.override.md for a consumer that has taken Layer-3 ownership.
  # LITERAL destinations (not a loop var): the delivery in 50-hooks.sh names these two files
  # literally, so the refresh must too — a per-file refresh-completeness gate can only exact-match
  # a literal against a literal (a collapsed .husky/ namespace target would let a future
  # literally-delivered .husky/* file slip through refresh undetected).
  echo "▶ Husky hooks → .husky/"
  refresh_safe "$PKG_ROOT/packages/core/templates/shared/husky-pre-commit.sh" "$PROJECT_ROOT/.husky/pre-commit"
  refresh_safe "$PKG_ROOT/packages/core/templates/shared/husky-pre-push.sh"   "$PROJECT_ROOT/.husky/pre-push"
  if [ "$DRY_RUN" != "--dry-run" ]; then
    chmod_safe +x "$PROJECT_ROOT/.husky/pre-commit" "$PROJECT_ROOT/.husky/pre-push" 2>/dev/null || true
  fi
  # Refresh sweep G2: the dispatchers above run only while core.hooksPath points at .husky. The
  # install sets it (setup.d/50-hooks.sh); a consumer whose setting was lost (a re-clone keeps no
  # git config) got fresh hook files that git never called. Same function, same blocker: a hook
  # setup the consumer owns is kept and named in the NOT wired summary.
  activate_husky_hookspath

  # ── Prettier ignore (managed block) — #890 ──────────────
  # The static .prettierignore template's managed block ships via merge_prettierignore (40-configs.sh)
  # on the --full path only. do_refresh MUST also deliver it, else a new shipped ignore pattern (e.g.
  # #889's .ai-factory/ARCHITECTURE.*.md) never reaches an already-installed consumer without --force
  # — the #869 "refresh omits a --full-delivered artefact" class, on the merge-delivered surface.
  # merge_prettierignore is genuinely idempotent (#890 fix): it inserts only missing patterns into the
  # existing block (single block preserved). Honour a sibling .prettierignore.override.md (Layer-3
  # consumer ownership), mirroring refresh_safe's .override.md handling.
  echo "▶ Prettier ignore → .prettierignore"
  if [ -e "$PROJECT_ROOT/.prettierignore.override.md" ]; then
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would skip: .prettierignore (.override.md — consumer-owned)"
    else
      echo "  ⊝ .prettierignore (.override.md — consumer-owned, keeping)"
    fi
  else
    merge_prettierignore "$PKG_ROOT/packages/core/templates/shared/.prettierignore" "$PROJECT_ROOT/.prettierignore"
  fi
  fi  # end of the npm-bound arms (P2 G1)

  # ── .ai-factory SoT pair (DESCRIPTION.md + ARCHITECTURE.md) → .ai-factory/ (#949) ──
  # AGENTS.md points the very first agent session at .ai-factory/DESCRIPTION.md + ARCHITECTURE.md.
  # The --full path materializes them (setup.d/30-templates.sh); a brownfield consumer whose install
  # predates that feature has DANGLING references until they run --refresh. copy_safe (no-clobber)
  # semantics — NOT refresh_safe — because these are consumer-EDITABLE content docs: a fresh install
  # that never wrote them (or a consumer who deleted one) gets the starter, but an edited
  # DESCRIPTION.md/ARCHITECTURE.md is NEVER overwritten (copy_safe skips-if-exists). $STACK is always
  # resolved on the --refresh path (install.sh stack inference defaults to ts-server), so the arch
  # variant is chosen, never guessed. SSOT helpers (arch_sot_src_for_stack / rewrite_arch_sot_header,
  # setup.d/lib.sh) shared with the --full delivery so the two paths cannot diverge.
  echo "▶ .ai-factory SoT → .ai-factory/"
  copy_safe "$PKG_ROOT/packages/core/templates/shared/DESCRIPTION.template.md" "$PROJECT_ROOT/.ai-factory/DESCRIPTION.md"
  # P2 G1: generic has no stack architecture (setup.d/30-templates.sh places none) — same line here.
  if [ "$STACK" = "generic" ]; then
    note_not_wired ".ai-factory/ARCHITECTURE.md — not refreshed: stack «generic» has no getff preset, the agent drafts it for your stack"
  else
  _arch_sot_src="$(arch_sot_src_for_stack)"
  _arch_sot_dst="$PROJECT_ROOT/.ai-factory/ARCHITECTURE.md"
  _arch_sot_existed=0; [ -e "$_arch_sot_dst" ] && _arch_sot_existed=1
  # arch-header parity (W1-A review MAJOR 1): rewrite_arch_sot_header below post-processes
  # freshly-written copies, so the divergence guard must compare against the REWRITTEN bytes.
  copy_safe "$_arch_sot_src" "$_arch_sot_dst" arch-header
  rewrite_arch_sot_header "$_arch_sot_dst" "$_arch_sot_existed"
  fi

  # ── tier-home doc (env+ profiles; beta-delivery-ux S3) — #869 refresh parity ──
  # Framework-owned: refresh must re-deliver fixes, and it must not create the doc on core.
  # Same uniform gate as the arms above (#1334 follow-through): the delivery site's own
  # predicate — setup.d/30-templates.sh:125 gates on env | factory, with no WITH_AIF_SUITE
  # clause, so this mirror has none either — OR presence. Before this stage the arm was
  # presence-ONLY, which made `--refresh --profile env` deepen some arms and not others (the
  # «each arm decides for itself» state INSTALL-FOR-AI.md had to describe in a paragraph).
  if [ "${PROFILE:-core}" = "env" ] || [ "${PROFILE:-core}" = "factory" ] \
    || [ -e "$PROJECT_ROOT/.ai-factory/tier-home.md" ]; then
    refresh_safe "$PKG_ROOT/packages/core/templates/shared/tier-home.md" "$PROJECT_ROOT/.ai-factory/tier-home.md"
  fi

  # ── AI Usage Guide (every depth; beta-ai-docs-agnosticism S1) — refresh parity ──
  # Framework-owned: refresh must re-deliver fixes, and its §2 First Steps renders from an SSOT
  # that moves, so a brownfield consumer stuck on an old copy would follow stale steps.
  refresh_safe "$PKG_ROOT/packages/core/templates/shared/AI-USAGE-GUIDE.md" "$PROJECT_ROOT/.ai-factory/AI-USAGE-GUIDE.md"

  # ── Handoff group (env depth; setup.d/10-skills.sh §1k) — #869 refresh parity ──
  # Same uniform gate as the other depth-gated arms: the delivery site's own profile predicate
  # (env | factory | WITH_AIF_SUITE) OR presence on disk (an earlier env install).
  if [ "${PROFILE:-core}" = "env" ] || [ "${PROFILE:-core}" = "factory" ] || [ -n "${WITH_AIF_SUITE:-}" ] \
     || [ -f "$PROJECT_ROOT/.claude/hooks/precompact-residue.sh" ]; then
    for _hg in precompact-residue inject-handoff-on-compact; do
      # shellcheck disable=SC2031  # false positive: lib.sh assigns GETFF_HOOK_SOURCE at top level
      # (never in a subshell); shellcheck 0.9.0 and 0.11.0 both mis-attribute this loop's reads.
      [ -f "${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/$_hg.sh" ] || continue
      # shellcheck disable=SC2031  # same false positive as above
      refresh_safe "${GETFF_HOOK_SOURCE:-$PKG_ROOT/.claude/hooks}/$_hg.sh" "$PROJECT_ROOT/.claude/hooks/$_hg.sh"
      if [ "$DRY_RUN" != "--dry-run" ] && [ -f "$PROJECT_ROOT/.claude/hooks/$_hg.sh" ]; then chmod_safe +x "$PROJECT_ROOT/.claude/hooks/$_hg.sh" 2>/dev/null || true; fi
    done
    if [ "$DRY_RUN" != "--dry-run" ]; then
      register_cc_hook "$PROJECT_ROOT/.claude/settings.json" "PreCompact" 'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/precompact-residue.sh"' "precompact-residue"
      register_cc_hook "$PROJECT_ROOT/.claude/settings.json" "SessionStart" 'bash "$CLAUDE_PROJECT_DIR/.claude/hooks/inject-handoff-on-compact.sh"' "inject-handoff-on-compact" "compact"
      handoff_ignore_local "$PROJECT_ROOT"
    fi
  fi

  # ── Skill-context overrides (derived from SHIPPED_DOCS — cannot drift) ──
  echo "▶ Skill-context → .ai-factory/skill-context/"
  for _doc in "${SHIPPED_DOCS[@]}"; do
    case "$_doc" in
      packages/core/templates/shared/skill-context/*/SKILL.md)
        _sc="${_doc#packages/core/templates/shared/skill-context/}"; _sc="${_sc%/SKILL.md}"
        # F7 companion split (skill-context arm) — parity with setup.d/20-agents.sh §3c:
        # factory-only (or legacy --with-aif-suite escape), or present = prior opt-in.
        if [ "$_sc" = "aif-orchestrator-discipline" ] && [ "${PROFILE:-core}" != "factory" ] \
          && [ -z "${WITH_AIF_SUITE:-}" ] \
          && [ ! -e "$PROJECT_ROOT/.ai-factory/skill-context/$_sc/SKILL.md" ]; then continue; fi
        install_skill_context "$PKG_ROOT/$_doc" "$PROJECT_ROOT/.ai-factory/skill-context/$_sc/SKILL.md" ;;  # co-owned with /aif-evolve: getff's fenced block only (lib.sh)
    esac
  done

  # ── package.json scripts (add-if-missing) — refresh sweep G5 ──
  # The install merges the canonical scripts (setup.d/70-deps.sh §7), so a script a newer getff
  # ships (a new check:* gate, say) reached fresh installs only. Refresh mode adds scripts alone:
  # a devDependency with no install breaks the lockfile, so a missing one is named instead.
  # Stack «generic» gets none of them at install (setup.d/70-deps.sh returns before the merge), so
  # the refresh adds none either. The drivable subset's `validate` runs scripts/run-armed.sh (R1
  # refreshes it); a plain generic never gets it — the generic arm of «Scripts» above names that
  # skip as NOT wired.
  # The record follows the merge: a check script it just added must be listed before validate or a
  # hook runs it (run-armed.sh runs a command its record does not list).
  if [ "$STACK" = "generic" ]; then
    # REWORK-LINT-SCOPE (rev-2 §2.1): the drivable generic refresh upserts ONLY the own lint
    # line. Scope BOTH enumerator arrays around the existing helper (zero new code paths):
    # project_check_scripts (lib.sh) then sees just `lint`, project_hook_checks (lib.sh) sees
    # nothing — so no build/test/typecheck script and no hook check is ever enumerated, added,
    # probed or armed here. merge_canonical_scripts stays skipped (no package.json scripts are
    # placed on generic). `${arr[@]+…}` guards = bash-3.2-safe empty-array expansion under set -u.
    if [ -n "${_g40_drivable:-}" ]; then
      # shellcheck disable=SC2031  # arrays are init'd caller-scope (lib.sh sourced top-level at install.sh:61) and scoped below; the flag is bridge-guided.sh's isolated lib.sh re-load
      _ru_pc=(${PROJECT_CHECKS[@]+"${PROJECT_CHECKS[@]}"}) _ru_phc=(${PROJECT_HOOK_CHECKS[@]+"${PROJECT_HOOK_CHECKS[@]}"})
      PROJECT_CHECKS=(lint) PROJECT_HOOK_CHECKS=()
      record_unrun_checks
      PROJECT_CHECKS=(${_ru_pc[@]+"${_ru_pc[@]}"}) PROJECT_HOOK_CHECKS=(${_ru_phc[@]+"${_ru_phc[@]}"})
    fi
  else
    merge_canonical_scripts refresh; record_unrun_checks
  fi

  # ── CI gates a kept workflow lacks (report only) — refresh sweep G6 ──
  # The install names these (setup.d/60-ci.sh §6c) and wires them only on --wire-ci or a yes at its
  # prompt. A refresh never edits the workflow — it is the consumer's (INSTALL-FOR-AI.md) — but a
  # gate a newer getff ships, or one the workflow lost, is named with the reason (Q4.7).
  if [ "$DRY_RUN" != "--dry-run" ] && [ -d "$PROJECT_ROOT/.github/workflows" ]; then
    echo "▶ CI gates → .github/workflows/ (report only)"
    _aif_missing=(); _aif_steps=(); _aif_cmds=()
    ci_gate_detect
    _ci_has_wf=""
    for _wf in "$PROJECT_ROOT/.github/workflows/"*.yml "$PROJECT_ROOT/.github/workflows/"*.yaml; do
      [ -f "$_wf" ] && { _ci_has_wf=1; break; }
    done
    if [ "${#_aif_missing[@]}" -eq 0 ]; then
      echo "  ✓ every installed rule-enforcement gate runs in a workflow"
    fi
    for _i in "${!_aif_missing[@]}"; do
      if [ -n "$_ci_has_wf" ]; then
        note_not_wired "CI gate ${_aif_missing[$_i]} — not in your .github/workflows/ (step: ${_aif_steps[$_i]#- }): the workflow is your own, and --refresh does not edit it (getff edits a workflow only on --wire-ci or a yes at the install prompt)"
      else
        note_not_wired "CI gate ${_aif_missing[$_i]} — runs in no CI job (step: ${_aif_steps[$_i]#- }): no workflow exists under .github/workflows/, and --refresh places none"
      fi
    done
    unset _ci_has_wf _i
  fi

  # ── context7 + kind=mcp companions (--full only) — refresh sweep G3/G9 ──
  # The install layer itself, sourced as the install sources it: it returns at once unless --full,
  # adds context7 to .mcp.json additively (an existing entry is kept), and runs each kind=mcp
  # manifest row through companion_step — detect first, and a machine-global row still needs
  # --global (engine.sh). Operator decision 2026-09-29: `--refresh --full` runs what `--full` on
  # the install runs; a bare --refresh runs none of it, so a refresh never deepens a project.
  if [ -n "${FULL:-}" ]; then echo "▶ MCP → .mcp.json + kind=mcp companions (--full)"; fi
  # shellcheck source=setup.d/05-mcp.sh
  source "$PKG_ROOT/setup.d/05-mcp.sh"

  # consumer-refresh-integrity R1: persist the delivery baseline now that every refresh arm
  # (and its post-copy transforms — the guard hashes FINAL on-disk bytes, see setup.d/lib.sh)
  # has run. Fail-open: a failed flush never fails the refresh.
  install_portable_bindings
  refresh_baseline_flush

  echo ""
  if [ "$DRY_RUN" = "--dry-run" ]; then
    echo "✅ Dry-run complete (--refresh preview). Nothing was written."
    echo "   Without --dry-run the refresh writes the above; --force also overwrites consumer files."
  else
    echo "✅ Framework artefacts refreshed."
    echo "   Consumer-owned files (AGENTS.md, RULES.md, your CI workflows, etc.) were not rewritten; getff's own"
    echo "   entries in them (eslint config blocks, package.json scripts, hook registrations) were added where missing."
    echo "   Files with a sibling .override.md were also preserved."
  fi
}

# ─── --refresh early-exit: run refresh then stop (skip the full install flow) ──
if [ -n "$REFRESH" ]; then
  do_refresh
  # do_refresh exits before 99-finalize, so it prints its own NOT-wired summary (Q4.7): the
  # runtime-bridge wiring on the vendor arm records its gaps with note_not_wired. Its eslint wiring
  # can insert getff's block into the consumer's own configs, so that list is printed here too.
  print_getff_added
  print_not_wired
  exit 0
fi

# ─── Shared globals (O2): initialized here before sourcing layers so every
# layer writes into the dispatcher's own shell scope (not a subshell). ────────
_r2_verdict=""
DEPS_INSTALLED=""
DEVDEPS=""

# ─── Source numbered layers in lexicographic order ───────────────────────────
# Dispatcher style = directory-glob loop (§4d-7 pre-resolved).
# Each layer is sourced (not exec'd) so mutations to SKIPPED/_r2_verdict/
# DEPS_INSTALLED persist back into this scope.
for f in "$PKG_ROOT"/setup.d/[0-9]*.sh; do
  # shellcheck source=/dev/null
  source "$f"
done

# ─── aif-handoff guided install (beta-delivery-ux S4, spec §4 A1) ────────────
# Under PROFILE=factory (or legacy --with-aif-suite), offer the consented guided INSTALL
# for the aif-handoff runtime. The helper mirrors setup.d/bridge-guided.sh's shape: detect-first
# (bridge_diagnose), consented docker-compose install, decline → graceful env-level degradation.
# Gating matches setup.d/10-skills.sh:179 exactly (PROFILE=factory OR WITH_AIF_SUITE set).
# Runs AFTER the setup.d layer loop so RUNTIME_BRIDGE_AIF_URL is in scope + all layers shipped.
if [ "${PROFILE:-core}" = "factory" ] || [ -n "${WITH_AIF_SUITE:-}" ]; then
  echo "▶ aif-handoff guided install (profile=factory)"
  if [ ! -f "$PKG_ROOT/setup.d/aif-handoff-guided-install.sh" ]; then
    # Consumer install payload may not include this helper (e.g. core-only checkout refreshed
    # with --profile factory but the helper file was not in the original payload). Graceful skip.
    # It runs after 99-finalize printed the NOT-wired summary, so the gap is printed in place (Q4.7).
    echo "  ⚠ NOT wired: aif-handoff — not installed: setup.d/aif-handoff-guided-install.sh is not in this getff checkout, so the guided install did not run"
  elif [ "$DRY_RUN" = "--dry-run" ]; then
    # ledger A1-3: the helper clones a repo and starts containers on consent. 99-finalize has
    # already printed "Dry-run complete. Nothing was written." by now, so a --dry-run that
    # spawns it makes that banner false. Preview instead of spawning.
    echo "  [dry-run] would run setup.d/aif-handoff-guided-install.sh: probe the aif-handoff"
    echo "  [dry-run] runtime and, only on explicit consent, clone it + \`docker compose up -d\`"
    echo "  [dry-run] nothing cloned, no containers started"
  else
    # The helper is a SEPARATE `bash` process, so DRY_RUN/FULL are invisible to it unless
    # exported (ledger A1-3: only PROFILE and GETFF_TOOLCHAIN* were, so the child could not
    # self-gate and blocked on its [y/N] prompt at a TTY under `./setup -y`, contradicting
    # ./setup's documented never-prompt contract). GETFF_DRY_RUN is exported too so a helper
    # invoked directly honours the same gate.
    GETFF_DRY_RUN="$DRY_RUN"
    GETFF_NONINTERACTIVE=""
    if [ -n "$FULL" ]; then GETFF_NONINTERACTIVE="1"; fi
    export GETFF_DRY_RUN GETFF_NONINTERACTIVE
    bash "$PKG_ROOT/setup.d/aif-handoff-guided-install.sh" || true
  fi
fi

# ─── consumer-refresh-integrity R1 — persist the delivery baseline ────────────
# Every copy_safe/refresh_safe delivery staged its dst (setup.d/lib.sh); hash the FINAL
# on-disk bytes into $PROJECT_ROOT/.ai-factory/refresh-baseline.json so the next --refresh
# can tell a consumer edit from a pristine delivery (warn + preserve, never refuse — issue
# 1481). Runs after ALL layers + post-delivery transforms. Fail-open: a missing jq or an
# unwritable .ai-factory/ degrades to a one-line note, never a failed install.
refresh_baseline_flush
