#!/usr/bin/env bash
# setup.d/lib.sh — Helper SSOT for the install.sh dispatcher.
#
# Extracted byte-faithfully from install.sh (S0 lib rows L38-512).
# Sourced by install.sh BEFORE the INSTALL_SH_LIB_ONLY guard so that
# `INSTALL_SH_LIB_ONLY=1 source install.sh` exposes ALL helpers.
#
# O1 fix: the INSTALL_SH_LIB_ONLY guard is at the END of this file (after all
# helpers are defined), so `INSTALL_SH_LIB_ONLY=1 source setup.d/lib.sh`
# also exposes all helpers (used by tests/install-sh/lib-helpers.test.sh).
#
# Public API (all helpers are in dispatcher scope after sourcing):
#   transform_internal_refs <file>
#   copy_safe <src> <dst>
#   refresh_safe <src> <dst>
#   refresh_baseline_stage <dst>            # consumer-refresh-integrity R1 — record a delivery
#   refresh_baseline_flush                  # R1 — write .ai-factory/refresh-baseline.json (fail-open)
#   refresh_baseline_diverged <dst> <src>   # R1 — 0 iff dst diverged from the baseline (if-guard only)
#   _pre_overwrite_guard <src> <dst> [transform] # W1-A (GH #1514/#1540) — divergence sweep before a
#                                              # destructive overwrite (copy_safe --force / tree replace)
#   deliver_getff_workflow <tpl-src> <dst>      # getff-honest-signals S4 — branch substitution
#   merge_prettierignore <src> <dst>
#   _prettierignore_in_skipped <needle>
#   ignore_shipped_configs
#   mkdir_safe <dir>
#   chmod_safe <mode> <file...>
#   detect_pm
#   _detect_stack_from_pkg
#   _workspace_pkg_dirs
#   _detect_stacks_per_workspace
#   _resolve_workspace_stacks
#   patch_stryker_package_manager
#   copy_skill_with_transform <slug>
#   refresh_skill_with_transform <slug>
#   generate_eslint_barrel
#
# Globals required from dispatcher scope (set before sourcing layers):
#   PKG_ROOT, PROJECT_ROOT, FORCE, DRY_RUN, SKIPPED, UPSTREAM_BLOB_URL
#
# @cc-only-rationale: sourced by install.sh dispatcher, not standalone
# S0 rows: L38-512, O1, O2
# @dual-pair: install-lib-helpers

# ── Constants (used by helpers below) ────────────────────────────────────────

# Repo-internal cross-refs (paths to docs/, packages/, README.md) get rewritten to
# GitHub blob URLs at install time. One source of truth: .claude/skills/<skill>/SKILL.md
# Override via env var if forking to a different repo.
UPSTREAM_BLOB_URL="${UPSTREAM_BLOB_URL:-https://github.com/artyhoo/getff/blob/main}"

# ── Skill-slug tier sets — SSOT for the install arm AND the refresh arm (#1312) ──────────────
# The `.claude/skills/` payload splits by install depth (F7 split, widened S5 2026-08-01):
#   CORE     — always shipped, consumer-facing, no aif-handoff runtime assumed.
#   ENV      — env+ contour surface (PROFILE=env|factory, or the legacy --with-aif-suite escape).
#   FACTORY  — AIF operator suite (PROFILE=factory or --with-aif-suite); presupposes the runtime.
# Both consumers read these constants: setup.d/10-skills.sh (install) and install.sh do_refresh
# (refresh). They used to hard-code a copy each and drifted three times — #1312 measured `arch`
# absent from every refresh loop, `rule-tests` announced-then-skipped, and
# `claude-glm-executor-handoff` present on the install arm only. One list per tier makes that
# class unrepresentable; tests/install-sh/refresh-covers-full-delivery.test.sh asserts both arms
# still READ them (and that no literal-slug loop reintroduces a third copy).
# Per-tier rationale (which skill sits at which depth, and why) stays in setup.d/10-skills.sh.
GETFF_SKILLS_CORE="template-audit ai-doc rule-research rule-tests"
GETFF_SKILLS_ENV="arch night-mode orchestrator pipeline reviewer"
GETFF_SKILLS_FACTORY="dispatcher aif-doctor harvest story claude-glm-executor-handoff intent"

PRETTIERIGNORE_BEGIN='# >>> rules-as-tests-aif (managed) >>>'
PRETTIERIGNORE_END='# <<< rules-as-tests-aif (managed) <<<'
PRETTIERIGNORE_CFG_BEGIN='# >>> rules-as-tests-aif shipped-configs (managed) >>>'
PRETTIERIGNORE_CFG_END='# <<< rules-as-tests-aif shipped-configs (managed) <<<'

# Consumer root AGENTS.md is CO-OWNED (spec C1 (b)): ai-factory generates and auto-updates it
# on consumer machines, so our contribution is a fenced section, never the whole file. These
# four constants are the SSOT for both delivery paths (setup.d/30-templates.sh npm lane +
# setup.d/45-python.sh python lane) — install_agents_md() below is the only caller, so the two
# lanes cannot drift (dual-implementation-discipline.md §7).
AGENTS_FENCE_SECTION='getff-framework'
AGENTS_FENCE_PLAN='packages/core/templates/shared/AGENTS.md.template'
# Case-(c) adopt sentinels — BOTH must match before an existing unfenced file is rewritten.
# Verified present in all 20 historical revisions of AGENTS.md.template (2026-08-08).
AGENTS_FENCE_SENTINEL_1='# AGENTS.md — context for AI coding agents'
AGENTS_FENCE_SENTINEL_2='.ai-factory/RULES.md'

# ── Helpers ───────────────────────────────────────────────────────────────────

# transform_internal_refs <markdown-file>
# Rewrites markdown links `](../../../{docs,packages}/...)`, `](../../../README.md...)`,
# and `.claude/rules/` refs (both the skill shape `](../../rules/...)` and the agent shape
# `](../.claude/rules/...)`) in-place to `](${UPSTREAM_BLOB_URL}/...)`. `.claude/rules/` is
# NOT shipped to consumers, so relative rules/ links dangle post-install — on the consumer's
# FIRST push, pre-push §8 (`lychee --offline` over changed *.md) went red on ~87 such links
# (flat-install smoke 2026-07-10). Leaves genuinely consumer-resolvable refs intact
# (e.g. `](../../hooks/...)` — tests/install-sh/transform-internal-refs.test.sh #5).
#
# S2 (2026-07-25) added `agents/`, `tests/`, and `.claude/orchestrator-prompts/` arms:
#   - agents/ refs from skill files land at the WRONG path on a consumer
#     (`<consumer>/agents/` vs shipped `.claude/agents/`); tests/ never ships.
#   - .claude/orchestrator-prompts/ is NEVER delivered to consumers — the only install
#     action is `mkdir_safe "$PROJECT_ROOT/.ai-factory/orchestrator-prompts"` at
#     setup.d/30-templates.sh:17 (note: `.ai-factory/`, not `.claude/`). A skill file
#     carrying ](../../orchestrator-prompts/aif-doctor-skill/kickoff.md) resolves to
#     `<consumer>/.claude/orchestrator-prompts/...` post-install — a path that does not
#     exist. Observed leaking from .claude/skills/aif-doctor/SKILL.md:30. cite:historical pre-extraction line at the recorded delivery incident
# scripts/ is INTENTIONALLY UNHANDLED — partially shipped (subset via 40-configs.sh),
# per-file ambiguity is a §4 park trigger (kickoff getff-honest-signals-s2). Extend only with a
# shipped-scripts allowlist if a future scripts/ ref to a non-shipped script re-breaks a push.
#
# 2026-07-25 added the agent-shape `.claude/skills/` arm: agents/*.md live at repo root, so
# in-repo they reach skills via ](../.claude/skills/...); shipped to `<consumer>/.claude/agents/`
# that same ref resolves to `<consumer>/.claude/.claude/skills/...` — a doubled segment that
# does not exist (lychee-shipped-md-offline RED on agents/fidelity-auditor.md:22 → dispatcher). cite:historical incident record of the 2026-07-25 lychee RED
# Blob URL, not a relative rewrite: the target skill may be absent (aif-suite–gated) — same
# verdict as the agents/ arm above.
# 2026-08-17 — six arms added after the lychee gate's population was widened from core to
# factory depth (tests/install-sh/lychee-shipped-md-offline.test.sh). Every one of these had
# been shipping dangling for as long as env/factory depth existed; none was reachable by the
# core-depth fixture, so all six were invisible. Measured at factory depth: 17 broken links.
#   - `CLAUDE.md` (10 of the 17 — the single biggest offender): the peer `README.md` arm above
#     has existed since the original fix, but CLAUDE.md was never added even though it is just
#     as absent from a consumer (install ships AGENTS.md, never CLAUDE.md — verified on the
#     fixture). Sources: arch ×7, dispatcher, pipeline, pipeline/references/mode-overrides.
#   - `.claude/orchestrator-prompts/` — the `.claude/`-PREFIXED shape. The 2026-07-25 arm below
#     only matches the bare `](../../orchestrator-prompts/` shape, so a ref written as
#     `](../../../.claude/orchestrator-prompts/…)` slipped past it untouched (vendor README:4).
#   - `.github/` — never shipped except `.github/workflows/` (verified: the factory fixture has
#     workflows/ only, no pull_request_template.md). Source: pipeline/SKILL.md:367.
# The last three are DELIBERATELY per-file, not blanket arms, because their parent directories
# are PARTIALLY shipped — a blanket arm would rewrite genuinely consumer-resolvable refs into
# blob URLs and lose in-repo navigability:
#   - `scripts/run-local-ci-sweep.sh` — this is the "shipped-scripts allowlist" the §park note
#     above anticipated ("Extend only with a shipped-scripts allowlist if a future scripts/ ref
#     to a non-shipped script re-breaks a push"). It re-broke the push; scripts/ IS partially
#     shipped, so only the proven-absent file is rewritten. Source: harvest/SKILL.md:21,23.
#   - `hooks/check-worker-dispatch-channel.sh` — the 2026-08-17 per-file hook allowlist was
#     superseded by the blanket `hooks/` arm (see the transform body): the consumer-delivery
#     materialization re-delivers canonical bytes at .zcode depths where NO hooks dir exists,
#     so a relative hooks/ link dangles somewhere for every spelling — the blob URL is the
#     only location-independent form. The blanket arm targets the canonical .agents/hooks/
#     path (the pre-materialization per-file arm pointed the same link at the stale
#     .claude/hooks/ blob path). Source: pipeline/SKILL.md:389 — the worker-dispatch bullet,
#     whose anchor was renamed to `#umbrella-execution-launch-without-operator` on that same line (2026-10-04 plain-words-recap-v2 D6).
# A fourth candidate was REJECTED rather than allowlisted: `](../reviewer/SKILL.md)` from
# arch/SKILL.md:138 also dangled, but rewriting it would have papered over the real defect. The
# sibling-skill shape is supposed to stay relative — «sibling-skill links stay relative (sibling
# ships too)», 10-skills.sh:146 — so a dangling sibling ref means the SIBLING IS MISSING, not
# that the ref is wrong. `reviewer` was in no tier list while arch (env tier) promised consumers
# that `/reviewer` loads it; the fix was to ship it at env, not to bend the link.
# Recurrence is now caught mechanically, not by review attention: the widened factory-depth
# fixture covers every shipped *.md, so the next unshipped-target ref fails the gate.
# Uses `-i.bak` for BSD-sed/GNU-sed portability, then removes the backup.
# Resolve only a file compatibility link whose final target belongs to the
# canonical common tree. Native consumer links to arbitrary locations stay owned
# by the consumer; neither a Markdown transform nor a refresh writes through them.
_canonical_link_target() {
  local file="$1" allow_package="${2:-}" target hops=0 base project package
  while [ -L "$file" ]; do
    hops=$((hops + 1)); [ "$hops" -le 32 ] || return 1
    target="$(readlink "$file")" || return 1
    case "$target" in /*) file="$target" ;; *) file="$(dirname "$file")/$target" ;; esac
  done
  base="$(cd "$(dirname "$file")" 2>/dev/null && pwd -P)" || return 1
  file="$base/$(basename "$file")"
  project=""; package=""
  if [ -d "${PROJECT_ROOT:-}/.agents" ]; then
    project="$(cd "$PROJECT_ROOT" && pwd -P)/.agents"
    case "$file" in "$project"/*) printf '%s\n' "$file"; return 0 ;; esac
  fi
  if [ -n "$allow_package" ] && [ -d "${PKG_ROOT:-}/.agents" ]; then
    package="$(cd "$PKG_ROOT" && pwd -P)/.agents"
    case "$file" in "$package"/*) printf '%s\n' "$file"; return 0 ;; esac
  fi
  return 1
}

transform_internal_refs() {
  local f="$1" resolved
  [ -f "$f" ] || return 0
  # BSD sed -i refuses symbolic links. Follow only our in-root common aliases;
  # an unrelated consumer link must never become an unintended write target.
  if [ -L "$f" ]; then
    if resolved="$(_canonical_link_target "$f" allow-package)"; then f="$resolved";
    else echo "  ⊝ $f (external or custom compatibility link — target left unchanged)"; return 0; fi
  fi
  # The last two procedures/hooks patterns cover canonical-relative intra-tree spellings
  # (../procedures/ from .agents/roles/*, ../../../hooks/ from .agents/procedures/*/
  # references/) that resolve ONLY at the canonical location: the materialized native
  # twins (.claude/**, .zcode/**) re-deliver the same bytes at depths where the sibling
  # does not exist (.claude/procedures/, .zcode/hooks/ are not delivered), so the relative
  # link dangles there and the whole-tree consumer lychee sweep REDs. Blob URL, per this
  # transform's doctrine for authored links a consumer location cannot resolve.
  sed -E -i.bak \
    -e "s#\]\((\.\./)+docs/#](${UPSTREAM_BLOB_URL}/docs/#g" \
    -e "s#\]\((\.\./)+packages/#](${UPSTREAM_BLOB_URL}/packages/#g" \
    -e "s#\]\((\.\./)+README\.md#](${UPSTREAM_BLOB_URL}/README.md#g" \
    -e "s#\]\((\.\./)+CLAUDE\.md#](${UPSTREAM_BLOB_URL}/CLAUDE.md#g" \
    -e "s#\]\((\.\./)+\.claude/rules/#](${UPSTREAM_BLOB_URL}/.claude/rules/#g" \
    -e "s#\]\((\.\./)+\.agents/rules/#](${UPSTREAM_BLOB_URL}/.agents/rules/#g" \
    -e "s#\]\((\.\./)+\.agents/procedures/#](${UPSTREAM_BLOB_URL}/.agents/procedures/#g" \
    -e "s#\]\((\.\./)+\.agents/roles/#](${UPSTREAM_BLOB_URL}/.agents/roles/#g" \
    -e "s#\]\((\.\./)+procedures/#](${UPSTREAM_BLOB_URL}/.agents/procedures/#g" \
    -e "s#\]\((\.\./)+hooks/#](${UPSTREAM_BLOB_URL}/.agents/hooks/#g" \
    -e "s#\]\((\.\./)+roles/#](${UPSTREAM_BLOB_URL}/.agents/roles/#g" \
    -e "s#\]\((\.\./)+\.agents/hooks/check-worker-dispatch-channel\.sh#](${UPSTREAM_BLOB_URL}/.agents/hooks/check-worker-dispatch-channel.sh#g" \
    -e "s#\]\((\.\./)+\.claude/skills/#](${UPSTREAM_BLOB_URL}/.claude/skills/#g" \
    -e "s#\]\((\.\./)+\.claude/orchestrator-prompts/#](${UPSTREAM_BLOB_URL}/.claude/orchestrator-prompts/#g" \
    -e "s#\]\((\.\./)+rules/#](${UPSTREAM_BLOB_URL}/.claude/rules/#g" \
    -e "s|\]\((\.\./)+install\.sh([#)])|](${UPSTREAM_BLOB_URL}/install.sh\2|g" \
    -e "s#\]\((\.\./)+agents/#](${UPSTREAM_BLOB_URL}/agents/#g" \
    -e "s#\]\((\.\./)+tests/#](${UPSTREAM_BLOB_URL}/tests/#g" \
    -e "s#\]\((\.\./)+orchestrator-prompts/#](${UPSTREAM_BLOB_URL}/.claude/orchestrator-prompts/#g" \
    -e "s#\]\((\.\./)+\.github/#](${UPSTREAM_BLOB_URL}/.github/#g" \
    -e "s#\]\((\.\./)+scripts/run-local-ci-sweep\.sh#](${UPSTREAM_BLOB_URL}/scripts/run-local-ci-sweep.sh#g" \
    "$f"
  rm -f "${f}.bak"
  # Factory procedures execute the same vendored CLI through the common installed core.
  # Rewrite only executable source paths; upstream documentation URLs retain provenance.
  if [ "${PROJECT_ROOT:-}" != "${PKG_ROOT:-}" ]; then
    # procedure_source selects the consumer owner; delivery publishes its public slug.
    # Scope the rename to invocation binding, preserving source attribution elsewhere.
    sed -E -i.bak \
      -e '/<!-- getff:common-invocation-binding -->/,/<!-- \/getff:common-invocation-binding -->/s#\.agents/procedures/tool-bootstrapping-consumer/SKILL\.md#.agents/procedures/tool-bootstrapping/SKILL.md#g' \
      -e 's#(^|[[:space:]"`])packages/runtime-bridge/src/#\1.agents/tools/runtime-bridge/src/#g' \
      -e 's#(^|[[:space:]"`])packages/runtime-bridge/scripts/bridge-health.sh#\1.agents/tools/runtime-bridge/scripts/bridge-health.sh#g' "$f"
    rm -f "${f}.bak"
  fi
}

# _transform_md_tree <tree-root>
# Rewrite repo-internal relative refs to upstream blob URLs in EVERY *.md under <tree-root>.
# transform_internal_refs is idempotent, so re-running this over an already-delivered tree is
# safe — that is what makes the same helper usable on both the install and the refresh path.
#
# The walk is NUL-delimited ON PURPOSE (ledger S-7): the copy this replaced used
# `find … -type f | read -r`, which silently skips any delivered path containing a newline, and
# it was the ONLY one of the seven copies that had diverged that way.
_transform_md_tree() {
  local _md
  while IFS= read -r -d '' _md; do
    transform_internal_refs "$_md"
  done < <(find "$1" -name '*.md' -type f -print0 2>/dev/null)
}

# _copy_tree_with_transform <src-dir> <dst-dir>
# SSOT for "wipe the destination, recopy the tree, rewrite shipped markdown refs" — the sequence
# that had been inlined SEVEN times (ledger S-7: setup.d/lib.sh ×3, setup.d/10-skills.sh ×2,
# setup.d/45-python.sh, install.sh) and had therefore already drifted. Wipe-and-recopy rather
# than merge is the deliberate skills/* idempotent pattern (10-skills.sh) and the twin of
# refresh_safe's #873 directory arm: `cp -r src dst` onto an existing dst NESTS instead of
# replacing. The transform pass is what keeps repo-internal relative refs from shipping dangling
# (see transform_internal_refs above; the 2026-08-17 CI incident, run 32022158836, was exactly a
# delivered README landing back at its untransformed source).
#
# NOT a delivery verb: it applies no ownership policy of its own — no skip-if-exists, no `.override.md`
# escape. Callers that owe the consumer an ownership decision go through copy_safe / refresh_safe /
# refresh_tree_with_transform; this helper is only the raw sequence those verbs and the fresh-install
# layers share. What it DOES owe (GH #1540, W1-A D4(a)): a read-side divergence pass before the wipe
# — the bare `rm -rf` it replaced destroyed a consumer-edited skill tree with no warning, no
# preserved copy and no baseline staging, which is exactly the issue-1481 defect class for the one
# payload shape the R1 guard never reached. The pass is policy-free in the Layer-3 sense only: an
# `.override.md` escape stays the CALLER's decision (refresh_skill_with_transform checks it before
# calling here; the install arm's skip-if-exists is likewise upstream).
_copy_tree_with_transform() {
  local src="$1" dst="$2"
  [ -d "$src" ] || return 0
  # GH #1540 (W1-A D4(a)/(c)): before wiping an existing tree, route every dst file through the
  # pre-overwrite divergence decision (setup.d/lib.sh, _pre_overwrite_guard): baseline entry
  # present + diverged → per-file ⚠ + preserved copy; no entry + diverged from the incoming
  # bytes → silent preserve, one aggregate line per run. `transform` makes the *.md comparison
  # run against the TRANSFORMED source — the bytes this helper is about to write, not the raw
  # repo bytes (see _pre_overwrite_guard). Read-only under --dry-run (callers gate it; the
  # wrapper verbs run it themselves in their dry-run preview arms).
  _pre_overwrite_guard "$src" "$dst" transform
  rm -rf "$dst"
  mkdir -p "$(dirname "$dst")"
  cp -rL "$src" "$dst"
  _transform_md_tree "$dst"
  # R1 (W1-A, GH #1540): stage the freshly delivered tree so the NEXT refresh finds baseline
  # entries for it. Without this, skill trees stayed «unknown» forever and the no-entry arm was
  # their only guard — the gap INSTALL-FOR-AI.md:482 used to document for skill dirs — cite:historical — quoted wording rewritten in place by the W2-E per-path refresh truth
  # (the gap itself was closed on the code side in critical-review wave 1 — see _preserve_unbaselined_copy).
  refresh_baseline_stage "$dst"
}

# refresh_tree_with_transform <src-dir> <dst-dir>
# refresh_safe for a DIRECTORY payload PLUS the shipped-markdown transform, as ONE verb.
#
# Ledger A1-1: do_refresh used to deliver .claude/vendor/runtime-bridge TWICE — first through
# refresh_safe (which honours the Layer-3 `.override.md` escape and the R1 divergence guard, and
# printed "⊝ … keeping"), then again through a policy-free `rm -rf`/`cp -r` arm for the same
# destination. A consumer who had claimed the tree saw "keeping" printed and their edits plus
# every consumer-only file under it deleted anyway, while the closing banner still promised that
# override files were preserved; `--dry-run` skipped only the second arm, so the preview showed
# a skip the real run did not honour. The second arm existed because refresh_safe alone does not
# transform. One verb removes that reason: the transform can no longer justify an unguarded
# second delivery of a destination the consumer may own.
#
# The transform runs only when this refresh actually WROTE: under `--dry-run` and under a
# Layer-3 override nothing was written, and rewriting refs inside a consumer-owned tree would be
# the same defect class in reverse.
refresh_tree_with_transform() {
  local src="$1" dst="$2"
  [ -d "$src" ] || return 0
  refresh_safe "$src" "$dst"
  if [ "$DRY_RUN" = "--dry-run" ]; then return 0; fi
  if [ -e "${dst%.md}.override.md" ]; then return 0; fi
  _transform_md_tree "$dst"
}

# ── consumer-refresh-integrity R1 — refresh-baseline manifest + divergence guard ──────────────
# Issue 1481 (casualties 1+3): --refresh overwrote consumer-modified files silently. A consumer
# has no upstream git history to diff against, so "previous upstream content" is recorded by the
# framework itself at delivery time (kickoff RI-2): every copy_safe/refresh_safe delivery stages
# its dst here, and the installer flushes the staged paths into
# $PROJECT_ROOT/.ai-factory/refresh-baseline.json (sha256 per delivered dst path, keys sorted,
# no timestamps — deterministic bytes, because the snapshot harness fingerprints this file).
#
# Guard (kickoff RI-1, warn + preserve, NEVER refuse): before a refresh_safe overwrite of a file
# whose sha256(dst) differs from BOTH the manifest entry AND sha256(src) → copy the diverged
# bytes to $PROJECT_ROOT/.ai-factory/refresh-conflicts/<basename>.<sha8> (sha8 = first 8 hex of
# the diverged dst bytes; NEVER a sibling of the live file — no same-name collisions), print a
# loud warning, then refresh anyway. A MISSING manifest entry means unknown → today's behaviour
# exactly: no divergence claim, no first-refresh spam on a pre-manifest consumer (T-CRI-B).
#
# Fail-open discipline (binding): a missing, unparsable or unreadable manifest, a missing jq or
# sha256 tool, an unwritable conflicts dir — each degrades to today's behaviour with a one-line
# note and NEVER fails the install/refresh (precedent: refresh_safe's source-gone → return 0).
#
# Two shape decisions (measured, not accidental):
#   - STAGE PATHS, HASH AT FLUSH. The manifest must record the bytes as SHIPPED, and callers
#     legitimately mutate a dst after copy_safe/refresh_safe returns (transform_internal_refs on
#     agents/skills, patch_stryker_package_manager, rewrite_arch_sot_header, the prettierignore
#     appends). Hashing at stage time would store pre-transform bytes and then flag every
#     transformed file as diverged on every refresh — first-refresh spam by construction.
#     Staging paths and hashing once at end-of-run captures the final on-disk bytes.
#   - PER FILE, INCLUDING INSIDE DIRECTORY PAYLOADS. A directory has no single sha256, so a
#     directory dst stages every regular file under it and the guard runs on those (ledger L-4).
#     The original shape staged nothing for a directory payload, which made «unknown» permanent
#     for every file inside one and left refresh_safe's directory arm free to `rm -rf` a
#     consumer's edits with no warning and no conflicts copy — issue 1481, guaranteed rather
#     than merely possible, for exactly the payloads the guard never covered.
#
# SCOPE: copy_safe/refresh_safe deliveries, PLUS (W1-A, GH #1514/#1540) the destructive-overwrite
# arms — copy_safe's --force write and the _copy_tree_with_transform tree replace (skills/* trees,
# the runtime-bridge vendor tree) — which now run the same per-file baseline decision via
# _pre_overwrite_guard before destroying bytes. Outside the mechanism: merge_fenced (section-scoped
# co-ownership replaces only the fenced body, so a whole-file baseline entry cannot apply) and the
# raw-cp vendor hook drop (single idempotent file, W-RI-1: generic, no special-casing of any pair
# entry).
REFRESH_BASELINE_STAGED=()
# Paths staged WEAKLY: recorded only if the manifest has no entry for them yet (ledger A1-2).
# copy_safe's skip-if-exists path uses this — a skipped file's bytes are evidence of what was
# delivered ONLY when nothing better is on record. Recording them strongly would let a consumer's
# own edit become the baseline on any plain re-install, which silences the guard for exactly the
# file the consumer cares about.
REFRESH_BASELINE_STAGED_WEAK=()
REFRESH_BASELINE_NOTE_SHOWN=""
# consumer-delivery-safety (W1-A D4(c), GH #1514/#1540): counters for the no-entry arm of the
# pre-overwrite guard — diverged files with NO baseline entry that a destructive overwrite
# preserved under .ai-factory/refresh-conflicts/. Reported as ONE aggregate line per run
# (_report_unbaselined_preserves, called from refresh_baseline_flush); NEVER per file.
REFRESH_CONFLICTS_UNBASELINED=0
REFRESH_CONFLICTS_UNBASELINED_FAILED=0
REFRESH_CONFLICTS_UNBASELINED_REPORTED=""

# _refresh_baseline_manifest — echo the consumer-local manifest path (never tracked, never a
# template; lives under the consumer's .ai-factory/ only).
_refresh_baseline_manifest() {
  printf '%s\n' "${PROJECT_ROOT:-.}/.ai-factory/refresh-baseline.json"
}

# _refresh_baseline_note <reason> — one-line fail-open note, at most ONCE per run (stderr: the
# read-side helpers run inside $(...) captures and stdout would pollute the captured value).
_refresh_baseline_note() {
  if [ -z "$REFRESH_BASELINE_NOTE_SHOWN" ]; then
    echo "  · refresh-baseline: $1 — divergence guard degraded to today's behaviour" >&2
    REFRESH_BASELINE_NOTE_SHOWN=1
  fi
}

# _hash256 <file> — portable sha256 (sha256sum | shasum -a 256; same ladder as the snapshot
# harness). Echoes the hex digest or fails (caller degrades).
_hash256() {
  local h
  if command -v sha256sum >/dev/null 2>&1; then
    h=$(sha256sum "$1" 2>/dev/null | awk '{print $1}')
  elif command -v shasum >/dev/null 2>&1; then
    h=$(shasum -a 256 "$1" 2>/dev/null | awk '{print $1}')
  else
    return 1
  fi
  [ -n "$h" ] || return 1
  printf '%s\n' "$h"
}

# refresh_baseline_stage <dst> — record a delivered dst for the end-of-run flush. Paths only
# (hashed at flush — see the section header); no-op under --dry-run.
#
# A DIRECTORY dst stages every file under it (ledger L-4). The original shape recorded regular
# files only, which is what left every directory payload — the fences-fire fixtures, the
# runtime-bridge vendor tree — outside the baseline entirely: with no manifest entry the
# divergence guard reads «unknown» for every file inside them, so a consumer edit could never be
# flagged, preserved, or previewed. Staging per file is what makes the guard reach the class,
# and it is the install path (copy_safe) that has to do it, or the guard is a whole refresh cycle
# late — the consumer's first `--refresh` after the edit is exactly the run that destroys it.
refresh_baseline_stage() {
  local p="$1" f
  if [ "${DRY_RUN:-}" = "--dry-run" ]; then return 0; fi
  if [ -f "$p" ]; then
    REFRESH_BASELINE_STAGED+=("$p")
  elif [ -d "$p" ]; then
    while IFS= read -r -d '' f; do
      REFRESH_BASELINE_STAGED+=("$f")
    done < <(find "$p" -type f -print0 2>/dev/null)
  fi
  return 0
}

# refresh_baseline_stage_weak_matching <src> <dst> — record a dst that this run did NOT write but
# found already in place (copy_safe's skip path). Same path-only, hash-at-flush contract; the flush
# lets any existing manifest entry win over these (ledger A1-2 — see REFRESH_BASELINE_STAGED_WEAK
# above). Limited to bytes getff itself delivered (critical-review S2-1/S2-2). A skipped dst is
# staged only where it is byte-identical to the incoming src: a FILE when `cmp` matches; a DIRECTORY file by file,
# each only when the same relative path under src matches. Anything else on disk is either the
# consumer's own file (it pre-dated the install) or a consumer edit — staging it made those bytes
# the «pristine framework» baseline, so `--force` overwrote them without a preserved copy and
# `--refresh` deleted consumer-added files inside a delivered directory as framework residue.
# Unstaged = no manifest entry = «unknown»: every overwrite path then preserves a diverged copy
# (_preserve_unbaselined_copy — copy_safe --force, _copy_tree_with_transform, and _refresh_one_file).
# Optional 3rd arg = copy_safe's parity mode: a post-processed delivery (md-refs / arch-header /
# stryker-pm / vitest-layout) is compared against the post-processed bytes, via the same _expected_* helpers the
# --force guard uses — the raw src never matches those, and they would silently drop out of the
# A1-2 manifest rebuild.
refresh_baseline_stage_weak_matching() {
  local src="$1" dst="$2" mode="${3:-}" f rel expected tmpexp=""
  if [ "${DRY_RUN:-}" = "--dry-run" ]; then return 0; fi
  if [ -f "$dst" ] && [ -f "$src" ]; then
    expected="$src"
    case "$mode" in
      md-refs)     if tmpexp=$(_expected_transformed "$src"); then expected="$tmpexp"; fi ;;
      arch-header) if tmpexp=$(_expected_arch_header "$src"); then expected="$tmpexp"; fi ;;
      stryker-pm)  if tmpexp=$(_expected_stryker_pm "$src"); then expected="$tmpexp"; fi ;;
      vitest-layout) if tmpexp=$(_expected_vitest_layout "$src"); then expected="$tmpexp"; fi ;;
    esac
    if cmp -s "$expected" "$dst"; then REFRESH_BASELINE_STAGED_WEAK+=("$dst"); fi
    if [ -n "$tmpexp" ]; then rm -f "$tmpexp"; fi
  elif [ -d "$dst" ] && [ -d "$src" ]; then
    while IFS= read -r -d '' f; do
      rel="${f#"$dst"/}"
      if [ -f "$src/$rel" ] && cmp -s "$src/$rel" "$f"; then
        REFRESH_BASELINE_STAGED_WEAK+=("$f")
      fi
    done < <(find "$dst" -type f -print0 2>/dev/null)
  fi
  return 0
}

# getff_delivered <abs-dst> — exit 0 IFF getff itself delivered <abs-dst>: this run staged it (a
# copy_safe write, or a skip whose bytes ARE the incoming delivery) or the baseline manifest of an
# earlier install holds an entry for it. Anything else is the consumer's own file (copy_safe kept
# it): a post-processor may only ADD getff's block to a consumer eslint config, keeping the original
# (Q4.7, 2026-09-28; setup.d/99-finalize.sh), and leaves any other tool config alone. Provenance, not
# content: getff's react-native eslint config carries no RULE_GLOBS block, a consumer's may carry
# one. A pre-manifest re-install of an edited getff file reads as the consumer's — the safe side.
getff_delivered() {
  local dst="$1" p manifest
  for p in ${REFRESH_BASELINE_STAGED[@]+"${REFRESH_BASELINE_STAGED[@]}"} \
    ${REFRESH_BASELINE_STAGED_WEAK[@]+"${REFRESH_BASELINE_STAGED_WEAK[@]}"}; do
    [ "$p" = "$dst" ] && return 0
  done
  manifest=$(_refresh_baseline_manifest)
  [ -f "$manifest" ] && command -v jq >/dev/null 2>&1 || return 1
  jq -e --arg k "${dst#"${PROJECT_ROOT:-.}"/}" 'has($k)' "$manifest" >/dev/null 2>&1
}

# refresh_baseline_diverged <dst> <src> — exit 0 IFF <dst> is a consumer-diverged file:
# sha256(dst) ≠ manifest entry AND ≠ sha256(src), with a manifest entry present. Everything
# else — no entry (unknown), dst absent, directory dst, jq/sha tooling missing, unreadable
# manifest — exits 1 (not diverged). Call ONLY inside an `if` (its non-zero is a verdict, and
# refresh_safe runs under set -euo pipefail). The manifest read is INLINED at this parent
# scope — not via $(... _refresh_baseline_lookup ...) — so the degrade note's once-flag
# persists across this function's many calls (a subshell capture would re-note per file).
# _refresh_baseline_lookup <dst> — set REFRESH_BASELINE_ENTRY to the manifest hash recorded for
# <dst> ("" = no entry, i.e. UNKNOWN, i.e. not attributable to the framework). Sets a GLOBAL
# rather than echoing on purpose: a $(...) capture runs in a subshell and would lose
# _refresh_baseline_note's once-per-run flag, re-noting a missing jq for every file walked.
REFRESH_BASELINE_ENTRY=""
_refresh_baseline_lookup() {
  local dst="$1" manifest
  REFRESH_BASELINE_ENTRY=""
  command -v jq >/dev/null 2>&1 || { _refresh_baseline_note "jq not found"; return 0; }
  manifest=$(_refresh_baseline_manifest)
  [ -f "$manifest" ] || return 0
  if ! REFRESH_BASELINE_ENTRY=$(jq -r --arg k "${dst#"${PROJECT_ROOT:-}"/}" 'if (type == "object") and has($k) then .[$k] else "" end' "$manifest" 2>/dev/null); then
    _refresh_baseline_note "manifest at $manifest is unreadable or not JSON"
    REFRESH_BASELINE_ENTRY=""
  fi
  return 0
}

refresh_baseline_diverged() {
  local dst="$1" src="$2" entry cur src_hash
  [ -f "$dst" ] || return 1
  _refresh_baseline_lookup "$dst"
  entry="$REFRESH_BASELINE_ENTRY"
  [ -n "$entry" ] || return 1
  cur=$(_hash256 "$dst") || { _refresh_baseline_note "no sha256 tool found"; return 1; }
  if [ "$cur" = "$entry" ]; then return 1; fi
  src_hash=$(_hash256 "$src") || return 1
  if [ "$cur" = "$src_hash" ]; then return 1; fi
  return 0
}

# _preserve_diverged_copy <dst> — copy the diverged bytes aside + print the loud warning.
# Warn + preserve, never refuse: even a FAILED preserve only changes the warning text; the
# refresh itself proceeds (RI-1).
_preserve_diverged_copy() {
  local dst="$1" conflicts sum8 preserved
  conflicts="${PROJECT_ROOT:-.}/.ai-factory/refresh-conflicts"
  if sum8=$(_hash256 "$dst"); then
    preserved="$conflicts/$(basename "$dst").${sum8:0:8}"
    if mkdir -p "$conflicts" 2>/dev/null && cp "$dst" "$preserved" 2>/dev/null; then
      echo "  ⚠ overwriting locally-modified file: $dst (consumer copy preserved at $preserved)"
      return 0
    fi
  fi
  echo "  ⚠ overwriting locally-modified file: $dst (could not preserve a copy under $conflicts — refreshing anyway)"
  return 0
}

# ── consumer-delivery-safety (W1-A, GH #1514 + #1540): pre-overwrite divergence guard ────────
# The R1 guard above covers the refresh path only (refresh_safe → _refresh_one_file). Two
# destructive-overwrite paths had NO read-side check at all:
#   - copy_safe's --force arm fell straight through to the copy (issue 1514: even a
#     manifest-PRESENT diverged file was clobbered silently — the force arm never read the
#     baseline), and
#   - _copy_tree_with_transform did a bare rm -rf (issue 1540: skill trees, no guard by
#     construction, "cannot distinguish" was literally true for them).
# Both now consult the same baseline BEFORE destroying bytes, with one policy (kickoff D4):
#   entry-present + diverged  → per-file ⚠ + preserved copy, the SAME shape as the refresh
#                               guard (refresh_baseline_diverged + _preserve_diverged_copy);
#   entry-absent  + diverged from the incoming bytes → preserve SILENTLY at file level, ONE
#                               aggregate line per run (D4(c) — see _preserve_unbaselined_copy
#                               for the declared supersession of closed #1512's RI-2).

# _preserve_unbaselined_copy <dst-file> — the D4(c) no-entry arm of the pre-overwrite guard.
#
# SUPERSEDES — declared, not glossed — the RI-2 decision of closed #1512, and ONLY on the
# destructive-overwrite paths (copy_safe --force, _copy_tree_with_transform). RI-2 ratified
# "no manifest entry = unknown provenance = today's behaviour" AND explicitly rejected
# warn-on-first-touch, to avoid per-file spam on pre-manifest consumers at their first
# refresh. That no-spam contract SURVIVES here intact: this arm never prints a per-file line.
# What is superseded is the silent DATA LOSS RI-2 accepted alongside it: when the bytes are
# about to be destroyed (not merely overwritten-after-comparison, as on the refresh path),
# the diverged copy is preserved aside and ONE aggregate line per run reports the count.
# The refresh path (_refresh_one_file) joined this arm in critical-review wave 1: once weak
# staging stopped baselining consumer bytes (S2-1/S2-2), every pre-existing consumer file is
# no-entry, and RI-2's silent overwrite there was the same data loss.
# Fail-open: a copy that cannot be made is counted as failed and named in the same single
# aggregate line (_report_unbaselined_preserves); it never fails the delivery.
_preserve_unbaselined_copy() {
  local dst="$1" conflicts sum8
  if [ "${DRY_RUN:-}" = "--dry-run" ]; then
    REFRESH_CONFLICTS_UNBASELINED=$((REFRESH_CONFLICTS_UNBASELINED + 1))
    return 0
  fi
  conflicts="${PROJECT_ROOT:-.}/.ai-factory/refresh-conflicts"
  if sum8=$(_hash256 "$dst") \
    && mkdir -p "$conflicts" 2>/dev/null \
    && cp "$dst" "$conflicts/$(basename "$dst").${sum8:0:8}" 2>/dev/null; then
    REFRESH_CONFLICTS_UNBASELINED=$((REFRESH_CONFLICTS_UNBASELINED + 1))
  else
    REFRESH_CONFLICTS_UNBASELINED_FAILED=$((REFRESH_CONFLICTS_UNBASELINED_FAILED + 1))
  fi
  return 0
}

# _report_unbaselined_preserves — the ONE aggregate line per run for the D4(c) arm. Called at the
# top of refresh_baseline_flush, which every installer exit path reaches (explicit calls + the
# EXIT trap), so it prints at most once per run however the installer ends. Not a per-file ⚠:
# the RI-2 no-spam contract (closed #1512) survives on this arm — only the silent loss is gone.
_report_unbaselined_preserves() {
  if [ "${REFRESH_CONFLICTS_UNBASELINED_REPORTED:-}" = "1" ]; then return 0; fi
  local n="${REFRESH_CONFLICTS_UNBASELINED:-0}" m="${REFRESH_CONFLICTS_UNBASELINED_FAILED:-0}"
  { [ "$n" -gt 0 ] || [ "$m" -gt 0 ]; } || return 0
  local fail_note=""
  if [ "$m" -gt 0 ]; then fail_note="; $m could not be copied"; fi
  if [ "${DRY_RUN:-}" = "--dry-run" ]; then
    echo "  [dry-run] would preserve $n unbaselined diverged file(s) under ${PROJECT_ROOT:-.}/.ai-factory/refresh-conflicts/"
  else
    echo "  · preserved $n unbaselined diverged file(s) under ${PROJECT_ROOT:-.}/.ai-factory/refresh-conflicts/ (no refresh-baseline entry — provenance unknown; copies kept, upstream versions installed${fail_note})"
  fi
  REFRESH_CONFLICTS_UNBASELINED_REPORTED=1
  return 0
}

# _expected_post <src-file> <fn> — echo a TEMP file path holding <fn> applied to a copy of
# <src-file> (the bytes a delivery that post-processes with <fn> would leave on disk). The caller
# MUST rm the temp. Fails (rc 1) if mktemp/cp fails; the caller then falls back to the raw src
# bytes for the comparison. Shared base for the per-post-processor expectations below — the
# reconstruction must use the SAME function the delivery pipeline runs, or the parity is fiction.
_expected_post() {
  local t
  t=$(mktemp) || return 1
  if ! cp "$1" "$t" 2>/dev/null; then rm -f "$t"; return 1; fi
  "$2" "$t" || true
  printf '%s\n' "$t"
}

# _expected_transformed <src-md-file> — transform_internal_refs variant, for *.md whose delivery
# post-processes repo-internal refs → upstream blob URLs (skill trees, agents). transform_internal_refs
# is idempotent and deterministic, so bytes(transform(src)) == what the previous install wrote for an
# unedited file, which is what makes this comparison exact rather than heuristic.
_expected_transformed() {
  _expected_post "$1" transform_internal_refs
}

# _expected_arch_header <src-file> — rewrite_arch_sot_header variant, for the materialized
# .ai-factory/ARCHITECTURE.md copy_safe delivery (30-templates.sh / install.sh do_refresh / the
# python lane) whose first line the rewrite post-processes. W1-A review MAJOR 1: without this
# candidate a pristine materialized ARCHITECTURE.md false-flagged as consumer-diverged on every
# pre-manifest force run.
_expected_arch_header() {
  _expected_post "$1" _rewrite_arch_sot_header_inplace
}

# _expected_stryker_pm <src-file> — patch_stryker_package_manager variant, for the
# stryker.config.json copy_safe deliveries (setup.d/40-configs.sh, 4 stack lanes) whose
# packageManager value the patch post-processes. Byte-changing on pnpm/yarn consumers only, so
# without this candidate a pristine patched config false-flagged as consumer-diverged there.
_expected_stryker_pm() {
  _expected_post "$1" _patch_stryker_package_manager_inplace
}

# _expected_vitest_layout <src-file> — rewrite_vitest_source_roots variant, for the
# vitest.config.ts copy_safe deliveries (setup.d/40-configs.sh, 4 stack lanes) whose `src/**/`
# globs the rewrite anchors on the project's own source roots. Byte-changing on projects without
# src/ only, so without this candidate a pristine rewritten config false-flagged as
# consumer-diverged on a pre-manifest force run and never re-entered a rebuilt manifest.
_expected_vitest_layout() {
  _expected_post "$1" _rewrite_vitest_source_roots_inplace
}

# _prettierignore_pristine <src> <dst> — exit 0 IFF <dst> is the shipped .prettierignore <src>
# plus ONLY the framework's managed marker blocks (merge_prettierignore's AIF block and
# ignore_shipped_configs' shipped-configs block, both marker-delimited and appended after the
# copy_safe delivery). Such a file is a pristine delivery, not a consumer edit — the raw-src
# comparison in the guard cannot see the appended blocks (W1-A review MAJOR 1: .prettierignore was
# one of the 8 false positives), so merge_prettierignore's --force arm checks this itself and
# suppresses the no-entry claim when it holds.
_prettierignore_pristine() {
  local src="$1" dst="$2" t want
  t=$(mktemp) || return 1
  if ! cp "$dst" "$t" 2>/dev/null; then rm -f "$t"; return 1; fi
  # Strip both managed blocks (marker line … marker line, inclusive). Pure read-loop rewrite:
  # bash-3.2/BSD-tool safe, no sed path escaping.
  local out="${t}.stripped" line in_block=""
  : > "$out"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$PRETTIERIGNORE_BEGIN"|"$PRETTIERIGNORE_CFG_BEGIN") in_block=1 ;;
      "$PRETTIERIGNORE_END"|"$PRETTIERIGNORE_CFG_END") in_block=""; continue ;;
    esac
    [ -n "$in_block" ] || printf '%s\n' "$line" >> "$out"
  done < "$t"
  want=$(_hash256 "$src") || { rm -f "$t" "$out"; return 1; }
  if [ "$(_hash256 "$out")" = "$want" ]; then
    rm -f "$t" "$out"
    return 0
  fi
  rm -f "$t" "$out"
  return 1
}

# _tool_decisions_pristine <src> <dst> — rc 0 when .ai-factory/tool-decisions.md is the shipped
# template plus only the blocks the install itself writes after the copy (aif:r2-na from 60-ci,
# aif:project-checks from 99-finalize, getff's versions block) and the blank lines around them.
# Each install writes those blocks again, so overwriting such a file loses nothing: the --force
# delivery (30-templates, 45-python) then skips the no-entry preserve (same proof as
# _prettierignore_pristine).
_tool_decisions_pristine() {
  local norm='
    /^<!-- (aif:(r2-na|project-checks):begin|GETFF_VERSIONS_BEGIN) -->$/ {skip=1}
    !skip {print}
    /^<!-- (aif:(r2-na|project-checks):end|GETFF_VERSIONS_END) -->$/ {skip=0}'
  local squeeze='NF{for(;blank>0;blank--)print ""; print; next} {blank++}'
  [ -f "$1" ] && [ -f "$2" ] || return 1
  [ "$(awk "$norm" "$2" | awk "$squeeze" | cat -s)" = "$(awk "$squeeze" "$1" | cat -s)" ]
}

# _pre_overwrite_divergence_action <dst-file> <expected-file-or-empty> [suppress-no-entry]
# ONE per-file decision for the destructive-overwrite paths. <expected> is the file whose bytes
# this delivery is about to write at <dst> ("" when the incoming payload no longer ships that
# path) — for post-processed deliveries the CALLER passes the reconstructed final bytes via the
# guard's parity mode (see _pre_overwrite_guard). <suppress-no-entry> (W1-A review MAJOR 1):
# skip the no-entry arm entirely — for a caller that has itself proven the on-disk bytes pristine
# modulo framework-managed content the raw comparison cannot see (merge_prettierignore's marker
# blocks); the entry-present arm still fires. Exit 0 = action taken (preserved copy made / dry-run
# would-flag printed); exit 1 = no action (pristine delivery, bytes already identical, dst not a
# readable file — fail-open, same contract as the R1 guard). Like refresh_baseline_diverged, call
# it inside an `if` — its non-zero is a verdict, and lib.sh runs under set -euo pipefail.
_pre_overwrite_divergence_action() {
  local dst="$1" expected="$2" suppress="${3:-}" entry cur exp_hash
  [ -f "$dst" ] || return 1
  cur=$(_hash256 "$dst") || return 1
  _refresh_baseline_lookup "$dst"
  entry="$REFRESH_BASELINE_ENTRY"
  if [ -n "$entry" ]; then
    # Entry present: the framework can attribute the file, so the divergence claim is loud
    # (D4(a)/(b) — same shape as the refresh guard).
    if [ "$cur" = "$entry" ]; then return 1; fi   # pristine framework delivery — ours to replace
    if [ -n "$expected" ] && [ -f "$expected" ]; then
      # D4(b): reuse the R1 verdict verbatim — diverged = differs from BOTH the manifest entry
      # and the incoming bytes (cur != entry is already established above, so this call adds
      # exactly the src comparison).
      if refresh_baseline_diverged "$dst" "$expected"; then
        if [ "${DRY_RUN:-}" = "--dry-run" ]; then
          echo "  [dry-run] would-flag: $dst (locally modified)"
        else
          _preserve_diverged_copy "$dst"
        fi
        return 0
      fi
      return 1   # already byte-identical to the incoming version — overwriting loses nothing
    fi
    # Entry present, bytes differ, and the incoming payload no longer ships this path: the
    # consumer's edit is about to be destroyed with no src to compare against. The R1 helper
    # cannot take this case (its src hash is unconditional), so any difference from the
    # recorded delivery is divergence here.
    if [ "${DRY_RUN:-}" = "--dry-run" ]; then
      echo "  [dry-run] would-flag: $dst (locally modified)"
    else
      _preserve_diverged_copy "$dst"
    fi
    return 0
  fi
  # No entry (D4(c) — supersedes RI-2 on this path, see _preserve_unbaselined_copy): diverged
  # from the incoming bytes → silent preserve + the aggregate line. Files the incoming payload
  # no longer ships (<expected> empty) always take this arm — they have no incoming bytes to
  # match, and the wipe is about to destroy them. Suppressed when the caller proved the bytes
  # pristine modulo framework-managed content it owns (W1-A review MAJOR 1).
  if [ -n "$suppress" ]; then return 1; fi
  if [ -n "$expected" ] && [ -f "$expected" ]; then
    exp_hash=$(_hash256 "$expected") || exp_hash=""
    if [ "$cur" = "$exp_hash" ]; then return 1; fi
  fi
  _preserve_unbaselined_copy "$dst"
  return 0
}

# _pre_overwrite_guard <src> <dst> [mode]
# Read-side divergence sweep BEFORE a destructive overwrite: copy_safe's --force arm (GH #1514)
# and _copy_tree_with_transform (GH #1540). Walks every regular file under <dst> (or the single
# file when dst is one) and routes it through _pre_overwrite_divergence_action with the incoming
# counterpart (<src>/<rel>) as <expected>. Under --dry-run nothing is written: entry-present
# divergence prints `would-flag` (same vocabulary as _refresh_one_file) and the no-entry arm
# only bumps the aggregate would-preserve counter.
#
# MODE — the shape of the DELIVERED bytes (W1-A review MAJOR 1: the no-entry arm compares the
# on-disk bytes against what the delivery pipeline writes; for deliveries that POST-PROCESS the
# dst after copy_safe, the raw src is NOT those bytes and a pristine copy false-flags —
# review-proven: 8 pristine files preserved out of 10 claims on a pre-manifest force run):
#   "" (default)     plain delivery: delivered bytes == src (hooks, configs, templates).
#   transform        TREE replace whose *.md are post-processed by transform_internal_refs
#                    (_copy_tree_with_transform, copy_skill/refresh_skill dry-run previews).
#   md-refs          single FILE post-processed by transform_internal_refs (agents, 20-agents.sh).
#   arch-header      single FILE post-processed by rewrite_arch_sot_header (the materialized
#                    .ai-factory/ARCHITECTURE.md, 30-templates.sh + install.sh do_refresh + the
#                    python lane's ARCHITECTURE.md, 45-python.sh).
#   stryker-pm       single FILE post-processed by patch_stryker_package_manager (the copied
#                    stryker.config.json, 40-configs.sh — 4 stack lanes).
#   vitest-layout    single FILE post-processed by rewrite_vitest_source_roots (the copied
#                    vitest.config.ts, 40-configs.sh — 4 stack lanes).
#   suppress-no-entry  caller proved the dst pristine modulo framework-managed content the raw
#                    comparison cannot see (merge_prettierignore's marker blocks): no-entry arm
#                    suppressed, entry-present arm still active.
# A mode naming a file post-processor has no meaning for a DIRECTORY dst (no such call site);
# the walk then compares per file against the raw src.
#
# POST-MUTATING CALLER CENSUS (closed — every copy_safe caller that post-processes its dst now
# declares a parity mode, so no pristine delivery can take the no-entry arm). CENSUS-BEGIN — the
# rows below are GATED: arm 5d of tests/install-sh/consumer-delivery-safety-guard.test.sh parses
# this block and fails unless each cited line really holds a copy_safe carrying the declared mode.
# Without that gate the coordinates would rot on the first line insertion and nothing would say so
# — scripts/check-line-citations.mjs only reads *.md, so a path:NN in a shell comment is ungated by
# construction (fidelity round 1 caught exactly that here: all 8 numbers were pre-edit and one
# landed on an unrelated unparitied playwright delivery).
#   setup.d/20-agents.sh:51            transform_internal_refs      → md-refs
#   setup.d/30-templates.sh:97         rewrite_arch_sot_header      → arch-header
#   install.sh:1747                    rewrite_arch_sot_header      → arch-header
#   setup.d/45-python.sh:197           transform_internal_refs      → md-refs
#   setup.d/45-python.sh:1840          rewrite_arch_sot_header      → arch-header
#   setup.d/40-configs.sh:672          patch_stryker_package_manager → stryker-pm
#   setup.d/40-configs.sh:698          patch_stryker_package_manager → stryker-pm
#   setup.d/40-configs.sh:719          patch_stryker_package_manager → stryker-pm
#   setup.d/40-configs.sh:747          patch_stryker_package_manager → stryker-pm
#   setup.d/40-configs.sh:662          rewrite_vitest_source_roots  → vitest-layout (ts-server)
#   setup.d/40-configs.sh:687          rewrite_vitest_source_roots  → vitest-layout (next-15-canonical)
#   setup.d/40-configs.sh:707          rewrite_vitest_source_roots  → vitest-layout (react-spa)
#   setup.d/40-configs.sh:738          rewrite_vitest_source_roots  → vitest-layout (react-native)
#   setup.d/lib.sh:2217               appended marker blocks       → suppress-no-entry (proved)
#   setup.d/30-templates.sh:49         tool-decisions copy_safe       → suppress-no-entry (proved)
#   setup.d/45-python.sh:1815          tool-decisions copy_safe       → suppress-no-entry (proved)
# CENSUS-END
# Reach of the two gates, stated so neither is mistaken for more than it is. Arm 5d checks this
# block against the code (rows → real call sites). Arm 5c checks the other direction (call sites →
# declared mode) by scanning `copy_safe ` lines in install.sh + setup.d/*.sh for one of four
# post-processor NAMES within 3 lines of the call — a spelling-bounded scan, so it cannot see a
# caller inside lib.sh itself (merge_prettierignore, wired by hand and covered by arm 5d), a
# mutation further than 3 lines from its call, a post-processor added under a new name, or a
# delivery routed through _lane_copy_or_refresh. Verified today, not assumed: the cargo and go
# lanes post-mutate nothing (`grep -n 'transform_internal_refs \|rewrite_arch_sot_header \
# |patch_stryker_package_manager' setup.d/46-cargo.sh setup.d/47-go.sh` → empty).
# The earlier revision of this comment declared the last two rows out of bounds and claimed each
# was "a one-line parity arg"; the stryker row was NOT (patch_stryker_package_manager took no
# argument and mutated $PROJECT_ROOT/stryker.config.json in place), so it needed the same in-place
# helper extraction as arch-header. Both rows are now wired and the claim is retired rather than
# left standing (review round 2).
#
# SCOPE GUARD: runs only when dst sits INSIDE $PROJECT_ROOT. The conflicts dir and the baseline
# manifest are PROJECT_ROOT-scoped state (manifest keys are dst paths relative to PROJECT_ROOT);
# a destination outside the consumer root cannot be recorded there — and unit tests exercise
# copy_safe against scratch paths deliberately outside PROJECT_ROOT.
_pre_overwrite_guard() {
  local src="$1" dst="$2" mode="${3:-}"
  case "$dst" in
    "${PROJECT_ROOT:-.}"/*) ;;
    *) return 0 ;;
  esac
  [ -e "$dst" ] || return 0
  local f rel expected tmpexp suppress
  if [ ! -d "$dst" ]; then
    expected=""
    tmpexp=""
    suppress=""
    if [ -f "$src" ]; then
      expected="$src"
      case "$mode" in
        md-refs)
          if tmpexp=$(_expected_transformed "$src"); then expected="$tmpexp"; fi ;;
        arch-header)
          if tmpexp=$(_expected_arch_header "$src"); then expected="$tmpexp"; fi ;;
        stryker-pm)
          if tmpexp=$(_expected_stryker_pm "$src"); then expected="$tmpexp"; fi ;;
        vitest-layout)
          if tmpexp=$(_expected_vitest_layout "$src"); then expected="$tmpexp"; fi ;;
      esac
    fi
    if [ "$mode" = "suppress-no-entry" ]; then suppress="1"; fi
    if _pre_overwrite_divergence_action "$dst" "$expected" "$suppress"; then :; fi
    if [ -n "$tmpexp" ]; then rm -f "$tmpexp"; fi
    return 0
  fi
  while IFS= read -r -d '' f; do
    rel="${f#"$dst"/}"
    expected=""
    tmpexp=""
    if [ -f "$src/$rel" ]; then
      expected="$src/$rel"
      if [ "$mode" = "transform" ]; then
        case "$rel" in
          *.md)
            if tmpexp=$(_expected_transformed "$src/$rel"); then
              expected="$tmpexp"
            fi ;;
        esac
      fi
    fi
    if _pre_overwrite_divergence_action "$f" "$expected"; then :; fi
    if [ -n "$tmpexp" ]; then rm -f "$tmpexp"; fi
  done < <(find "$dst" -type f -print0 2>/dev/null)
  return 0
}

# refresh_baseline_flush — write the staged deliveries into the manifest (merge, sorted keys —
# deterministic bytes). Called ONCE at each installer exit path AFTER every delivery + transform
# has run. Fail-open on every branch: a failed flush is a note, never a failed install.
# _refresh_baseline_hash_into <tsv-path> <path>... — hash each existing regular file and write
# `<rel-path>\t<sha256>` rows into <tsv-path>. Shared by the strong and weak passes.
_refresh_baseline_hash_into() {
  local out="$1" p h
  shift
  [ "$#" -gt 0 ] || return 0
  printf '%s\n' "$@" | LC_ALL=C sort -u \
    | while IFS= read -r p; do
        if [ -f "$p" ] && h=$(_hash256 "$p"); then
          printf '%s\t%s\n' "${p#"${PROJECT_ROOT:-}"/}" "$h"
        fi
      done >> "$out"
  return 0
}

refresh_baseline_flush() {
  local manifest tsv wtsv p h prev patch weak
  # W1-A D4(c): the ONE aggregate line for unbaselined diverged files preserved by this run's
  # destructive overwrites. First, before every early return below (dry-run, nothing staged):
  # flush is reached on every installer exit path, which is what makes this line once-per-run.
  _report_unbaselined_preserves
  if [ "${DRY_RUN:-}" = "--dry-run" ]; then return 0; fi
  if [ "${#REFRESH_BASELINE_STAGED[@]}" -eq 0 ] && [ "${#REFRESH_BASELINE_STAGED_WEAK[@]}" -eq 0 ]; then
    return 0
  fi
  command -v jq >/dev/null 2>&1 || { _refresh_baseline_note "jq not found — manifest not written"; return 0; }
  manifest=$(_refresh_baseline_manifest)
  tsv=$(mktemp) || { _refresh_baseline_note "mktemp failed — manifest not written"; return 0; }
  wtsv=$(mktemp) || { rm -f "$tsv"; _refresh_baseline_note "mktemp failed — manifest not written"; return 0; }
  _refresh_baseline_hash_into "$tsv"  ${REFRESH_BASELINE_STAGED[@]+"${REFRESH_BASELINE_STAGED[@]}"}
  _refresh_baseline_hash_into "$wtsv" ${REFRESH_BASELINE_STAGED_WEAK[@]+"${REFRESH_BASELINE_STAGED_WEAK[@]}"}
  # Once flushed, the staging lists are EMPTY: install.sh flushes both explicitly and from an
  # EXIT trap (ledger A1-2), and a second flush must be a no-op rather than a second write.
  REFRESH_BASELINE_STAGED=()
  REFRESH_BASELINE_STAGED_WEAK=()
  if [ -s "$tsv" ] || [ -s "$wtsv" ]; then
    weak='{}'
    if [ -s "$wtsv" ]; then
      weak=$(jq -Rn 'reduce (inputs | split("\t")) as $row ({}; .[$row[0]] = $row[1])' "$wtsv" 2>/dev/null) || weak='{}'
    fi
    if patch=$(jq -Rn 'reduce (inputs | split("\t")) as $row ({}; .[$row[0]] = $row[1])' "$tsv" 2>/dev/null); then
      prev='{}'
      if [ -f "$manifest" ]; then
        # Merge into the existing baseline (a refresh that skips an arm must not forget what the
        # install delivered). A corrupt/unreadable existing manifest is REPLACED fresh — healing
        # it — with a note; that is still fail-open for this run's guard (it read as empty).
        if prev=$(cat "$manifest" 2>/dev/null); then
          printf '%s' "$prev" | jq -s -e 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1 || { _refresh_baseline_note "existing manifest not JSON — replacing it fresh"; prev='{}'; }
        else
          _refresh_baseline_note "existing manifest unreadable — replacing it fresh"
          prev='{}'
        fi
      fi
      if mkdir -p "$(dirname "$manifest")" 2>/dev/null; then
        # Precedence weak < prev < patch: a skipped file fills a HOLE in the manifest and never
        # overwrites what a real delivery recorded (ledger A1-2 — `$weak + $prev` lets prev win,
        # `* $patch` lets this run's actual writes win over both). Stdin avoids native argv limits.
        if printf '%s\n' "$weak" "$prev" "$patch" | jq -S -s 'if length == 3 then (.[0] + .[1]) * .[2] else error("expected three ledger objects") end' > "${manifest}.getff.tmp" 2>/dev/null; then
          mv "${manifest}.getff.tmp" "$manifest"
          echo "  ✓ .ai-factory/refresh-baseline.json recorded ($(wc -l < "$tsv" | tr -d ' ') delivered files hashed)"
        else
          rm -f "${manifest}.getff.tmp"
          _refresh_baseline_note "manifest write failed"
        fi
      else
        _refresh_baseline_note "cannot create $(dirname "$manifest")"
      fi
    else
      _refresh_baseline_note "manifest patch build failed"
    fi
  fi
  rm -f "$tsv" "$wtsv"
  return 0
}

copy_safe() {
  local src="$1"
  local dst="$2"
  # Optional 4th arg: what the dry-run preview NAMES as the source. Callers that stage
  # through an ephemeral mktemp (transform scratch — _portable_copy) pass the real source
  # so two consecutive --dry-run prints are byte-identical instead of leaking random
  # temp paths (Detector v1 L1 idempotency). Guards below keep comparing the REAL bytes.
  local display_src="${4:-$src}"
  if [ -L "$dst" ] && ! _canonical_link_target "$dst" >/dev/null; then
    SKIPPED+=("$dst")
    echo "  ⊝ $dst (external or custom compatibility link — target left unchanged)"
    return 0
  fi
  # W1-A review MAJOR 1 (parity): optional 3rd arg declaring the SHAPE OF THE DELIVERED BYTES
  # for deliveries whose caller POST-PROCESSES the dst after copy_safe returns — the no-entry
  # arm of the force guard compares against the delivered bytes, and the raw src is NOT those
  # bytes (review-proven: pristine transformed agents / header-rewritten ARCHITECTURE.md /
  # block-appended .prettierignore copies false-flagged as consumer-diverged). Values map 1:1
  # to _pre_overwrite_guard modes: md-refs | arch-header | stryker-pm | vitest-layout |
  # suppress-no-entry. The
  # census of every post-mutating caller lives at _pre_overwrite_guard. Plain deliveries
  # (the vast majority) pass nothing and compare against the raw src.
  local parity="${3:-}"

  if [ -e "$dst" ] && [ "$FORCE" != "--force" ]; then
    SKIPPED+=("$dst")
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would skip: $dst (exists)"
    else
      echo "  ⊝ $dst (exists — skipping)"
      # A1-2: this early return used to precede the staging call, so an install whose deliveries
      # were all skips staged NOTHING — and after any install that never reached its flush (the
      # 99-finalize `exit 1` on a deps-incomplete --full), no later re-run could ever rebuild the
      # manifest. Staged WEAKLY: fills a hole, never overwrites an entry a real delivery made,
      # so a consumer edit sitting on disk at re-install time cannot become its own baseline.
      # critical-review S2-1/S2-2: and only where the bytes on disk ARE the incoming delivery — a
      # consumer's own pre-existing file must never become the framework baseline.
      refresh_baseline_stage_weak_matching "$src" "$dst" "$parity"
    fi
    return 0
  fi

  # consumer-delivery-safety (GH #1514, W1-A D4(b)/(c)): the --force arm used to fall straight
  # through to the copy with NO read-side check — the exists-guard above fires only WITHOUT
  # --force, so a locally-edited force-deliverable file was overwritten with upstream bytes,
  # silently, even when the baseline manifest held an entry for it. Probe the baseline BEFORE
  # the write: entry-present + diverged → per-file ⚠ + preserved copy (same shape as the
  # refresh guard); no entry + diverged from the incoming bytes → silent preserve, one
  # aggregate line per run. Read-only under --dry-run (would-flag / would-preserve counts).
  if [ "$FORCE" = "--force" ] && [ -e "$dst" ]; then
    _pre_overwrite_guard "$src" "$dst" "$parity"
  fi

  if [ "$DRY_RUN" = "--dry-run" ]; then
    echo "  [dry-run] would copy: $display_src → $dst"
    return 0
  fi

  mkdir -p "$(dirname "$dst")"
  # A2-1 (twin of #873 in refresh_safe): REPLACE directory payloads instead of nesting into them.
  # This line is reachable only on the write path — dst absent (rm is a no-op) or FORCE=--force,
  # where a bare `cp -r src dst` onto an EXISTING dir creates dst/$(basename src) rather than
  # replacing dst's contents. Live blast radius: `install.sh python --force` nested
  # .getff/astgrep-rules/astgrep-rules/, and ast-grep — which walks ruleDirs recursively — then
  # aborted every scan with `Duplicate rule id … is found` (exit 8), killing the CI gate, the
  # .getff/hooks/pre-push rung and _py_firing_self_check at once. File payloads are untouched:
  # `cp -r` over an existing file overwrites it correctly.
  [ -d "$src" ] && rm -rf "$dst"
  # A1-9d: the ✓ and the baseline staging must follow THIS copy's exit code, not the ambient
  # set -e. install.sh's set -e used to be the only thing keeping the ✓ honest — in any
  # set -e-EXEMPT caller (`copy_safe … || true`, `if copy_safe …`, or the existing
  # `[ -f … ] && copy_safe …` guards in 10-skills.sh / 40-configs.sh / install.sh) a failed cp
  # still printed ✓ and staged a refresh-baseline hash for a file that never landed, which the
  # next --refresh then reported as «kept».
  # -L: GNU cp -r PRESERVES a symlink source argument, BSD dereferences it — the
  # materialized-delivery contract (real bytes on every platform, 05199ece053) is
  # only portable with the dereference spelled out.
  if cp -rL "$src" "$dst"; then
    echo "  ✓ $dst"
    refresh_baseline_stage "$dst"   # R1: record the delivery for the baseline flush
  else
    echo "  ⚠ copy failed: $src → $dst — nothing delivered at $dst, install continues without it" >&2
    rm -rf "$dst"   # an interrupted cp can leave a partial destination — do not leave it behind
    return 0        # fail-open, same contract as A1-9 (#1643) and A1-9b/c (#1645)
  fi
}

# merge_fenced <src> <dst> <section-id> [plan-path] [sentinel-1] [sentinel-2]
#
# Section-scoped co-ownership for a destination file that OTHER generators also write
# (spec C1 addition (b), beta-ai-docs-agnosticism S1 §2 D1b). The canonical case is the
# consumer's root AGENTS.md: ai-factory generates and auto-updates it, so `copy_safe`'s
# skip-if-exists means our contribution lands NOWHERE on any consumer that already has one,
# while `--force` would clobber the other writer. This helper writes ONLY our fenced block:
#
#   <!-- getff:begin section=<id> plan=<path> -->  … ours …  <!-- getff:end section=<id> -->
#
# Everything outside the markers is the other writer's and is preserved byte-for-byte.
# Marker grammar mirrors packages/core/composition/fence.ts (beginMarker/endMarker/findRegions)
# — same `getff:begin section=<id> plan=<path>` shape, so the TS fence tooling can parse what
# this bash writer emits. Replicated, NOT imported: install.sh must run with zero Node.
#
# `copy_safe` is deliberately UNCHANGED (S1 §2 D1b binding constraint): it has ~142 call sites
# across 14 files, none of which asked for merge behaviour. This is an additive helper.
#
# FOUR cases (all three S1 §4 item-4 acceptance cases plus the fresh-install path):
#   (0) dst absent            → create; the whole file is our fenced section.
#   (a) dst has FOREIGN text  → append our fenced block; foreign content survives.
#   (b) dst already fenced    → replace the body BETWEEN the markers, in place. Idempotent:
#                               a second run is byte-identical, never a duplicated section.
#                               The existing begin marker line is kept VERBATIM (forward-compat
#                               attributes an older/newer writer put on it survive) — same rule
#                               as fence.ts injectRegion.
#   (c) dst is a byte-identical FENCE-LESS copy of the current template → adopt it exactly
#                               once by wrapping it in the fenced form. An older or edited copy
#                               is consumer-owned: case (a) retains its complete active body and
#                               appends the current framework section without deleting content.
#
# Case (c) detection is deliberately conservative — a false-positive adopt would destroy a
# consumer's own file. TWO independent sentinels must BOTH be present, and the entire file
# must be byte-identical to the source. Sentinels alone establish ancestry, never ownership:
#   1. the template's H1 line, and 2. the `.ai-factory/RULES.md` convention reference.
# Sentinels are caller-supplied (args 5/6) so the helper stays generic; with no sentinels
# passed, case (c) never fires and an unrecognised file takes the safe (a) path.
#
# `--force` semantics for a co-owned file (S1 §2 D1b — stated, not left undefined): --force
# replaces OUR fenced section ONLY, never the whole file. Mechanically that is what this helper
# already does on every run, so FORCE is a deliberate NO-OP here. Rationale: the file is
# co-owned by construction; there is no consumer intent under which "overwrite" should mean
# "delete the other writer's content".
#
# Layer-3 escape hatch honoured (same signal as refresh_safe): a sibling <base>.override.md
# means the consumer has taken ownership — skip entirely, write nothing.
#
# The body is written with a blank line on each side of the markers, and every write path does it
# identically so the replace path is byte-equal to the create path. Without it Prettier reports the
# consumer's AGENTS.md as unformatted (an HTML comment immediately followed by a heading), and the
# consumer's very first `npm run validate` goes red on a file we wrote — the #531 failure class.
#
# Malformed fence (a begin marker with no matching end, or two begin markers) → LOUD refuse + skip.
# Splicing against a missing end marker would delete everything from the marker to EOF; the
# irreversible branch is never the default (T-Upgrade-A).
merge_fenced() {
  local src="$1"
  local dst="$2"
  local section="$3"
  local plan="${4:-}"
  local sentinel_1="${5:-}"
  local sentinel_2="${6:-}"

  local override="${dst%.md}.override.md"
  local begin="<!-- getff:begin section=${section}"
  local end_tok="<!-- getff:end section=${section} -->"
  local begin_full="${begin} plan=${plan} -->"
  [ -n "$plan" ] || begin_full="${begin} -->"

  [ -f "$src" ] || return 0

  if [ -e "$override" ]; then
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would skip: $dst (.override.md present — consumer-owned Layer 3)"
    else
      echo "  ⊝ $dst (.override.md — consumer-owned, keeping)"
    fi
    return 0
  fi

  # ── (0) fresh install ──────────────────────────────────────────────────────
  if [ ! -e "$dst" ]; then
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would create: $dst (fenced section=$section)"
      return 0
    fi
    mkdir -p "$(dirname "$dst")"
    { echo "$begin_full"; echo ""; cat "$src"; echo ""; echo "$end_tok"; } > "$dst"
    echo "  ✓ $dst (fenced section=$section)"
    return 0
  fi

  # ── (b) our fence already present → replace body in place ──────────────────
  if _merge_fenced_locate "$dst" "$begin" "$end_tok"; then   # whole marker lines only (see helper)
    if [ -n "$MERGE_FENCED_PROBLEM" ]; then
      echo "  ⚠ $dst: $MERGE_FENCED_PROBLEM — REFUSING to splice" >&2
      echo "    ($MERGE_FENCED_HINT)" >&2
      SKIPPED+=("$dst")
      return 0
    fi
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would replace fenced section=$section in: $dst"
      return 0
    fi
    # ledger A1-8: `awk … > "$tmp" && mv …` followed by an unconditional success echo had
    # two silent-corruption paths. (1) awk or the redirect fails → `&&` skips the mv, the old
    # body survives, the half-written tmp is left in the consumer tree, and the installer
    # still prints `✓ … replaced`. (2) $src is present but unreadable → awk's
    # `getline line < SRC` returns -1 WITHOUT failing the program (measured on macOS awk;
    # POSIX permits it anywhere), so the consumer's fenced section is replaced with an empty
    # body under that same `✓`. The `-r` probe closes (2); the if/else closes (1).
    local tmp="${dst}.getff.tmp"
    if [ ! -r "$src" ]; then
      echo "  ⚠ $dst: source $src is not readable — REFUSING to splice section=$section" >&2
      echo "    (an unreadable source would empty the fenced body without failing awk)" >&2
      SKIPPED+=("$dst")
      return 0
    fi
    local _splice_ok=1
    # B/E = the whole-line marker positions _merge_fenced_locate found (never a quoted marker).
    # A caller that proved the old body is its own shipped text sets MERGE_FENCED_SHIPPED_BODY=1.
    if ! awk -v B="$MERGE_FENCED_BEGIN_LINE" -v E="$MERGE_FENCED_END_LINE" -v SRC="$src" '
      NR == B {
        print                                     # keep the begin marker verbatim
        print ""                                  # blank lines around the body: Prettier treats an
        while ((getline line < SRC) > 0) print line
        close(SRC)
        print ""                                  # HTML comment glued to a heading as unformatted
        next
      }
      NR > B && NR < E { next }                   # drop the previous body
      { print }                                   # the end marker and everything after it
    ' "$dst" > "$tmp"; then
      _splice_ok=0
    elif [ "${MERGE_FENCED_SHIPPED_BODY:-0}" != 1 ] && ! cmp -s "$tmp" "$dst"; then
      # critical-review S2-3: the replaced body may hold the consumer's own in-fence edits —
      # keep the previous bytes before they are gone (a no-op re-run never reaches here).
      _merge_fenced_keep_copy "$dst" "fenced section=$section refreshed" || _splice_ok=0
    fi
    if [ "$_splice_ok" = "0" ] || ! mv "$tmp" "$dst"; then
      rm -f "$tmp" 2>/dev/null || true
      echo "  ⚠ $dst: fenced splice failed (preparation, preservation or write error) — left unchanged, section=$section" >&2
      SKIPPED+=("$dst")
      return 0
    fi
    echo "  ✓ $dst (fenced section=$section replaced)"
    return 0
  fi

  # ── (c) byte-identical fence-less copy of the current template → adopt once ─
  if [ -n "$sentinel_1" ] && [ -n "$sentinel_2" ] \
    && grep -qF "$sentinel_1" "$dst" && grep -qF "$sentinel_2" "$dst" && cmp -s "$src" "$dst"; then
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would adopt (wrap in fence): $dst"
      return 0
    fi
    # Equality establishes that no consumer bytes would be removed by this wrapping.
    # Sentinel-matching older templates and locally edited copies take the append path.
    # This includes in-place placeholder fills: their ownership is not ours to infer.
    # Keep the entire divergent body active; a parked backup is not active preservation.
    # The equality probe above also applies to dry-run's advertised adoption decision.
    { echo "$begin_full"; echo ""; cat "$src"; echo ""; echo "$end_tok"; } > "$dst"
    echo "  ✓ $dst (pre-fence getff copy adopted into section=$section)"
    return 0
  fi

  # ── (a) foreign content → append our block, preserve theirs ────────────────
  if [ "$DRY_RUN" = "--dry-run" ]; then
    echo "  [dry-run] would append fenced section=$section to: $dst (foreign content preserved)"
    return 0
  fi
  # Guarantee a newline boundary so the marker never glues onto the last foreign line.
  [ -s "$dst" ] && [ "$(tail -c 1 "$dst")" != "" ] && echo "" >> "$dst"
  { echo "$begin_full"; echo ""; cat "$src"; echo ""; echo "$end_tok"; } >> "$dst"
  echo "  ✓ $dst (fenced section=$section appended; existing content preserved)"
}

# _merge_fenced_keep_copy <dst> <why> — keep the co-owned file's bytes before merge_fenced
# replaces part of it with bytes the consumer may have written (critical-review S2-3). Same
# location and naming as the refresh guard (_preserve_diverged_copy); merge_fenced sits outside
# the baseline manifest, so it cannot tell a consumer edit from an older template and keeps a
# copy whenever the replaced bytes differ. Failure refuses replacement and records a skip.
_merge_fenced_keep_copy() {
  local dst="$1" why="$2" conflicts sum8 kept
  conflicts="${PROJECT_ROOT:-.}/.ai-factory/refresh-conflicts"
  if sum8=$(_hash256 "$dst"); then
    kept="$conflicts/${MERGE_FENCED_COPY_NAME:-$(basename "$dst")}.${sum8:0:8}"
    if mkdir -p "$conflicts" 2>/dev/null && cp "$dst" "$kept" 2>/dev/null; then
      echo "  ⚠ $dst: $why — previous content kept at $kept (copy back any local edits you want)"
      return 0
    fi
  fi
  echo "  ⚠ $dst: $why — could not keep a copy under $conflicts; REFUSING to replace" >&2
  return 1
}

# install_agents_md <src> <dst>
# The ONLY caller of merge_fenced for the consumer root AGENTS.md. Both delivery lanes
# (30-templates.sh npm, 45-python.sh python) route through here so the section id, plan
# attribute and case-(c) sentinels cannot drift between them.
install_agents_md() {
  merge_fenced "$1" "$2" "$AGENTS_FENCE_SECTION" "$AGENTS_FENCE_PLAN" \
    "$AGENTS_FENCE_SENTINEL_1" "$AGENTS_FENCE_SENTINEL_2"
}

# refresh_safe <src> <dst>
# Inverted copy_safe: OVERWRITES unless the consumer has signalled Layer-3 ownership
# via a sibling <base>.override.md (INSTALL-FOR-AI.md §Three-layer + §override).
# Naming: for foo.md the override is foo.override.md; for foo.sh it is foo.sh.override.md
# (the %.md strip is a no-op on non-.md files, so the pattern is uniform — ${dst%.md}.override.md).
# T-Upgrade-A: default-to-SKIP on any ownership signal — a wrong overwrite is irreversible.
# #873: directory payloads are REPLACED, not nested — mirrors the existing
# refresh_skill_with_transform precedent (rm -rf "$dst"; cp -r). File refresh is unchanged (a
# file source cp -r's over an existing file correctly).
# Optional 3rd argument, `framework-exclusive`: declares that <dst> is a directory NOTHING but
# the framework may own, so the sweep may also remove files it cannot attribute to a delivery.
# Default (omitted) is shared ownership — unattributable files are the consumer's and stay.
# The one declared-exclusive destination today is the python lane's `.getff/astgrep-rules` scan
# dir, and its exclusivity is load-bearing rather than incidental: `_py_join_researched_rules`
# (setup.d/45-python.sh) re-assembles that dir from `.getff/rules-research` on EVERY pass
# precisely because the refresh wipes it, and adapter-jig C4 requires that a dropped rule cannot
# stay silently active there — a stale ast-grep rule is live scan configuration, not inert
# residue. Everywhere else the L-4 default holds.
# L-4d: a vanished source is left alone but not SILENTLY alone. When the source is a whole
# directory payload the framework stopped shipping, the early-exit below returns before
# _refresh_dir_payload can run, so the per-file sweep never walks the consumer's copy and
# _report_dir_residue never names what is inside it — the one delivery shape whose ghost is
# quiet. The early-exit names the retired directory once, report-only.
refresh_safe() {
  local src="$1"
  local dst="$2"
  # Optional 4th arg: dry-run display name for the source (see copy_safe — same
  # ephemeral-staging-source caveat for _portable_copy's transform temp).
  local display_src="${4:-$src}"
  if [ -L "$dst" ] && ! _canonical_link_target "$dst" >/dev/null; then
    echo "  ⊝ $dst (external or custom compatibility link — target left unchanged)"
    return 0
  fi
  local exclusive="${3:-}"
  local override="${dst%.md}.override.md"
  if [ ! -e "$src" ]; then
    # Source gone — leave the consumer copy alone (behaviour unchanged: nothing is deleted or
    # refreshed here). But name it (ledger L-4d): if the vanished source was a whole directory
    # payload, the consumer's copy is now theirs ALONE — the framework will never refresh it,
    # sweep it, or mention it again. The gate is -d (not -e) so a vanished FILE source keeps its
    # historical silent leave-alone: L-4d scopes to retired directory payloads, the class whose
    # residue walk dies with the source. ⊝ vocabulary — the `.override.md` skip below is the
    # precedent — NOT the `ORPHAN:` token, which report_getff_orphans reserves for files
    # getff once owned and clean-tree arms grep to zero. Read-only, so the SAME line is the
    # --dry-run preview: preview and real run agree because neither does anything.
    if [ -d "$dst" ]; then
      echo "  ⊝ $dst (retired payload — no longer shipped by this version; consumer-owned now, left untouched)"
    fi
    return 0
  fi
  if [ -e "$override" ]; then
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would skip: $dst (.override.md present — consumer-owned Layer 3)"
    else
      echo "  ⊝ $dst (.override.md — consumer-owned, keeping)"
    fi
    return 0
  fi
  # #873 + ledger L-4: a directory payload is REPLACED, not nested into — but file by file, so
  # every file inside it gets the same ownership decision a file payload gets.
  if [ -d "$src" ]; then
    _refresh_dir_payload "$src" "$dst" "$exclusive"
    return 0
  fi
  _refresh_one_file "$src" "$dst" "$display_src"
}

# _refresh_one_file <src-file> <dst-file>
# The per-file half of refresh_safe: divergence guard, preserve-then-overwrite, stage. Split out
# of refresh_safe (ledger L-4) so the directory arm can route every file it delivers through the
# identical decision instead of through a bare `rm -rf`. The `.override.md` check lives in
# refresh_safe, which the directory arm re-enters per file — so a Layer-3 escape works on a
# single file INSIDE a directory payload exactly as it does on a file payload.
_refresh_one_file() {
  local src="$1" dst="$2" display_src="${3:-$1}"
  # R1 divergence guard (read-only probe): fires identically under --dry-run so the preview
  # reports `would-flag` for exactly the files the real refresh would warn about. The override
  # skip in refresh_safe returns BEFORE this — the Layer-3 escape produces no conflict copy,
  # no warning.
  # No entry (REFRESH_BASELINE_ENTRY="", set by the lookup inside refresh_baseline_diverged
  # whenever dst is a file) + bytes differing from src → the D4(c) arm: silent copy, one
  # aggregate line (_preserve_unbaselined_copy).
  if [ "$DRY_RUN" = "--dry-run" ]; then
    if refresh_baseline_diverged "$dst" "$src"; then
      echo "  [dry-run] would-flag: $dst (locally modified)"
    elif [ -f "$dst" ] && [ -z "$REFRESH_BASELINE_ENTRY" ] && ! cmp -s "$src" "$dst"; then
      _preserve_unbaselined_copy "$dst"
    fi
    echo "  [dry-run] would refresh: $display_src → $dst"
    return 0
  fi
  if refresh_baseline_diverged "$dst" "$src"; then
    _preserve_diverged_copy "$dst"
  elif [ -f "$dst" ] && [ -z "$REFRESH_BASELINE_ENTRY" ] && ! cmp -s "$src" "$dst"; then
    _preserve_unbaselined_copy "$dst"
  fi
  mkdir -p "$(dirname "$dst")"
  cp -rL "$src" "$dst"
  echo "  ✓ $dst (refreshed)"
  refresh_baseline_stage "$dst"   # R1: record the delivery for the baseline flush
}

# _report_dir_residue <dst-file> <dst-dir> <class>
# The orphan-report surface for INSIDE a framework-delivered directory payload (ledger L-4b/L-4c),
# sibling to report_getff_orphans and sharing its `ORPHAN:` vocabulary so one grep finds both.
#
# Why here and not inside report_getff_orphans: that function scans three FIXED locations at
# `-maxdepth 1` (consumer root, `.getff/`, `.github/workflows/`) and runs only on the three
# toolchain lanes. Neither reaches a directory payload — `scripts/fences-fire-fixtures` is
# delivered by install.sh's do_refresh on the npm/ts lane, which never calls it, and no
# `-maxdepth 1` glob descends into a payload at all. Extending it would need a second registry of
# payload destinations to keep in sync with the refresh_safe call sites. The sweep below already
# walks exactly those destinations, already knows which files it could not attribute, and runs on
# EVERY lane — so the report is emitted where the knowledge is, and report_getff_orphans's header
# points here for the directory half.
#
# Two classes, because "getff cannot attribute this" and "you edited it" are different facts and
# the old single `kept` counter asserted the wrong one for both (it called every kept file
# "consumer-owned", which is precisely the claim getff has no evidence for):
#   unattributable — no refresh-baseline entry. Either the consumer's own file — the PRIMARY
#                    reading, since a payload may be a declared extension point (ledger L-4f:
#                    scripts/fences-fire-fixtures is one; see check-fences-fire.sh's header) — or
#                    residue of a PRIOR getff version delivered before the baseline existed. Both
#                    readings are printed, benign one first, because getff cannot distinguish them
#                    and the second one is live configuration: a stale
#                    `scripts/fences-fire-fixtures/*.manifest.json` is enumerated by
#                    check-fences-fire.sh, counts toward its non-vacuity denominator and is
#                    probed — a dropped fixture whose rule left the barrel turns the consumer's
#                    own gate RED with no way to trace where the file came from.
#   modified       — a baseline entry exists but the bytes differ, so the consumer demonstrably
#                    edited it. Attributable, not an orphan; named quietly for review.
# REPORT-ONLY, like report_getff_orphans (J2 decisions log #8): nothing here deletes. Read-only,
# so it prints identically under --dry-run — the preview and the real run agree.
_report_dir_residue() {
  local f="$1" dst="$2" class="$3" rel="$1" reldst="$2"
  rel="${rel#"${PROJECT_ROOT:-}/"}"
  reldst="${reldst#"${PROJECT_ROOT:-}/"}"
  if [ "$class" = "unattributable" ]; then
    echo "  ⚠ ORPHAN: $rel sits inside the getff-delivered payload $reldst, is not in the current template set, and has no refresh-baseline entry."
    echo "    Kept in place. If you added it, that is expected — a payload can be consumer-extensible (scripts/fences-fire-fixtures is; see its gate header and INSTALL.md) and getff never removes what it cannot attribute to its own delivery."
    echo "    If you did NOT add it, it is residue of a PRIOR getff version — and a stale file in a payload is LIVE configuration for the checks that read that directory, not inert residue."
  else
    echo "  · kept (locally modified): $rel — getff delivered it, you have since edited it, and the current template set no longer ships it, so getff leaves it as the project's own."
  fi
  return 0
}

# _refresh_dir_payload <src-dir> <dst-dir>
# The directory half of refresh_safe (ledger L-4).
#
# It used to be one line — `rm -rf "$dst"; cp -r "$src" "$dst"` — and the R1 divergence guard
# said so in its own header: «FILES ONLY. Directory payloads … stage nothing and are never
# flagged». That exemption made the issue-1481 casualty (a consumer edit destroyed silently on
# `--refresh`) not merely possible but GUARANTEED for every directory payload — the fences-fire
# fixtures and the runtime-bridge vendor tree — with no refresh-conflicts copy, no warning and
# no `--dry-run` preview, because the guard was bolted onto one code path instead of onto the
# per-file mechanism both paths share.
#
# Two passes:
#   (1) DELIVER — every file the framework ships goes back through refresh_safe at its own path,
#       so it gets the `.override.md` escape, the divergence guard, the preserve copy and the
#       baseline staging that a file payload gets. Writing each destination explicitly is also
#       what keeps #873 closed: nothing ever `cp -r`s a directory onto an existing directory,
#       so nothing can nest.
#   (2) SWEEP — a destination file the source no longer ships is removed ONLY when the
#       refresh-baseline manifest says the framework delivered it AND its bytes still match that
#       entry. Everything else — a consumer-authored file, a file predating the manifest, a
#       framework file the consumer has since edited — is unattributable to us, so it stays.
#       Keeping a file is reversible; deleting one is not (the whole point of issue 1481).
#
# Known cost of (2), accepted deliberately: on a consumer whose baseline predates a file the
# framework has since stopped shipping, that stale file is unattributable and survives
# indefinitely. The alternative — deleting what we cannot prove is ours — is the defect.
# What is NOT accepted is that it survives SILENTLY (ledger L-4b/L-4c): every kept file is now
# named by _report_dir_residue below, so the surviving-forever cost is at least readable. See
# that helper for why the naming lives here rather than in report_getff_orphans.
#
# A destination whose contents are ENTIRELY the framework's can opt out of (2)'s caution with the
# `framework-exclusive` third argument to refresh_safe; see its docstring for the one such
# destination and why its exclusivity is load-bearing.
#
# Empty source directories are not reproduced (the walk is `-type f`); git tracks no empty
# directories, and neither shipped payload contains one or any symlink (verified 2026-09-05).
_refresh_dir_payload() {
  local src="$1" dst="$2" exclusive="${3:-}" f rel cur kept=0
  while IFS= read -r -d '' f; do
    rel="${f#"$src"/}"
    refresh_safe "$f" "$dst/$rel"
  done < <(find "$src" -type f -print0 2>/dev/null)

  [ -d "$dst" ] || return 0
  while IFS= read -r -d '' f; do
    rel="${f#"$dst"/}"
    [ -e "$src/$rel" ] && continue                    # still shipped — pass (1) handled it
    case "$rel" in *.override.md) continue ;; esac    # a Layer-3 marker is the consumer's own
    if [ "$exclusive" != "framework-exclusive" ]; then
      _refresh_baseline_lookup "$f"
      cur=""
      if [ -n "$REFRESH_BASELINE_ENTRY" ]; then cur=$(_hash256 "$f") || cur=""; fi
      if [ -z "$REFRESH_BASELINE_ENTRY" ]; then
        kept=$((kept+1))
        _report_dir_residue "$f" "$dst" unattributable
        continue
      fi
      if [ "$cur" != "$REFRESH_BASELINE_ENTRY" ]; then
        kept=$((kept+1))
        _report_dir_residue "$f" "$dst" modified
        continue
      fi
    fi
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would remove: $f (framework-delivered, no longer shipped)"
      continue
    fi
    rm -f "$f"
    echo "  ✓ $f (removed — no longer shipped)"
  done < <(find "$dst" -type f -print0 2>/dev/null)

  if [ "$kept" -gt 0 ]; then
    echo "  · $dst: $kept file(s) kept and named above (getff removes only what the refresh-baseline attributes to it)"
  fi
  return 0
}

# deliver_getff_workflow <tpl-src> <dst>
# Delivers a getff CI workflow template (.github/workflows/getff-{python,cargo,go}.yml),
# substituting the consumer's actual default branch for the template's hard-coded `main`
# at install time. Closes the getff-honest-signals S4 defect class — a consumer whose
# default branch is `master` (or anything else) gets a workflow that actually triggers,
# not one that installs and silently never runs.
#
# Three detection branches:
#  1. Detection succeeds AND branch ≠ main → stream-substitute `branches: [main]` (×2:
#     push + pull_request) and `refs/heads/main` (×1: cancel-in-progress) into a temp,
#     then delegate the write to copy_safe/refresh_safe with the temp as the source.
#  2. Detection succeeds AND branch == main → byte-identical copy (no substitution; the
#     template is already correct for this consumer).
#  3. Detection fails (no remote / not a git repo / origin/HEAD unset) → PARK case
#     (getff-honest-signals-s4 kickoff §5). Recommended resolution A: loud stderr warning
#     + byte-identical to template. This is the architecturally-forced default — the
#     snapshot fingerprint invariant requires byte-identical no-remote bytes (mktemp-d
#     fixtures in tests/install-sh/snapshot.sh have no `origin` remote; Options B/C
#     would perturb the 13/0 baseline). Maintainer may flip to B (refuse) or C (env var
#     override) in review; the LOUD stderr warning surfaces the choice to the consumer
#     at install time (NOT a silent fallback — silent fallback IS the defect this stage
#     removes). [handoff:park:S4-no-remote — Option A implemented; review-flippable.]
#
# Detection mechanism: `git symbolic-ref refs/remotes/origin/HEAD` — the canonical
# git-native default-branch signal (set by `git remote set-head` or auto-set on clone).
# Zero new deps, no API calls (REUSE per build-first-reuse-default.md §1.1 own-stack-first).
#
# Delegate semantics: the helper routes its write through copy_safe (fresh path) or
# refresh_safe (refresh path, gated on GETFF_TOOLCHAIN_REFRESH=1), preserving every
# existing guarantee — skip-if-exists default, FORCE override, `.override.md` Layer-3
# consumer-ownership escape hatch, DRY_RUN, mkdir -p the parent. The caller has already
# filtered to one of the two paths via its outer if/else (REFUSE-LOUDLY for non-getff
# files at our namespaced destination fires BEFORE this helper runs).
#
# BSD/GNU-sed portable: writes to a temp file (no `-i`); uses `#` delimiter to avoid
# conflict with `/` in branch names (git ref-name charset excludes `#` so the delimiter
# is safe). Substitution patterns are LITERAL strings (`branches: \[main\]` with brackets
# escaped for BRE), not regexes — the three sites are stable across template bumps.
deliver_getff_workflow() {
  local tpl_src="$1" dst="$2"
  local detected_branch="" branch_source="origin/HEAD"

  # Detect default branch — pure read; safe under --dry-run and offline.
  if command -v git >/dev/null 2>&1 && [ -d "${PROJECT_ROOT:-.}" ]; then
    detected_branch=$(git -C "$PROJECT_ROOT" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's@^origin/@@') || detected_branch=""
    # P2 G4: a repo with NO remote at all works on the one branch it has — read the checked-out
    # branch (P1 run 2026-09-29: a `master` repo got a workflow on `main`). Only when HEAD has a
    # commit: an unborn HEAD's name is the machine's init.defaultBranch, not the project's. An
    # origin whose HEAD is unset keeps the warning — its checked-out branch may be a feature branch.
    if [ -z "$detected_branch" ] && [ -z "$(git -C "$PROJECT_ROOT" remote 2>/dev/null)" ] \
       && git -C "$PROJECT_ROOT" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
      detected_branch=$(git -C "$PROJECT_ROOT" symbolic-ref --quiet --short HEAD 2>/dev/null) || detected_branch=""
      branch_source="the checked-out branch (no origin remote)"
    fi
  fi

  # Prepare the source for the underlying delegate. Substitution needed ONLY when
  # detection succeeded AND branch differs from main; otherwise byte-identical.
  # Temp lives in mktemp (NOT next to $dst) — the delegate creates dirname($dst)
  # itself, so a sibling temp would race the mkdir. mktemp also avoids polluting
  # the consumer tree with `.getff-sub.*` residue if the delegate aborts.
  #
  # Sed delimiter choice: `~` (tilde) — forbidden in git branch names per `git
  # check-ref-format` rule 5 («cannot have ... tilde ~ ... anywhere»), so the
  # delimiter can never collide with the substituted value. Earlier draft used `#`
  # with a wrong claim that `#` is git-forbidden — it is NOT (only ~, ^, :, space,
  # \, *, ?, [, control chars are forbidden). `&` is also git-permitted but
  # sed-special in the replacement (means «entire match»); escape it via parameter
  # expansion. `\` is git-forbidden so no backslash-escape needed.
  local src_to_use="$tpl_src" _tmp=""
  if [ -n "$detected_branch" ] && [ "$detected_branch" != "main" ] && [ "$DRY_RUN" != "--dry-run" ]; then
    local esc_branch="${detected_branch//&/\\&}"
    _tmp=$(mktemp) || { echo "  ⚠ getff: mktemp failed — delivering template byte-identical (no substitution)" >&2; _tmp=""; }
    if [ -n "$_tmp" ]; then
      sed -e "s~branches: \[main\]~branches: [${esc_branch}]~g" \
          -e "s~refs/heads/main~refs/heads/${esc_branch}~g" \
          "$tpl_src" > "$_tmp"
      src_to_use="$_tmp"
    fi
  fi

  # Delegate the write — preserves copy_safe/refresh_safe semantics (skip-if-exists,
  # FORCE, .override.md, DRY_RUN). The caller's outer if/else has already filtered
  # to fresh-only or refresh-only; GETFF_TOOLCHAIN_REFRESH selects which delegate runs.
  if [ "${GETFF_TOOLCHAIN_REFRESH:-}" = "1" ]; then
    refresh_safe "$src_to_use" "$dst"
  else
    copy_safe "$src_to_use" "$dst"
  fi

  # Clean up the substituted temp file (if any). Template bytes are NEVER mutated.
  [ -n "$_tmp" ] && rm -f "$_tmp"

  # Emit a branch-context log line (complements the delegate's ✓/⊝/dry-run line).
  if [ -n "$detected_branch" ] && [ "$detected_branch" != "main" ]; then
    echo "    (getff: default branch '$detected_branch' substituted from template 'main')"
    [ "$branch_source" = "origin/HEAD" ] || echo "    (getff: branch '$detected_branch' read from $branch_source)"
  elif [ -n "$detected_branch" ]; then
    echo "    (getff: default branch 'main', byte-identical to template)"
  else
    # PARK case (kickoff §5): loud stderr warning — Option A (recommended).
    echo "  ⚠ getff: could not detect default branch (no origin remote or origin/HEAD unset);" >&2
    echo "    delivered workflow uses 'main' as the default branch — the install could not read the real one" >&2
  fi
}

# ─── Lane presence + per-lane delivered-set SSOT (report_getff_orphans support) ───────────────
# GETFF_LANES — every toolchain lane that delivers getff-header-marked files into the scan
# locations report_getff_orphans walks (consumer root, .getff/, .github/workflows/). The npm/ts
# lane delivers no header-marked file there, so it is deliberately absent.
GETFF_LANES="python cargo go"

# getff_lane_expected <lane> — the rel paths the CURRENT <lane> template set delivers, one per
# line. SINGLE SOURCE for both the active lane's own list and the OTHER lanes' lists that
# report_getff_orphans unions in on a polyglot consumer — the lane files call
# `report_getff_orphans <lane>` with no list precisely so the two can never drift apart.
# Kept honest empirically by the false-positive control arms of
# tests/install-sh/lane-orphan-residue.test.sh: a clean refresh must report ZERO orphans, so a
# path that drops out of this list while the lane still delivers it goes RED there.
getff_lane_expected() {
  case "$1" in
    python) printf '%s\n' 'ruff.toml' 'sgconfig.yml' 'getff-ruff.toml' \
                          '.getff/ruff-bans.toml' '.github/workflows/getff-python.yml' ;;
    cargo)  printf '%s\n' 'clippy.toml' 'getff-clippy.toml' 'deny.toml' 'getff-deny.toml' \
                          '.getff/Cargo.lints.toml' '.github/workflows/getff-cargo.yml' ;;
    go)     printf '%s\n' '.golangci.yml' 'getff-golangci.yml' '.github/workflows/getff-go.yml' ;;
    *)      : ;;   # unknown lane → empty set (never invents a path)
  esac
}

# getff_lane_installed <lane> — true when <lane> has a prior/current install in $PROJECT_ROOT.
# Dual signal, mirroring the --refresh auto-route arms in install.sh (which call this helper):
# the lane's install-log marker, OR a lane-exclusive getff-owned artefact, for consumers whose
# log was never written (dry-run install) or was removed. Read-only; safe under --dry-run.
getff_lane_installed() {
  case "$1" in
    python) [ -f "$PROJECT_ROOT/.getff-python-install.log" ] || [ -d "$PROJECT_ROOT/.getff/astgrep-rules" ] ;;
    cargo)  [ -f "$PROJECT_ROOT/.getff-cargo-install.log" ] \
              || { [ -f "$PROJECT_ROOT/clippy.toml" ] && grep -q 'generated by getff' "$PROJECT_ROOT/clippy.toml" 2>/dev/null; } ;;
    go)     [ -f "$PROJECT_ROOT/.getff-go-install.log" ] \
              || { [ -f "$PROJECT_ROOT/.golangci.yml" ] && grep -q 'generated by getff' "$PROJECT_ROOT/.golangci.yml" 2>/dev/null; } ;;
    *)      return 1 ;;
  esac
}

# ─── Shared toolchain-lane delivery machinery (ledger 1597 S-2) ──────────────────────────────
# The three toolchain layers (setup.d/45-python.sh, 46-cargo.sh, 47-go.sh) used to carry
# byte-near copies of four pieces of lane machinery: the delivery-log sink, the copy-or-refresh
# wrapper, the delivered-config path resolver, the CI-workflow cell and the rules-lock writer
# (~200 lines ×3; ledger S-2 — every cross-lane fix was a three-file edit, and the A2-3
# `|| _rc=$?` divergence is the live scar of exactly that). The bodies now live HERE, next to
# the GETFF_LANES SSOT they serve; the layers keep only what is genuinely lane-specific
# (collision-matrix cells with lane-specific message sets, firing self-checks — different
# tools/fixtures — and python's structurally different lock writer). layer-units.test.sh §4
# lists every _lane_* helper below in SSOT_FUNS, so a copy of a body back into a layer goes RED
# (the mechanical half of this dedupe; attention-is-not-a-mechanism §1).
#
# State contract: these helpers run inside the install.sh dispatcher scope (layers are sourced,
# not exec'd), so they read the same globals the per-lane bodies read — PROJECT_ROOT, DRY_RUN,
# GETFF_TOOLCHAIN_REFRESH — plus ONE lane-neutral sink variable, _LANE_LOG_FILE, which each
# deliver_*_toolchain entrypoint points at its per-lane audit log (.getff-<lane>-install.log —
# a getff_lane_installed marker, so the FILENAMES are load-bearing and stay per-lane). Only one
# lane ever runs per install.sh process (do_<lane>_lane exits after delivery), so the single
# sink cannot cross-contaminate lanes.

# _lane_log <msg> — delivery-log sink shared by all toolchain lanes: print to stdout (install
# progress) AND append to the consumer audit log ($_LANE_LOG_FILE) unless --dry-run. Was
# _py_log/_cargo_log/_go_log, three byte-identical bodies.
_lane_log() {
  echo "  $1"
  if [ "${DRY_RUN:-}" != "--dry-run" ] && [ -n "${_LANE_LOG_FILE:-}" ]; then
    printf '%s\n' "$1" >> "$_LANE_LOG_FILE"
  fi
}

# _lane_copy_or_refresh <src> <dst> [framework-exclusive] — FRAMEWORK-OWNED delivery shared by
# all toolchain lanes. On install: copy_safe (skip-if-exists → idempotent re-run). On --refresh
# (do_<lane>_lane sets GETFF_TOOLCHAIN_REFRESH=1): refresh_safe → OVERWRITE, so updated
# framework content reaches a brownfield consumer; refresh_safe honours a sibling
# <dst>.override.md (Layer-3 consumer ownership). Optional 3rd argument is forwarded verbatim to
# refresh_safe (`framework-exclusive` — see its docstring above); copy_safe never sees it (on
# the install path the destination is absent or skipped, so nothing is swept). Both branches
# carry the caller's source, so the refresh-covers-full-delivery gate (Check 4) sees the call as
# a delivery on BOTH paths. Was _py_copy_or_refresh/_cargo_copy_or_refresh/_go_copy_or_refresh.
_lane_copy_or_refresh() {
  if [ "${GETFF_TOOLCHAIN_REFRESH:-}" = "1" ]; then
    refresh_safe "$1" "$2" "${3:-}"
  else
    copy_safe "$1" "$2"
  fi
}

# _lane_delivered_config_path <owned-rel> <getff-ref-rel> — resolve which single-file config
# THIS lane delivered for the active collision cell: a getff-owned <owned-rel> (greenfield /
# idempotent — header present) → <owned-rel>; the REFUSE cell (consumer-authored file kept,
# ours shipped inert) → <getff-ref-rel>; pre-delivery / seam invocation with no getff artefact
# yet → best-effort <owned-rel> (every caller re-checks existence before use, so a missing path
# degrades loudly there, never silently here). Invariant (adapter-jig E2): the firing self-check
# proves the DELIVERED rules fire and the rules-lock fingerprints the DELIVERED artefact — never
# the consumer's own config. Was _cargo_delivered_clippy_path/_go_delivered_golangci_path.
_lane_delivered_config_path() {
  if [ -e "$PROJECT_ROOT/$1" ] && grep -q 'generated by getff' "$PROJECT_ROOT/$1" 2>/dev/null; then
    printf '%s' "$PROJECT_ROOT/$1"
  elif [ -e "$PROJECT_ROOT/$2" ]; then
    printf '%s' "$PROJECT_ROOT/$2"
  else
    printf '%s' "$PROJECT_ROOT/$1"
  fi
}

# _lane_deliver_ci <tpl> <wf-rel> <fresh-msg> <refreshed-msg> <gates> — the
# consumer CI-workflow cell shared by all toolchain lanes: ship the pinned gate template as a
# getff-NAMESPACED <wf-rel> (never the consumer's ci.yml). Collision policy (same class as the
# config cells): no file at our path → deliver via deliver_getff_workflow (getff-honest-signals
# S4 — substitutes the consumer's actual default branch for the template's hard-coded `main`);
# our own getff-generated file → idempotent no-op on install, re-deliver on --refresh (updated
# pins + re-detected branch reach a brownfield consumer; the getff-<lane>.yml.override.md
# Layer-3 escape hatch is preserved — the helper delegates to refresh_safe internally); a
# NON-getff file at our path → REFUSE-LOUDLY, never overwrite: the workflow is kept as it is and
# a NOT-wired line names <gates> (what the lane's CI runs) and why it is not in CI (Q4.7, operator
# directive 2026-09-28: a gap, never the commands to wire it by hand). Every message string is a
# caller argument so the per-lane log output stays lane-specific. Was
# _py_deliver_ci/_cargo_deliver_ci/_go_deliver_ci.
# _lane_getff_ci_runs <tpl-dir> <wf_rel> — 0 when the getff CI workflow at <wf_rel> is, or is about to
# be, getff's: the lane ships a CI template and the path is either absent (_lane_deliver_ci writes it)
# or carries the generated-by-getff marker. A consumer-owned file there is kept as it is (the REFUSE
# arm below), so a REFUSE cell's NOT-wired line must not claim the getff CI runs the bans (Q4.7).
_lane_getff_ci_runs() {
  local wf="$PROJECT_ROOT/$2"
  [ -f "$1/github-actions-ci.yml" ] || return 1
  [ ! -e "$wf" ] || grep -q 'generated by getff' "$wf" 2>/dev/null
}

_lane_deliver_ci() {
  local tpl="$1" wf_rel="$2" fresh_msg="$3" refreshed_msg="$4" gates="$5"
  local wf_dst="$PROJECT_ROOT/$wf_rel"

  if [ ! -f "$tpl/github-actions-ci.yml" ]; then
    _lane_log "⊝ no CI template at $tpl/github-actions-ci.yml — skipping CI delivery (rules still enforced locally)"
    return 0
  fi

  if [ -e "$wf_dst" ]; then
    if grep -q 'generated by getff' "$wf_dst" 2>/dev/null; then
      if [ "${GETFF_TOOLCHAIN_REFRESH:-}" = "1" ]; then
        # Framework-owned → deliver_getff_workflow re-detects the default branch on every
        # refresh; the env prefix keeps the refresh-covers-full-delivery gate's refresh-side
        # extraction honest (it keys on this literal form).
        GETFF_TOOLCHAIN_REFRESH=1 deliver_getff_workflow "$tpl/github-actions-ci.yml" "$wf_dst"
        _lane_log "$refreshed_msg"
      else
        _lane_log "⊝ $wf_rel already delivered by getff — no-op (idempotent)"
      fi
      return 0
    fi
    _lane_log "⚠ REFUSE CI: $wf_rel exists and is NOT getff-generated — kept as it is"
    note_not_wired "CI: $gates not in CI — $wf_rel is your own workflow, and getff does not change a workflow it did not write"
    return 0
  fi

  deliver_getff_workflow "$tpl/github-actions-ci.yml" "$wf_dst"
  _lane_log "$fresh_msg"
}

# _lane_write_toolchain_lock <lane> <cfg-noun> <cfg-path> <backend> <note> — the cargo/go
# rules-lock writer (ledger S-2; python's _py_write_rules_lock is deliberately NOT this body —
# different lock location, schema extras and a content-aware idempotent skip, see 45-python.sh).
# Writes .ai-factory/synthesizer-output/rules-lock.<lane>.json — a REPRODUCIBILITY RECORD
# (emittedAt + sourceFingerprint) whose fingerprint covers EVERY provenance input the lock body
# reads (A2-9): the DELIVERED config at <cfg-path> (per _lane_delivered_config_path — the
# getff-* reference in the REFUSE cell, never the consumer's own file), the ctx manifest (→
# `version`) and the generation-context fragments (→ `rules`); separator-free concatenation,
# absent inputs contribute nothing. Hashed through the single lib.sh _hash256 ladder (R-3);
# BOTH degrade triggers — no hash tool AND delivered-config-absent — warn LOUDLY to stderr and
# write the non-authoritative "sha256:unknown" constant (never silently trusted, never
# hard-failed: an optional auditability field is not an install precondition). Framework-owned,
# refresh-overwritten.
_lane_write_toolchain_lock() {
  local lane="$1" cfg_noun="$2" cfg="$3" backend="$4" note="$5"
  local lock_dir="$PROJECT_ROOT/.ai-factory/synthesizer-output"
  local lock="$lock_dir/rules-lock.$lane.json"
  # A2-9: BOTH provenance inputs are resolved HERE, at the top, because the sourceFingerprint
  # below AND the lock-body reads further down consume them — one path constant, never two.
  local _ctx="$lock_dir/generation-context.json"
  local _frag_dir="$lock_dir/generation-context"

  if [ "${DRY_RUN:-}" = "--dry-run" ]; then
    _lane_log "[dry-run] would write the $lane rules-lock → .ai-factory/synthesizer-output/rules-lock.$lane.json"
    return 0
  fi

  mkdir -p "$lock_dir"
  local fp="sha256:unknown"
  if [ -e "$cfg" ]; then
    # A2-9: the fingerprint must cover EVERY provenance input the lock body reads — the
    # delivered config, the ctx manifest (→ `version`) and the generation-context fragments
    # (→ `rules`). The inputs are concatenated SEPARATOR-FREE into one temp file and hashed
    # through the SAME single _hash256 call; with no manifest and no fragments the temp file
    # is byte-identical to the delivered config, so the recorded fingerprint is unchanged.
    local _hash_tmp _h _rf
    _hash_tmp=$(mktemp)
    {
      cat "$cfg"
      # The trailing `true` is load-bearing under install.sh's `set -euo pipefail`: the
      # optional inputs are ABSENT on any consumer that never ran a synthesizer producer, and
      # a failing `[ -f … ] &&` arm as the last command of this group would abort the lane.
      [ -f "$_ctx" ] && cat "$_ctx"
      if [ -d "$_frag_dir" ]; then
        for _rf in "$_frag_dir"/*.json; do
          [ -f "$_rf" ] || continue
          cat "$_rf"
        done
      fi
      true
    } > "$_hash_tmp"
    if _h=$(_hash256 "$_hash_tmp"); then
      fp="sha256:$_h"
    else
      echo "  ⚠ getff: no sha256 tool on PATH; $lane rules-lock sourceFingerprint is non-authoritative" >&2
      fp="sha256:unknown"
    fi
    rm -f "$_hash_tmp"
  else
    echo "  ⚠ getff: delivered $cfg_noun missing ($cfg); $lane rules-lock sourceFingerprint is non-authoritative" >&2
  fi
  local now
  now=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown)
  # `version` is a PLAN-LEVEL field keyed to `framework` (ResearchPlan {framework, version});
  # cargo/go are LANGUAGE lanes with no single framework dependency → no manifest today →
  # derived null is honest. The read is unconditional; the day a framework-specific plan is
  # synthesised, the manifest carries its version and the lock reports it — no code change.
  local _ctx_ver='null'
  if [ -f "$_ctx" ]; then
    # The trailing `|| true` is load-bearing under install.sh's `set -euo pipefail` (ultra-review
    # #1597 finding): a manifest without a "version" key exits grep 1, and one whose grep output
    # exceeds the 64KiB pipe buffer SIGPIPEs grep through `head -1` (141) — either status aborts
    # the lane after file delivery but BEFORE this lock write, leaving the `[ -n ] || 'null'`
    # fallback below dead code for exactly its intended case. Masking the status makes that
    # fallback reachable; the healthy path's extracted value is unchanged.
    _ctx_ver=$(grep -oE '"version"[[:space:]]*:[[:space:]]*("[^"]*"|null)' "$_ctx" | head -1 | sed -E 's/.*:[[:space:]]*//' || true)
  fi
  [ -n "$_ctx_ver" ] || _ctx_ver='null'
  # §3a option B / §6 fork 2: derive the per-rule slice from the fragment dir
  # (generation-context/<rule-id>.json, one per rule). Both lanes' ban surfaces are lint
  # config, not named ast-grep rule ids — the fragment dir is typically empty, so the derived
  # value is []. But it is DERIVED (the dir was scanned), not literal-printed.
  local _rules_json="[]"
  if [ -d "$_frag_dir" ]; then
    local _rf _rf_first=1
    _rules_json="["
    for _rf in "$_frag_dir"/*.json; do
      [ -f "$_rf" ] || continue
      if [ "$_rf_first" -eq 1 ]; then _rf_first=0; else _rules_json="$_rules_json, "; fi
      _rules_json="$_rules_json$(cat "$_rf")"
    done
    _rules_json="$_rules_json]"
  fi
  cat > "$lock" <<EOF
{
  "schemaVersion": 2,
  "framework": "$lane",
  "version": $_ctx_ver,
  "rules": $_rules_json,
  "backend": "$backend",
  "emittedAt": "$now",
  "sourceFingerprint": "$fp",
  "note": "$note"
}
EOF
  _lane_log "$lane rules-lock → .ai-factory/synthesizer-output/rules-lock.$lane.json (reproducibility record)"
}

# report_getff_orphans <lane> — adapter-jig C4 (no-orphan-residue).
# On a --refresh pass, scan the KNOWN getff delivery locations (consumer root, .getff/,
# .github/workflows/) for files carrying the getff ownership header ('generated by getff') that the
# CURRENT template set no longer delivers, and report each LOUDLY — never silently left active.
# Directory payloads are NOT covered here — the three scan globs below are all `-maxdepth 1` and
# never descend into one, and this helper runs only on the three toolchain lanes. Since ledger L-4
# only a `framework-exclusive` payload (`.getff/astgrep-rules`) is still swept wholesale; a SHARED
# payload keeps every file it cannot attribute, and those are named by _report_dir_residue inside
# the sweep itself (ledger L-4b/L-4c — the claim this comment used to make, that refresh_safe
# swept all directory payloads wholesale, stopped being true at L-4 and is why the residue class
# went unreported). This function covers the individually-delivered top-level files that per-file
# refresh can never sweep — the same root cause as the #882 npm barrel prune («do_refresh only
# ADD/OVERWRITEs the current stack's files, never removes a leftover»), on the python/cargo lanes.
# REPORT-ONLY by design (J2 decisions log #8): deleting consumer-tree files is the irreversible
# branch; the loud report satisfies the C4 «swept (or loudly reported)» contract. Files WITHOUT the
# getff header are never flagged — not ours to name. Read-only: safe under --dry-run.
#
# LANE-AWARE (A2-6): the three scan locations above are lane-AGNOSTIC — they hold every lane's
# deliveries side by side. Matching them against the ACTIVE lane's expected set alone made a
# polyglot consumer's `install.sh go --refresh` name the live python configs (ruff.toml,
# sgconfig.yml, .getff/ruff-bans.toml, .github/workflows/getff-python.yml) stale and tell the
# reader to «remove it manually» — a consumer, or an AI agent acting on the log, would delete live
# enforcement. So the expected set is the UNION of the active lane's paths and the paths of every
# OTHER lane that is actually installed in this tree (getff_lane_installed). A header-marked file
# belonging to NO installed lane is still a true orphan and is still reported — a lane that was
# uninstalled leaves no marker, so its residue keeps surfacing, which is the point of the report.
report_getff_orphans() {
  local lane="$1"
  local expected f rel other
  # space-delimited rel paths; no delivered path contains whitespace
  expected=" $(getff_lane_expected "$lane" | tr '\n' ' ') "
  for other in $GETFF_LANES; do
    [ "$other" = "$lane" ] && continue
    getff_lane_installed "$other" || continue
    expected="$expected$(getff_lane_expected "$other" | tr '\n' ' ') "
  done
  # Each find carries its own `|| true`: this group is a NON-LAST element of the scan pipeline
  # below, and under install.sh's `set -euo pipefail` set -e remains ACTIVE inside it — a find
  # whose target directory does not exist (every cargo/go consumer's `.getff/` — only python
  # delivers into it) exits 1 and used to abort report_getff_orphans mid-function, killing the
  # whole lane refresh rc=1 AFTER refresh_baseline_flush with no error line (pre-existing on
  # staging; surfaced by the F8 per-lane rc-parity proof). A trailing group-level `true` does
  # NOT fix this shape (set -e fires at the failing find, before it runs) — the guard must be
  # per-find. "Directory absent" is the expected case, not a scan failure.
  { find "$PROJECT_ROOT" -maxdepth 1 -type f \( -name '*.toml' -o -name '*.yml' -o -name 'getff-*' \) 2>/dev/null || true
    find "$PROJECT_ROOT/.getff" -maxdepth 1 -type f 2>/dev/null || true
    find "$PROJECT_ROOT/.github/workflows" -maxdepth 1 -type f -name 'getff-*.yml' 2>/dev/null || true
  } | LC_ALL=C sort | while IFS= read -r f; do
    grep -q 'generated by getff' "$f" 2>/dev/null || continue
    rel="${f#"$PROJECT_ROOT/"}"
    case "$expected" in
      *" $rel "*) ;;   # currently delivered — not an orphan
      *)
        echo "  ⚠ ORPHAN: $rel is getff-owned (header present) but the current $lane template set no longer delivers it."
        echo "    Stale artefact from a PRIOR getff version — left in place, because getff never deletes files in the project."
        ;;
    esac
  done
  # L-4e: the three globs above deliberately scan only getff's OWN delivery locations and stay at
  # -maxdepth 1, so they never descend into .getff/rules-research/ — and that directory is never
  # a refresh_safe destination either, so _report_dir_residue cannot see it. Yet its *.yml files
  # re-join into the live scan dir on EVERY delivery pass (_py_join_researched_rules,
  # setup.d/45-python.sh): a stale researched rule is enforced forever with zero mention in any
  # refresh output. Name the directory once when it exists — a read-only ⊝ line, awareness not
  # verdict: which individual researched rule is stale is the JOIN's judgment (barrel prune +
  # REFUSE-LOUDLY collision guard), not this scan's. NOT the ORPHAN: token — getff never
  # delivered anything here, so it is not an orphan of ours; and clean-tree arms of
  # lane-orphan-residue grep ORPHAN: to zero. Fires identically under --dry-run (read-only).
  if [ -d "$PROJECT_ROOT/.getff/rules-research" ]; then
    echo "  ⊝ .getff/rules-research/ is consumer-owned researched-rule storage — getff joins *.yml from it into .getff/astgrep-rules on every pass and never writes, sweeps, or prunes here, so its entries stay as the project left them."
  fi
  return 0
}

# ─── .ai-factory SoT (DESCRIPTION.md + ARCHITECTURE.md) materialization helpers ──────────────
# SSOT for the divergence-prone parts of materializing the AGENTS.md-referenced SoT pair, shared
# by the --full path (setup.d/30-templates.sh) and the --refresh path (install.sh do_refresh, #949).
# Both call sites keep their own copy_safe delivery lines (so the refresh-covers-full-delivery gate
# sees real per-file write-intent), but the stack→source map and the header rewrite live here once.
# Requires globals: STACK, PKG_ROOT (arch_sot_src_for_stack); DRY_RUN, FORCE (rewrite_arch_sot_header).

# arch_sot_src_for_stack — echo the ARCHITECTURE.md source template for the current $STACK.
# Unknown/empty stack falls back to the shared ts-server variant (never guesses a react-* preset).
arch_sot_src_for_stack() {
  case "$STACK" in
    react-next)   printf '%s\n' "$PKG_ROOT/packages/preset-next-15-canonical/templates/ARCHITECTURE.react-next.md" ;;
    react-spa)    printf '%s\n' "$PKG_ROOT/packages/preset-react-spa/templates/ARCHITECTURE.react-spa.md" ;;
    react-native) printf '%s\n' "$PKG_ROOT/packages/preset-react-native/templates/ARCHITECTURE.react-native.md" ;;
    *)            printf '%s\n' "$PKG_ROOT/packages/core/templates/shared/ARCHITECTURE.ts-server.md" ;;
  esac
}

# rewrite_arch_sot_header <dst> <existed_flag> — rewrite the ts-server "Drop into …" first line on
# the freshly-materialized .ai-factory/ARCHITECTURE.md COPY only (source templates serve other flows).
# Guard mirrors copy_safe's WRITE condition (not dry-run; freshly created OR --force-overwritten) so
# a consumer-edited ARCHITECTURE.md is never mutated. No-op for react-* variants (no "Drop into" line).
# sed -i.bak for BSD/GNU portability.
#
# The sed itself lives in _rewrite_arch_sot_header_inplace so the pre-overwrite divergence guard can
# reconstruct the DELIVERED bytes (src → rewrite) for its no-entry comparison — copy_safe deliveries
# that this rewrite post-processes must not be compared against the raw src (W1-A review MAJOR 1:
# pristine materialized ARCHITECTURE.md copies false-flagged as consumer-diverged).
_rewrite_arch_sot_header_inplace() {
  sed -i.bak -e 's#^> Drop into `.ai-factory/ARCHITECTURE.md` and override only what your project needs\. #> This install-generated starter IS your `.ai-factory/ARCHITECTURE.md` — edit it to match your project. #' "$1"
  rm -f "${1}.bak"
}

rewrite_arch_sot_header() {
  local dst="$1" existed="$2"
  if [ "$DRY_RUN" != "--dry-run" ] && { [ "$existed" -eq 0 ] || [ "$FORCE" = "--force" ]; }; then
    _rewrite_arch_sot_header_inplace "$dst"
  fi
}

# ─── Toolchain-lane agent surface (HO-3, one-button w2 docs hand-over) ───────────────────────
# The cargo/go lanes exit before the npm setup.d layer loop, so the curated agent surface the
# python lane delivers (setup.d/45-python.sh _py_deliver_agent_surface) was stranded on them: no
# passport, no rule-research skills/agents, no hooks — HO-3. The shared body lives here so the
# two thin lanes stay thin (S-2 doctrine); python keeps its own body until its delegation is a
# separate verified step (its flow interleaves python-only steps — rules-lock, local hook rung —
# and its fingerprints are the most-tested bytes in the tree).
# Refresh parity boundary copied from do_refresh's contract (install.sh do_refresh): refreshed =
# skills, agents, hooks, skill-context overrides, AI-USAGE-GUIDE.md, the gate script; copy_safe =
# DESCRIPTION*, integration-rules.md, tool-decisions.md. Every refreshed path keeps the Layer-3
# `<dst>.override.md` escape hatch (INSTALL-FOR-AI.md §Three-layer).
# Requires globals: PKG_ROOT, PROJECT_ROOT, FORCE, DRY_RUN, SKIPPED, PROFILE, WITH_AIF_SUITE,
# SHIPPED_DOCS (install.sh), UPSTREAM_BLOB_URL (lib.sh).

# _lane_plain_skill_deliver <slug> — a skill shipping from the REPO-ROOT skills/ payload (getff,
# tool-bootstrapping). No lib.sh copy helper reads that root (copy_skill_with_transform reads
# $PKG_ROOT/.claude/skills/), so this mirrors do_refresh's own arm for this root: same override
# check, wipe/copy/transform from _copy_tree_with_transform so the two cannot drift (ledger S-7).
_lane_plain_skill_deliver() {
  local slug="$1"
  local src="$PKG_ROOT/skills/$slug"
  local dst="$PROJECT_ROOT/.claude/skills/$slug"
  local override="${dst}.override.md"
  [ -d "$src" ] || return 0
  if [ "${GETFF_TOOLCHAIN_REFRESH:-}" = "1" ]; then
    if [ -e "$override" ]; then
      if [ "$DRY_RUN" = "--dry-run" ]; then
        echo "  [dry-run] would skip: .claude/skills/$slug (.override.md — consumer-owned)"
      else
        echo "  ⊝ .claude/skills/$slug (.override.md — consumer-owned, keeping)"
      fi
      return 0
    fi
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would refresh: $src → $dst"
      return 0
    fi
  else
    if [ -e "$dst" ] && [ "$FORCE" != "--force" ]; then
      SKIPPED+=("$dst")
      if [ "$DRY_RUN" = "--dry-run" ]; then
        echo "  [dry-run] would skip: .claude/skills/$slug (exists)"
      else
        echo "  ⊝ .claude/skills/$slug (exists — skipping)"
      fi
      return 0
    fi
    if [ "$DRY_RUN" = "--dry-run" ]; then
      # W1-A review MAJOR 2 (cold-review 2026-10-05): the dry-run arm never reaches
      # _copy_tree_with_transform's guard, so a diverged copy under --force showed only
      # "would copy". Preview the guard when the dst exists (= the --force overwrite
      # case; a greenfield copy overwrites nothing) — setup.d/10-skills.sh:22-24 pattern.
      # Read-only under --dry-run. Transform parity: the delivered tree's .md are
      # post-processed by _copy_tree_with_transform.
      if [ -e "$dst" ]; then
        _pre_overwrite_guard "$src" "$dst" transform
      fi
      echo "  [dry-run] would copy: $src → $dst"
      return 0
    fi
  fi
  _copy_tree_with_transform "$src" "$dst"
  if [ "${GETFF_TOOLCHAIN_REFRESH:-}" = "1" ]; then
    echo "  ✓ .claude/skills/$slug/ (refreshed, cross-refs rewritten to ${UPSTREAM_BLOB_URL})"
  else
    echo "  ✓ .claude/skills/$slug/ (cross-refs rewritten to ${UPSTREAM_BLOB_URL})"
  fi
}

# _lane_agent_copy_or_refresh <src> <dst> — a single markdown artefact that needs the internal-ref
# transform after it is written (the curated sub-agents). The transform must run ONLY on a file
# this pass actually wrote: transforming a consumer-owned file that copy_safe skipped, or one kept
# by an `.override.md`, would rewrite bytes we do not own (20-agents.sh:41-46 contract). Explicit
# `if`s everywhere — a trailing `A && B` under install.sh's `set -euo pipefail` returns 1 and
# aborts the lane (the A2-3 defect class).
_lane_agent_copy_or_refresh() {
  local src="$1" dst="$2"
  local _writes=1
  [ -f "$src" ] || return 0
  if [ -e "${dst%.md}.override.md" ]; then
    _writes=0
  fi
  if [ "${GETFF_TOOLCHAIN_REFRESH:-}" = "1" ]; then
    refresh_safe "$src" "$dst"
  else
    if [ -e "$dst" ] && [ "$FORCE" != "--force" ]; then
      _writes=0
    fi
    # md-refs parity (W1-A round 2): the transform below post-processes the freshly-written copy,
    # so the divergence guard must compare against the TRANSFORMED bytes.
    copy_safe "$src" "$dst" md-refs
  fi
  if [ "$_writes" = 1 ] && [ "$DRY_RUN" != "--dry-run" ] && [ -f "$dst" ]; then
    transform_internal_refs "$dst"
  fi
}

# _lane_deliver_agent_surface <lane> — the curated agent surface for a thin toolchain lane:
# skills (getff, tool-bootstrapping, rule-research, rule-tests), agents (rule-researcher,
# rule-test-author), hooks (deps-hash-check, inject-matching-rule + lib/hook-live.sh), .mcp.json,
# AGENTS.md, the .ai-factory/ subtree incl. the materialized passport (.ai-factory/DESCRIPTION.md,
# the HO-5 region template), the docs-gate script the passport's Workflow section names, and the
# session-settings offer. Parts this lane does not deliver yet are named «not yet delivering the
# design» through note_not_wired (HO-3), never dropped silently.
_lane_deliver_agent_surface() {
  local lane="$1"
  echo "▶ Agent surface (skills / agents / hooks / .mcp.json / AGENTS.md / .ai-factory/) — HO-3"

  # ── Skills (4-skill curated subset) ──────────────────────────────────────────
  # getff + tool-bootstrapping ship from repo-root skills/ (their SKILL.md up-dir refs dangle on a
  # consumer tree without the transform pass); rule-research + rule-tests from .claude/skills/.
  mkdir_safe "$PROJECT_ROOT/.claude/skills"
  local _lane_skill
  for _lane_skill in getff tool-bootstrapping; do
    _lane_plain_skill_deliver "$_lane_skill"
  done
  for _lane_skill in rule-research rule-tests; do
    if [ "${GETFF_TOOLCHAIN_REFRESH:-}" = "1" ]; then
      refresh_skill_with_transform "$_lane_skill"
    else
      copy_skill_with_transform "$_lane_skill"
    fi
  done

  # ── Agents (2-agent curated subset) ──────────────────────────────────────────
  # The rule-research pair the one-beat research loop needs; the other agents are npm-lane
  # concerns (setup.d/20-agents.sh).
  mkdir_safe "$PROJECT_ROOT/.claude/agents"
  local _lane_agent
  for _lane_agent in rule-researcher rule-test-author; do
    _lane_agent_copy_or_refresh "$PKG_ROOT/agents/${_lane_agent}.md" \
                                "$PROJECT_ROOT/.claude/agents/${_lane_agent}.md"
  done

  # ── Hooks: deps-hash-check (UserPromptSubmit) + inject-matching-rule (register_imr_hooks) ──
  mkdir_safe "$PROJECT_ROOT/.claude/hooks"
  local _lane_settings="$PROJECT_ROOT/.claude/settings.json"
  local _lane_dhc_src="$PKG_ROOT/packages/core/hooks/deps-hash-check.sh"
  local _lane_dhc_dst="$PROJECT_ROOT/.claude/hooks/deps-hash-check.sh"
  if [ -f "$_lane_dhc_src" ]; then
    _lane_copy_or_refresh "$_lane_dhc_src" "$_lane_dhc_dst"
    chmod_safe +x "$_lane_dhc_dst" 2>/dev/null || true
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would: register deps-hash-check as UserPromptSubmit hook in .claude/settings.json"
    else
      register_cc_hook "$_lane_settings" "UserPromptSubmit" 'bash .claude/hooks/deps-hash-check.sh' "deps-hash-check"
    fi
  fi
  local _lane_imr_src="$PKG_ROOT/.claude/hooks/inject-matching-rule.sh"
  local _lane_imr_dst="$PROJECT_ROOT/.claude/hooks/inject-matching-rule.sh"
  if [ -f "$_lane_imr_src" ]; then
    _lane_copy_or_refresh "$_lane_imr_src" "$_lane_imr_dst"
    chmod_safe +x "$_lane_imr_dst" 2>/dev/null || true
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would: register inject-matching-rule on PostToolUse:Edit|Write|MultiEdit|Read, PreToolUse:Bash, SessionStart:compact in .claude/settings.json"
    else
      register_imr_hooks "$_lane_settings"
    fi
  fi
  # lib/hook-live.sh — the liveness lib inject-matching-rule's prelude sources; without it the
  # plugin copy runs too and the rule is injected twice (spec 2026-09-28 D12).
  local _lane_hl_src="$PKG_ROOT/.claude/hooks/lib/hook-live.sh"
  if [ -f "$_lane_hl_src" ]; then
    mkdir_safe "$PROJECT_ROOT/.claude/hooks/lib"
    _lane_copy_or_refresh "$_lane_hl_src" "$PROJECT_ROOT/.claude/hooks/lib/hook-live.sh"
  fi

  # ── .mcp.json (context7 + deepwiki) — the only delivery channel on this lane (no 05-mcp.sh) ──
  add_getff_mcp_servers "$PROJECT_ROOT/.mcp.json"

  # ── AGENTS.md — same co-owned fenced-section wrapper as the npm lane (30-templates.sh) ──
  install_agents_md "$PKG_ROOT/packages/core/templates/shared/AGENTS.md.template" "$PROJECT_ROOT/AGENTS.md"

  # ── .ai-factory/ agent-surface subtree ───────────────────────────────────────
  # The passport template + the materialized passport carry the ONE marked goal region (HO-5):
  # no stack-specific content lives in either any more, so the SAME bytes serve every lane.
  mkdir_safe "$PROJECT_ROOT/.ai-factory/rules"
  mkdir_safe "$PROJECT_ROOT/.ai-factory/orchestrator-prompts"
  copy_safe "$PKG_ROOT/packages/core/templates/shared/DESCRIPTION.template.md" "$PROJECT_ROOT/.ai-factory/DESCRIPTION.template.md"
  copy_safe "$PKG_ROOT/packages/core/templates/shared/integration-rules.md" "$PROJECT_ROOT/.ai-factory/rules/integration-rules.md"
  if [ "$FORCE" = "--force" ] && _tool_decisions_pristine "$PKG_ROOT/skills/tool-bootstrapping/templates/tool-decisions.md.template" "$PROJECT_ROOT/.ai-factory/tool-decisions.md"; then
    copy_safe "$PKG_ROOT/skills/tool-bootstrapping/templates/tool-decisions.md.template" "$PROJECT_ROOT/.ai-factory/tool-decisions.md" suppress-no-entry
  else
    copy_safe "$PKG_ROOT/skills/tool-bootstrapping/templates/tool-decisions.md.template" "$PROJECT_ROOT/.ai-factory/tool-decisions.md"
  fi
  # AI Usage Guide — refresh-aware: the ONE .ai-factory/ content doc do_refresh also refreshes.
  _lane_copy_or_refresh "$PKG_ROOT/packages/core/templates/shared/AI-USAGE-GUIDE.md" "$PROJECT_ROOT/.ai-factory/AI-USAGE-GUIDE.md"

  # Materialize the AGENTS.md-referenced SoT — the passport itself. copy_safe (no-clobber):
  # consumer-editable content doc from first landing.
  copy_safe "$PKG_ROOT/packages/core/templates/shared/DESCRIPTION.template.md" "$PROJECT_ROOT/.ai-factory/DESCRIPTION.md"
  # ARCHITECTURE / RULES — not yet delivering the design on this lane (HO-3): the lane ships its
  # linter configs (clippy/deny, golangci) but no architecture starter and no RULES.md renderer,
  # so both names are recorded, not dropped. The ARCHITECTURE arm probes so a future
  # templates/<lane>/ARCHITECTURE.md starts delivering without an edit here.
  local _lane_arch_src="$PKG_ROOT/packages/core/templates/$lane/ARCHITECTURE.md"
  if [ -f "$_lane_arch_src" ]; then
    copy_safe "$_lane_arch_src" "$PROJECT_ROOT/.ai-factory/ARCHITECTURE.$lane.md"
    local _lane_arch_dst="$PROJECT_ROOT/.ai-factory/ARCHITECTURE.md"
    local _lane_arch_existed=0
    if [ -e "$_lane_arch_dst" ]; then _lane_arch_existed=1; fi
    copy_safe "$_lane_arch_src" "$_lane_arch_dst" arch-header
    rewrite_arch_sot_header "$_lane_arch_dst" "$_lane_arch_existed"
  else
    note_not_wired ".ai-factory/ARCHITECTURE.md — not yet delivering the design: the $lane lane ships no architecture starter yet (the agent drafts one from your code)"
  fi
  note_not_wired ".ai-factory/RULES.md — not yet delivering the design: the $lane lane delivers its linter config but no rendered rule list yet"

  # skill-context overrides (replicates 20-agents.sh:66-79 + the python lane's profile gate).
  local _lane_doc _lane_sc
  for _lane_doc in ${SHIPPED_DOCS[@]+"${SHIPPED_DOCS[@]}"}; do
    case "$_lane_doc" in
      packages/core/templates/shared/skill-context/*/SKILL.md)
        _lane_sc="${_lane_doc#packages/core/templates/shared/skill-context/}"; _lane_sc="${_lane_sc%/SKILL.md}"
        # Same suite-gate as 20-agents.sh:73-75 — aif-orchestrator-discipline pairs with the gated
        # orchestrator-worker-discipline agent (not in this curated subset, so this skips too).
        if [ "$_lane_sc" = "aif-orchestrator-discipline" ] && [ "${PROFILE:-core}" != "factory" ] \
          && [ -z "${WITH_AIF_SUITE:-}" ] \
          && [ ! -e "$PROJECT_ROOT/.ai-factory/skill-context/$_lane_sc/SKILL.md" ]; then continue; fi
        mkdir_safe "$PROJECT_ROOT/.ai-factory/skill-context/$_lane_sc"
        install_skill_context "$PKG_ROOT/$_lane_doc" "$PROJECT_ROOT/.ai-factory/skill-context/$_lane_sc/SKILL.md" ;;
    esac
  done

  # ── The docs gate the passport's Workflow section names (HO-4) ───────────────
  # Unconditional, needs no extra install — a passport referencing a script the lane did not
  # deliver would be a dangling first impression (the python lane's pre-existing gap, PR-noted).
  mkdir_safe "$PROJECT_ROOT/scripts"
  _lane_copy_or_refresh "$PKG_ROOT/packages/core/audit-self/audit-ai-docs.sh" "$PROJECT_ROOT/scripts/audit-ai-docs.sh"
  chmod_safe +x "$PROJECT_ROOT/scripts/audit-ai-docs.sh" 2>/dev/null || true

  # ── Session settings (only on the pre-launch «yes») — same helper as 12-session-settings.sh ──
  # The layer loop never runs on this lane, so this is the only delivery channel here.
  # shellcheck source=/dev/null
  . "$PKG_ROOT/setup.d/session-settings.sh"
  apply_session_settings "$PROJECT_ROOT"

  echo "  ✓ Agent surface delivery complete"
}

# GH #531 (reopen): non-destructive .prettierignore merge. copy_safe skips-if-exists, so a
# BROWNFIELD consumer with a pre-existing .prettierignore never received the AIF exclusions →
# generated .ai-factory/RULES.md (+ RULES.react-next.md, .claude/settings.json, the eslint-rules-
# local barrel) stayed un-ignored → `prettier --check .` re-broke on the non-format-stable table.
# Behaviour:
#   - no consumer file        → copy the shipped file byte-identical (greenfield path unchanged).
#   - consumer file exists     → append a marker-delimited block of AIF entries the consumer does
#                                NOT already have (dedup), wrapped in begin/end markers.
#   - block already present     → no-op (idempotent on re-install; begin-marker count stays 1).
#   - --force                   → overwrite wholesale (same as copy_safe under --force).
# Plain bash — NO yq, NO new dependency, NOT the yq-based _aif_yq_wire workflow-merge routine.
merge_prettierignore() {
  local src="$1"
  local dst="$2"

  # --force: behave like copy_safe (overwrite wholesale).
  if [ "$FORCE" = "--force" ]; then
    # W1-A review MAJOR 1: .prettierignore legitimately carries framework-managed marker blocks
    # APPENDED after the copy_safe delivery (our AIF block below + ignore_shipped_configs'
    # shipped-configs block), so the guard's raw-src comparison would false-flag every pristine
    # installed copy as consumer-diverged. Prove pristine-modulo-blocks here and suppress the
    # no-entry claim for exactly that case; a genuinely consumer-edited file keeps the claim.
    if [ -e "$dst" ] && _prettierignore_pristine "$src" "$dst"; then
      copy_safe "$src" "$dst" suppress-no-entry
    else
      copy_safe "$src" "$dst"
    fi
    return 0
  fi

  # No consumer file → greenfield: copy byte-identical (defer entirely to copy_safe).
  if [ ! -e "$dst" ]; then
    copy_safe "$src" "$dst"
    return 0
  fi

  # Consumer file EXISTS → non-destructive merge. Detect whether the managed block already exists;
  # the collect-and-deliver logic below is SHARED for both cases — only the WRITE differs (insert
  # into the existing block vs. append a fresh one).
  #
  # GH #890: the marker's presence must NOT short-circuit delivery. The previous early-return made
  # the block run-once — frozen at whatever the shipped template had the first time it merged, so a
  # NEW shipped pattern (e.g. #889's .ai-factory/ARCHITECTURE.*.md) could never reach an already-
  # installed consumer via repeat --full or --refresh (only --force, which overwrites wholesale
  # above). Genuine idempotency (mirroring the sibling ignore_shipped_configs, which already
  # re-diffs per line) re-checks for missing patterns on every run and inserts them into the block.
  local marker_present=0
  grep -qxF "$PRETTIERIGNORE_BEGIN" "$dst" && marker_present=1

  # Collect shipped entries not already present verbatim ANYWHERE in the consumer file. Ignore blank
  # lines and comments from the shipped source (only real ignore patterns get merged).
  local missing=()
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      '' | '#'*) continue ;;
    esac
    grep -qxF "$line" "$dst" || missing+=("$line")
  done < "$src"

  # Nothing to add (consumer already has every AIF pattern) → genuine idempotent no-op.
  if [ "${#missing[@]}" -eq 0 ]; then
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would skip merge: $dst (already has every AIF pattern)"
    else
      echo "  ⊝ $dst (already has every AIF .prettierignore pattern — nothing to merge)"
    fi
    return 0
  fi

  if [ "$DRY_RUN" = "--dry-run" ]; then
    if [ "$marker_present" -eq 1 ]; then
      echo "  [dry-run] would add ${#missing[@]} new AIF pattern(s) into the existing block in: $dst"
    else
      echo "  [dry-run] would merge ${#missing[@]} AIF pattern(s) into: $dst"
    fi
    return 0
  fi

  if [ "$marker_present" -eq 1 ]; then
    # GH #890: an existing block → INSERT the missing patterns immediately before the END marker so
    # the block stays SINGLE (no duplicate marker — the f15 begin-marker-count==1 invariant). Rewrite
    # via a temp file with a pure read-loop (bash-3.2 / BSD-tool safe: no sed path-escaping, no awk
    # array-passing).
    local _tmp="${dst}.aif-merge.$$"
    local _emitted=0 _l
    while IFS= read -r _l || [ -n "$_l" ]; do
      if [ "$_emitted" -eq 0 ] && [ "$_l" = "$PRETTIERIGNORE_END" ]; then
        printf '%s\n' "${missing[@]}"
        _emitted=1
      fi
      printf '%s\n' "$_l"
    done < "$dst" > "$_tmp"
    # Fallback: BEGIN present but END absent (corrupt file, or a prior install interrupted between the
    # BEGIN/patterns/END printfs of the append path below — that write is NOT atomic). Never lose the
    # patterns silently (which would also make the ✓ echo a lie); append them + a fresh END so the
    # block self-heals and the next run is a clean no-op.
    if [ "$_emitted" -eq 0 ]; then
      {
        printf '%s\n' "${missing[@]}"
        printf '%s\n' "$PRETTIERIGNORE_END"
      } >> "$_tmp"
    fi
    mv "$_tmp" "$dst"
    echo "  ✓ $dst (added ${#missing[@]} new AIF .prettierignore pattern(s) to the existing block)"
  else
    # No block yet → append a fresh marker-delimited block. Ensure a trailing newline before it.
    [ -n "$(tail -c1 "$dst")" ] && printf '\n' >> "$dst"
    {
      printf '%s\n' "$PRETTIERIGNORE_BEGIN"
      printf '%s\n' "${missing[@]}"
      printf '%s\n' "$PRETTIERIGNORE_END"
    } >> "$dst"
    echo "  ✓ $dst (merged ${#missing[@]} AIF .prettierignore pattern(s))"
  fi
}

# GH #531 (reopen, config-mismatch): conditionally ignore the framework CONFIG files install
# actually SHIPPED. Unlike the SOURCE patterns in the static .prettierignore template (framework-
# namespace files a consumer never owns: eslint-rules-local/, packages/core/hooks/, scripts/audit-
# r4.ts), these configs ship at a consumer-ownable path and MIGHT be consumer-authored — copy_safe
# keeps the consumer's version when one already exists (and records it in SKIPPED). So we ignore a
# config ONLY when it is NOT in SKIPPED (we shipped it fresh, formatted to OUR Prettier config —
# printWidth 80 / singleQuote / no plugins — which a consumer's own .prettierrc would reject). A
# consumer-authored config (copy_safe-skipped) stays format-checked: never silently hidden.

_prettierignore_in_skipped() {
  local needle="$1" s
  # Library-only callers can have no dispatcher SKIPPED array at all.
  # Absent and empty both mean no recorded skipped paths, including on bash 3.2.
  # Preserve each path as one argument, using the delivery helpers' guarded expansion.
  for s in ${SKIPPED[@]+"${SKIPPED[@]}"}; do
    [ "$s" = "$needle" ] && return 0
    # Prefix match: SKIPPED may hold a DIRECTORY (e.g. a consumer-owned skill dir kept by
    # copy_skill_with_transform) — any file inside it is consumer-owned too.
    case "$needle" in "$s"/*) return 0 ;; esac
  done
  return 1
}

ignore_shipped_configs() {
  local ign="$PROJECT_ROOT/.prettierignore"
  [ -e "$ign" ] || return 0   # no consumer .prettierignore at all → nothing to extend
  # Framework configs that ship at a consumer-ownable path. Each is ignored ONLY if shipped fresh.
  local candidates=(
    "eslint.config.mjs" "eslint.config.rn-common.mjs" "vitest.config.ts" "tsconfig.json" "playwright.config.ts"
    ".dependency-cruiser.mjs" "stryker.config.json" ".lintstagedrc.json"
    ".github/workflows/ci.yml" ".github/workflows/workflow-integrity.yml" ".github/workflows/getff-rules.yml"
  )
  # GH #807: a #793/#796 multi-stack monorepo ships per-workspace configs (apps/*/eslint.config.mjs,
  # deeper */*/eslint.config.mjs, and the RN */eslint.config.rn-common.mjs) — root basenames above do
  # NOT cover them, so prettier --check . reflowed them and format:check went RED. Discover the
  # per-workspace configs the multi-stack branch (40-configs.sh) wrote and fold them into candidates
  # at their RELATIVE paths. The same fresh-vs-SKIPPED guard below applies — a consumer-authored
  # per-workspace config (copy_safe-SKIPPED) stays format-checked; only shipped-fresh ones are ignored.
  # (Single `while`, no nested pipe + no single-line `case */*` — bash 3.2 on macOS mis-parses that
  # combination; the slash test below is the bash-3.2-safe equivalent.)
  while IFS= read -r _abs; do
    [ -n "$_abs" ] || continue
    _wsrel="${_abs#"$PROJECT_ROOT"/}"
    # workspace-nested only: if stripping a leading `*/` leaves the path unchanged it has no slash
    # → it is a root-level basename, already covered by the static candidates list above → skip.
    [ "$_wsrel" = "${_wsrel#*/}" ] && continue
    candidates+=("$_wsrel")
  done < <(
    find "$PROJECT_ROOT" -name node_modules -prune -o -name .git -prune -o \
         -path "$PROJECT_ROOT/.claude/worktrees" -prune -o \
         \( -name 'eslint.config.mjs' -o -name 'eslint.config.rn-common.mjs' \) -print 2>/dev/null
  )
  # Shipped .claude agents/skills markdown (2026-07-11): transform_internal_refs rewrites their
  # repo-relative links to blob URLs at install time, which shifts markdown TABLE cell widths —
  # the installed copies are no longer prettier-format-stable under ANY config (fresh-install
  # validate smoke went RED on .claude/agents/capability-reuse-auditor.md with zero consumer
  # edit). Same framework-vendored class as GH #531/#884. Enumerate ONLY from OUR shipping
  # sources ($PKG_ROOT agents/ + skill dirs), never a blanket .claude/** find — a consumer's own
  # custom agent/skill must stay format-checked. The fresh-vs-SKIPPED guard below (now
  # dir-prefix-aware) keeps consumer-owned same-name copies checked too.
  local _src _slug
  for _src in "$(role_source_root)"/*.md; do
    [ -f "$_src" ] || continue
    candidates+=(".claude/agents/$(basename "$_src")")
    candidates+=(".agents/roles/$(basename "$_src")" ".agents/skills/$(basename "$_src" .md)/SKILL.md")
    candidates+=(".zcode/agents/$(basename "$_src")")
  done
  for _src in "$PKG_ROOT"/.claude/skills/*/ "$PKG_ROOT"/skills/*/; do
    [ -d "$_src" ] || continue
    _slug=$(basename "$_src")
    [ -d "$PROJECT_ROOT/.claude/skills/$_slug" ] || continue
    while IFS= read -r _abs; do
      [ -n "$_abs" ] || continue
      candidates+=("${_abs#"$PROJECT_ROOT"/}")
      candidates+=(".agents/procedures/$_slug/${_abs#"$PROJECT_ROOT/.claude/skills/$_slug"/}")
      candidates+=(".zcode/skills/$_slug/${_abs#"$PROJECT_ROOT/.claude/skills/$_slug"/}")
    done < <(find "$PROJECT_ROOT/.claude/skills/$_slug" -name '*.md' -print 2>/dev/null | LC_ALL=C sort)
    # LC_ALL=C sort: find's output order is filesystem-dependent (macOS APFS vs Linux ext4
    # return different orders) — unsorted entries made the generated .prettierignore hash
    # differ between the local snapshot capture and CI's byte-identical compare.
  done
  # Common delivered Markdown undergoes the same link transform as its native
  # entries. Keep generated/vendor files outside the consumer formatter while
  # retaining the existing per-path SKIPPED guard for consumer customizations.
  for _slug in getff tool-bootstrapping $GETFF_SKILLS_CORE $GETFF_SKILLS_ENV $GETFF_SKILLS_FACTORY; do
    candidates+=(".agents/skills/$_slug/SKILL.md")
  done
  # Portable helpers, schemas, rubrics and vendored styles share the exact delivery
  # population with ESLint. Customized and overridden destinations remain checked.
  local _portable_rel
  while IFS= read -r _portable_rel; do
    [ -z "$_portable_rel" ] || candidates+=("$_portable_rel")
  done < <(getff_portable_owned_paths)
  local fresh=() rel
  for rel in "${candidates[@]}"; do
    [ -e "$PROJECT_ROOT/$rel" ] || continue                       # not shipped for this stack/preset
    _prettierignore_in_skipped "$PROJECT_ROOT/$rel" && continue   # consumer owned it → keep checking
    # GH #2142 CODE-REPAIR: the getff-rules workflow ships ONLY inside the drivable generic
    # branch (40-configs.sh); no other route attempts its delivery, so an existing file there is
    # the CONSUMER's and no SKIPPED entry exists to prove a keep. Admit this one candidate only
    # on the framework's actual delivery record (getff_delivered — same-run staging, or a flushed
    # baseline manifest entry from an earlier install): absence from SKIPPED alone is not
    # ownership evidence on a route that delivered nothing, else a ts-server or non-drivable-
    # generic consumer's own workflow lands in .prettierignore and its formatting coverage is
    # silently weakened. The SKIPPED check above keeps outranking this gate, so a real consumer
    # keep on a DELIVERING route stays format-checked even when bytes happen to match the template.
    if [ "$rel" = ".github/workflows/getff-rules.yml" ] && ! getff_delivered "$PROJECT_ROOT/$rel"; then
      continue
    fi
    grep -qxF "$rel" "$ign" && continue                           # already ignored (idempotent re-install)
    fresh+=("$rel")
  done
  [ "${#fresh[@]}" -eq 0 ] && return 0
  if [ "$DRY_RUN" = "--dry-run" ]; then
    echo "  [dry-run] would ignore ${#fresh[@]} freshly-shipped framework config(s) in $ign"
    return 0
  fi
  [ -n "$(tail -c1 "$ign")" ] && printf '\n' >> "$ign"
  {
    printf '%s\n' "$PRETTIERIGNORE_CFG_BEGIN"
    printf '%s\n' "${fresh[@]}"
    printf '%s\n' "$PRETTIERIGNORE_CFG_END"
  } >> "$ign"
  echo "  ✓ $ign (ignored ${#fresh[@]} freshly-shipped framework config(s); consumer-authored configs kept format-checked)"
}

# Idempotent mkdir -p that respects --dry-run.
mkdir_safe() {
  if [ "$DRY_RUN" = "--dry-run" ]; then
    echo "  [dry-run] would mkdir: $1"
    return 0
  fi
  mkdir -p "$1"
}

# chmod that respects --dry-run.
chmod_safe() {
  if [ "$DRY_RUN" = "--dry-run" ]; then
    return 0
  fi
  chmod "$@"
}

# Detect the consumer's package manager from corepack / workspace / lockfile signals present
# AT INSTALL TIME. The explicit package.json "packageManager" field (corepack source of truth)
# wins; else workspace/lock markers (pnpm-workspace.yaml exists pre-install in a monorepo even
# before the lockfile lands — R-S4-3 note below); else npm. Echoes one of: npm | pnpm | yarn.
# node-optional: the field check is skipped when node is absent (markers still resolve). SSOT —
# shared by patch_stryker_package_manager() and the §8 dev-dep install so the two never drift.
detect_pm() {
  local _pm _field
  if [ -f "$PROJECT_ROOT/pnpm-lock.yaml" ] || [ -f "$PROJECT_ROOT/pnpm-workspace.yaml" ]; then
    _pm="pnpm"
  elif [ -f "$PROJECT_ROOT/yarn.lock" ] || [ -f "$PROJECT_ROOT/.yarnrc.yml" ]; then
    _pm="yarn"
  else
    _pm="npm"
  fi
  if command -v node >/dev/null 2>&1 && [ -f "$PROJECT_ROOT/package.json" ]; then
    _field=$(AIF_PJ="$PROJECT_ROOT/package.json" node -e 'try{const m=(JSON.parse(require("fs").readFileSync(process.env.AIF_PJ,"utf8")).packageManager||"").split("@")[0];if(["npm","pnpm","yarn"].includes(m))process.stdout.write(m)}catch{}' 2>/dev/null || true)
    [ -n "$_field" ] && _pm="$_field"
  fi
  printf '%s' "$_pm"
}

# _detect_stack_from_pkg — classify the consumer's stack from package.json dependency signals.
# Pure bash + grep, NODE-FREE: install.sh runs BEFORE the consumer installs deps, so this must not
# depend on `node` being present (node-optional install-time repo-read model — same posture as
# detect_pm above, packages/core/audit-self/detect-r2-boundary.sh, and the expo-detect in
# setup.d/40-configs.sh, all of which read package.json with grep, not node).
# SSOT — this is the single stack detector; both the install.sh stack-pick (fresh `--yes`/`--full`
# auto-detect, GH #780) and 15-companions-stack.sh consume it, so the signal logic never drifts.
# Signal order is most-specific-first: react-native → next → react → typescript → unknown.
# The grep anchor '"<dep>"[[:space:]]*:' matches a package.json dependency KEY exactly (the closing
# quote excludes prefixes — '"react"' does NOT match '"react-native":' / '"react-dom":', and a
# string VALUE like "next build" is not matched — there is no '"next":' key there).
# Trade-off vs a node deps-only parse: grep scans the WHOLE file, so a signal key in
# peer/optional/overrides (or, rarely, a same-named "scripts" key) also counts. For a realistic
# consumer package.json this is equal-or-more-inclusive and never the #780 "silent wrong install"
# failure (an app peer-depending on next is next-related); the install path fail-louds only on
# `unknown`, never on a mis-detect.
# Reads <target>/package.json (target defaults to $PROJECT_ROOT). Echoes exactly one of:
#   react-native | react-next | react-spa | ts-server | unknown
# I-2 (§13.5): the optional <target> arg lets the per-workspace walk (_detect_stacks_per_workspace)
# classify each workspace dir; the no-arg form is unchanged (back-compat — the I-1 install stack-pick
# and 15-companions-stack.sh both call it no-arg → $PROJECT_ROOT).
# W2: classify framework files first; project names onto the existing four-preset interface.
_detect_stack_name() {
  local target="${1:-$PROJECT_ROOT}"
  local pkg="$target/package.json"
  [ -f "$pkg" ] || { echo "unknown"; return; }
  if grep -qE '"react-native"[[:space:]]*:' "$pkg"; then echo "react-native"; return; fi
  local f
  for f in astro.config.mjs astro.config.js astro.config.ts astro.config.cjs astro.config.json; do
    if [ -f "$target/$f" ]; then echo "astro"; return; fi
  done
  if grep -qE '"@sveltejs/kit"[[:space:]]*:' "$pkg"; then echo "svelte-kit"; return; fi
  for f in svelte.config.js svelte.config.ts svelte.config.mjs; do
    if [ -f "$target/$f" ] && [ -d "$target/src/routes" ]; then echo "svelte-kit"; return; fi
  done
  for f in svelte.config.js svelte.config.ts svelte.config.mjs; do
    if [ -f "$target/$f" ]; then echo "svelte"; return; fi
  done
  if   grep -qE '"next"[[:space:]]*:'       "$pkg"; then echo "react-next"
  elif grep -qE '"react"[[:space:]]*:'      "$pkg"; then echo "react-spa"
  elif grep -qE '"typescript"[[:space:]]*:' "$pkg"; then echo "ts-server"
  else echo "unknown"; fi
}

_name_to_preset() {
  case "$1" in
    react-native|react-next|react-spa|ts-server) echo "$1" ;;
    *) echo "unknown" ;;
  esac
}

_detect_stack_from_pkg() {
  _name_to_preset "$(_detect_stack_name "${1:-$PROJECT_ROOT}")"
}

# _workspace_pkg_dirs [root] — enumerate workspace package directories (those that contain a
# package.json) for the multi-stack monorepo case (§13.5, I-2 Layer 1). NODE-FREE, no yq/pnpm/turbo
# dependency: install runs BEFORE the consumer's `pnpm install`, so this must not depend on a package
# manager being present (same node-optional posture as _detect_stack_from_pkg / detect_pm above).
# Convention: expand the immediate children of the 5 conventional workspace container roots —
# apps packages services libs modules — the SAME set as the arch:check target resolver in
# setup.d/lib.sh:3471-3479, so the two never drift. Keeps only children that carry a package.json (a
# workspace package is a dir WITH a package.json; a sibling dir without one is not enumerated).
# Exotic/custom workspace roots outside the convention are not enumerated — they fall back to
# single-root detection, the same coverage boundary 70-deps.sh accepts. Reads $root (default
# $PROJECT_ROOT). Echoes each workspace dir RELATIVE to $root, one per line (so Layer 2 can scope
# `applies-to <dir>/**`); echoes nothing for a flat / single-root repo (no conventional workspace).
_workspace_pkg_dirs() {
  local root="${1:-$PROJECT_ROOT}" container path name
  for container in apps packages services libs modules; do
    [ -d "$root/$container" ] || continue
    for path in "$root/$container"/*/; do
      [ -d "$path" ] || continue                 # no glob match → literal '*/', skip
      [ -f "${path}package.json" ] || continue   # workspace package := dir WITH a package.json
      name=$(basename "$path")
      printf '%s/%s\n' "$container" "$name"
    done
  done
  return 0
}

# _detect_stacks_per_workspace [root] — the §13.5 Layer-1 deliverable: walk each workspace package
# dir (_workspace_pkg_dirs) × per-dir _detect_stack_from_pkg → echo `dir<TAB>stack` per workspace,
# one line each (mirrors the single-root DETECTED_STACK echo in 15-companions-stack.sh). A
# per-workspace `unknown` (a workspace whose package.json matches no stack signal) is KEPT in the map
# as a re-checkable marker — never dropped, never `exit 1` (the §13.5 fork-2 default; persisting that
# marker on disk is Layer 2, out of scope here). Echoes nothing for a flat / single-root repo (no
# workspace dirs) — the caller falls back to the single-root _detect_stack_from_pkg (the I-1 path).
_detect_stacks_per_workspace() {
  local root="${1:-$PROJECT_ROOT}" reldir stack
  while IFS= read -r reldir; do
    [ -n "$reldir" ] || continue
    stack=$(_detect_stack_from_pkg "$root/$reldir")
    printf '%s\t%s\n' "$reldir" "$stack"
  done < <(_workspace_pkg_dirs "$root")
  return 0
}

# _resolve_workspace_stacks [root] — P0.3 (ultrareview) config-PLACEMENT resolver. Wraps the PURE
# _detect_stacks_per_workspace map and applies the config-placement precedence per workspace so a
# dependency-hoisting monorepo (pnpm hoists a shared `typescript` to the ROOT package.json, leaving
# every workspace's own package.json signal-free → `unknown`) still lands a working eslint config
# instead of the observed silent zero-config install (lint crashes rc=2 → pre-commit blocks every
# commit). This is DELIBERATELY separate from _detect_stacks_per_workspace, which stays a pure
# detector: the 99-finalize synth-wire routing + R2 scoping consume the raw own-signal map and must
# NOT inherit placement fallbacks (routing a stack's live rule into a signal-free workspace is a
# different, wider decision). Precedence per workspace (verbatim from the brief):
#   own package.json signal  >  explicit positional $STACK ($STACK_EXPLICIT=1)  >  root signal  >  unknown
# Emits `dir<TAB>stack<TAB>provenance` per workspace, provenance ∈ {own, explicit-arg, root-fallback,
# unknown}, so the caller can show WHY each workspace got its stack. A still-unknown workspace (own
# unknown AND no explicit arg AND root unknown) stays `unknown` — the §13.5 fork-2 KEPT re-checkable
# marker, never a per-workspace exit 1 (the _detect_stacks_per_workspace doc above is binding); the
# AGGREGATE zero-configs-placed loud-fail lives in the caller (setup.d/40-configs.sh), not here.
# NODE-FREE (delegates to the grep-based _detect_stack_from_pkg). Reads globals STACK + STACK_EXPLICIT
# (both optional — guarded with :- so lib-only / test callers under `set -u` don't abort).
_resolve_workspace_stacks() {
  local root="${1:-$PROJECT_ROOT}" reldir stack prov rootstack
  rootstack=$(_detect_stack_from_pkg "$root")
  while IFS=$'\t' read -r reldir stack; do
    [ -n "$reldir" ] || continue
    if [ "$stack" != "unknown" ]; then
      prov="own"                                                   # 1. workspace's own signal wins
    elif [ "${STACK_EXPLICIT:-}" = "1" ] && [ -n "${STACK:-}" ]; then
      # shellcheck disable=SC2153  # STACK is install.sh's global stack selector (set before sourcing)
      stack="$STACK"; prov="explicit-arg"                          # 2. user typed `./setup <stack>`
    elif [ "$rootstack" != "unknown" ]; then
      stack="$rootstack"; prov="root-fallback"                     # 3. hoisting-aware root signal
    else
      stack="unknown"; prov="unknown"                              # 4. still-unknown → kept marker
    fi
    printf '%s\t%s\t%s\n' "$reldir" "$stack" "$prov"
  done < <(_detect_stacks_per_workspace "$root")
  return 0
}

# The shipped stryker.config.json hardcodes "packageManager": "npm" (the template can't
# self-detect). Patch the COPIED config in place to match the consumer's lockfile so a
# pnpm/yarn consumer doesn't get an npm-locked mutation run. Non-destructive: rewrites only
# the packageManager key. Guarded on --dry-run and on node availability (no node → leave npm).
#
# The substitution itself lives in _patch_stryker_package_manager_inplace so the pre-overwrite
# divergence guard can reconstruct the DELIVERED bytes (src → patch) for its no-entry comparison:
# the copy_safe delivery at the 40-configs.sh call sites is post-processed by this patch, and
# comparing a pristine patched config against the RAW template would false-flag it as
# consumer-diverged on a pre-manifest --force run (same defect class as the arch-header and
# md-refs parities). Byte-changing only on pnpm/yarn consumers — on npm the template value makes
# the substitution a no-op — which is why the false claim was pnpm/yarn-only.
_patch_stryker_package_manager_inplace() {
  local _f="$1" _pm
  command -v node >/dev/null 2>&1 || return 0
  [ -f "$_f" ] || return 0
  # R-S4-3: install.sh runs BEFORE the consumer's `npm/pnpm install` in the canonical flow,
  # so a lockfile may not exist yet (a pnpm monorepo would silently stay "npm"). Detect from
  # signals present AT INSTALL TIME: the explicit package.json "packageManager" field (corepack
  # source of truth) wins; else workspace/lock markers (pnpm-workspace.yaml exists pre-install
  # in a monorepo); else npm. A flat pnpm consumer with neither marker nor field still defaults
  # npm — re-run install after the lockfile lands, or set package.json "packageManager".
  # Detected from PROJECT_ROOT signals, so the reconstruction on a temp copy yields the same
  # value the real delivery writes.
  _pm=$(detect_pm)   # SSOT detector (lockfile/workspace/corepack signals; see detect_pm above)
  # GH #531: rewrite ONLY the packageManager VALUE in place (string-substitution), NOT a full
  # JSON.stringify re-serialize. The template ships prettier-clean (short arrays collapsed to one
  # line); JSON.stringify(,,2) would re-expand those arrays and break `prettier --check` on the
  # consumer. A targeted value swap preserves the template's prettier formatting byte-for-byte.
  AIF_STRYKER_CFG="$_f" AIF_STRYKER_PM="$_pm" node -e '
    const fs = require("fs");
    const p = process.env.AIF_STRYKER_CFG;
    const pm = process.env.AIF_STRYKER_PM;
    const src = fs.readFileSync(p, "utf8");
    const out = src.replace(/("packageManager"\s*:\s*")[^"]*(")/, `$1${pm}$2`);
    if (out !== src) fs.writeFileSync(p, out);
  '
}

patch_stryker_package_manager() {
  _cfg="$PROJECT_ROOT/stryker.config.json"
  if [ "$DRY_RUN" = "--dry-run" ]; then
    echo "  [dry-run] would set stryker packageManager from consumer lockfile"
    return 0
  fi
  command -v node >/dev/null 2>&1 || return 0
  [ -f "$_cfg" ] || return 0
  _patch_stryker_package_manager_inplace "$_cfg"
  echo "  ✓ stryker packageManager → $(detect_pm)"
}

# consumer_source_roots <dir> — the top-level directories that hold a project's own code when it
# has NO src/ (lib/; app/ + components/ + lib/, the create-next-app and Expo layouts without src/),
# space-separated in glob order. Nothing when src/ exists or no directory holds code yet. Not code
# roots: build output and static assets, end-to-end test directories (Playwright and Cypress specs
# are not vitest's), and the directories getff itself delivers into. Glob-safe names only — the
# result is spliced into glob patterns.
consumer_source_roots() {
  local dir="$1" d name roots=""
  [ -d "$dir/src" ] && return 0
  for d in "$dir"/*/; do
    [ -d "$d" ] || continue
    name=$(basename "$d")
    case "$name" in
      node_modules | dist | build | out | coverage | public | e2e | cypress | playwright \
        | packages | scripts | tests | eslint-rules-local) continue ;;
    esac
    case "$name" in *[!A-Za-z0-9._-]*) continue ;; esac
    if [ -n "$(find "$d" -name node_modules -prune -o -type f \( -name '*.ts' -o -name '*.tsx' \
      -o -name '*.mts' -o -name '*.cts' -o -name '*.js' -o -name '*.jsx' -o -name '*.mjs' \
      -o -name '*.cjs' \) -print -quit 2>/dev/null)" ]; then
      roots="${roots:+$roots }$name"
    fi
  done
  if [ -n "$roots" ]; then printf '%s\n' "$roots"; fi
  return 0
}

# _rewrite_vitest_source_roots_inplace <file> — anchor a vitest config's quoted `src/**/` globs on
# the project's own source roots: one root → `lib/**/`, several → `{app,components,lib}/**/`.
# Every such glob moves together (test include and exclude, coverage include and exclude), so the
# config stays self-consistent; directory-scoped keys (`src/domain/**` thresholds,
# `src/app/**/page.tsx`) and the `@` alias are left as they are. A no-op for a src/ project and for
# one with no code yet. Reads $PROJECT_ROOT's layout, not the file's directory, so _expected_post's
# temp-copy reconstruction derives the same roots the delivery did.
_rewrite_vitest_source_roots_inplace() {
  local f="$1" roots anchor tmp
  [ -f "$f" ] || return 0
  roots=$(consumer_source_roots "${PROJECT_ROOT:-.}")
  [ -n "$roots" ] || return 0
  case "$roots" in
    *" "*) anchor="{$(printf '%s' "$roots" | tr ' ' ',')}" ;;
    *) anchor="$roots" ;;
  esac
  tmp=$(mktemp) || return 0
  if sed "s#\\(['\"]\\)src/\\*\\*/#\\1${anchor}/**/#g" "$f" > "$tmp" 2>/dev/null; then
    cat "$tmp" > "$f"
  fi
  rm -f "$tmp"
  return 0
}

# rewrite_vitest_source_roots <src> <dst> — run right after `copy_safe <src> <dst> vitest-layout`
# (Q4.5, 2026-09-28: layout assumptions are fixed by class, from the layout). Every preset's
# vitest.config.ts anchors its globs on src/, so a project that keeps its code in lib/ got «No test
# files found» from `npm test` and a RED validate right after install. Rewrites ONLY the bytes
# copy_safe wrote this run: a skipped dst (the consumer's own config, or an earlier delivery the
# consumer now owns — vitest.config.ts is never refreshed) is left alone, as is anything that is
# not the template's bytes.
rewrite_vitest_source_roots() {
  local src="$1" dst="$2" s
  [ "${DRY_RUN:-}" = "--dry-run" ] && return 0
  { [ -f "$dst" ] && cmp -s "$src" "$dst"; } || return 0
  for s in ${SKIPPED[@]+"${SKIPPED[@]}"}; do
    [ "$s" = "$dst" ] && return 0
  done
  _rewrite_vitest_source_roots_inplace "$dst"
  if ! cmp -s "$src" "$dst"; then
    echo "  ✓ vitest.config.ts test globs → $(consumer_source_roots "${PROJECT_ROOT:-.}" | sed 's#\([^ ]*\)#\1/#g') (this project has no src/)"
  fi
  return 0
}

# Canonical procedure sources. The consumer bootstrapping procedure deliberately
# retains its public native name while differing from contributor bootstrapping.
procedure_source() {
  local slug="$1" owner="$1"
  [ "$slug" != "tool-bootstrapping" ] || owner="tool-bootstrapping-consumer"
  if [ -d "$PKG_ROOT/.agents/procedures/$owner" ]; then
    printf '%s\n' "$PKG_ROOT/.agents/procedures/$owner"
  elif [ "$slug" = "getff" ] || [ "$slug" = "tool-bootstrapping" ]; then
    printf '%s\n' "$PKG_ROOT/skills/$slug"
  else
    printf '%s\n' "$PKG_ROOT/.claude/skills/$slug"
  fi
}

role_source_root() {
  if [ -d "$PKG_ROOT/.agents/roles" ]; then printf '%s\n' "$PKG_ROOT/.agents/roles";
  else printf '%s\n' "$PKG_ROOT/agents"; fi
}

# copy_skill_with_transform <skill-slug>
# Copies .claude/skills/<slug>/ to the consumer and rewrites repo-internal markdown
# cross-refs to GitHub blob URLs (transform_internal_refs). Used for pipeline + its
# orchestration companion skills (dispatcher / aif-doctor / template-audit) — every one
# carries ](../../../{docs,packages,README}) refs that would dangle on a consumer tree.
# Honors --force (skip-if-exists default) and --dry-run, matching copy_safe semantics.
copy_skill_with_transform() {
  local slug="$1"
  local src; src="$(procedure_source "$slug")"
  local dst="$PROJECT_ROOT/.claude/skills/$slug"
  if [ -e "$dst" ] && [ "$FORCE" != "--force" ]; then
    SKIPPED+=("$dst")
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would skip: .claude/skills/$slug (exists)"
    else
      echo "  ⊝ .claude/skills/$slug (exists — skipping)"
    fi
    return 0
  fi
  if [ "$DRY_RUN" = "--dry-run" ]; then
    # W1-A: read-only divergence preview — same would-flag/aggregate vocabulary as the real
    # run (the guard writes nothing under --dry-run), so `--dry-run --force` predicts exactly
    # the files the force pass would flag/preserve. The plain-skills arms (getff /
    # tool-bootstrapping, which bypass this verb) preview the guard in their OWN dry-run
    # branches (setup.d/10-skills.sh install arm, install.sh do_refresh arm — W1-A review
    # MAJOR 2), so the preview contract holds for every skill delivery path.
    if [ -e "$dst" ]; then _pre_overwrite_guard "$src" "$dst" transform; fi
    echo "  [dry-run] would copy: $src → $dst (+ transform internal refs)"
    return 0
  fi
  # Wipe, recopy, rewrite repo-internal cross-refs in all .md files to GitHub blob URLs.
  # The divergence pass before the wipe lives inside _copy_tree_with_transform (GH #1540).
  _copy_tree_with_transform "$src" "$dst"
  echo "  ✓ .claude/skills/$slug/ (cross-refs rewritten to ${UPSTREAM_BLOB_URL})"
}

# refresh_skill_with_transform <slug>
# Like copy_skill_with_transform but with refresh_safe semantics for directories.
# The override signal for a skill directory is <dst_dir>.override.md (e.g.
# .claude/skills/pipeline.override.md signals consumer-owned pipeline skill).
refresh_skill_with_transform() {
  local slug="$1"
  local src; src="$(procedure_source "$slug")"
  local dst="$PROJECT_ROOT/.claude/skills/$slug"
  local override="${dst}.override.md"
  [ -d "$src" ] || return 0
  if [ -e "$override" ]; then
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would skip: .claude/skills/$slug (.override.md — consumer-owned)"
    else
      echo "  ⊝ .claude/skills/$slug (.override.md — consumer-owned, keeping)"
    fi
    return 0
  fi
  if [ "$DRY_RUN" = "--dry-run" ]; then
    # W1-A: read-only divergence preview (see copy_skill_with_transform) — under --dry-run the
    # caller never reaches _copy_tree_with_transform's own guard, so the preview runs it here.
    _pre_overwrite_guard "$src" "$dst" transform
    echo "  [dry-run] would refresh: $src → $dst (+ transform internal refs)"
    return 0
  fi
  # The divergence pass before the wipe lives inside _copy_tree_with_transform (GH #1540: skill
  # trees used to be rm -rf'd with no guard — the exact "cannot distinguish" gap the docs
  # described for them).
  _copy_tree_with_transform "$src" "$dst"
  echo "  ✓ .claude/skills/$slug/ (refreshed, cross-refs rewritten to ${UPSTREAM_BLOB_URL})"
}

# _rule_basename_consumer_owned <basename>
# Exit 0 IFF the eslint-rules-local/<basename>.{ts,mjs,d.ts} triple must be treated as the
# CONSUMER's (ledger L-5): true when any present member of the triple is absent from the
# refresh-baseline manifest (we cannot prove we delivered it) or no longer matches its recorded
# hash (the consumer adapted it). Exit 1 only when every present member is a pristine framework
# delivery — the one case where removing it is ours to do.
#
# What this replaces: ownership decided by BASENAME COLLISION with any framework rules dir, a
# heuristic reworked across five fix-of-fix commits (#880 -> #887 -> #1503 -> #1505 -> #1548)
# while the same umbrella was building the actual ownership record. A consumer's copy-and-adapt
# of a same-named preset rule was deleted with one info line, on EVERY non-dry-run pass, without
# ever consulting the divergence guard that every other overwrite path consults.
#
# All-or-nothing over the triple on purpose: deleting half a consumer's rule — say the .mjs while
# keeping their .ts — is a worse outcome than leaving a stray file behind.
_rule_basename_consumer_owned() {
  local eb="$1" f h
  for f in "$PROJECT_ROOT/eslint-rules-local/$eb.ts" \
           "$PROJECT_ROOT/eslint-rules-local/$eb.mjs" \
           "$PROJECT_ROOT/eslint-rules-local/$eb.d.ts"; do
    [ -e "$f" ] || continue
    _refresh_baseline_lookup "$f"
    [ -n "$REFRESH_BASELINE_ENTRY" ] || return 0
    h=$(_hash256 "$f") || return 0
    [ "$h" = "$REFRESH_BASELINE_ENTRY" ] || return 0
  done
  return 1
}

# generate_eslint_barrel
# #876 groundwork: single source of truth for the eslint-rules-local/index.mjs barrel generator
# + the #838 stack-scoped fences-fire fixture prune. Extracted VERBATIM (byte-identical output)
# from setup.d/40-configs.sh's former inline block — see the "why" comments that precede its call
# site there for the barrel-generation rationale (Variant A / fix #752, FQA S1-A W1).
# Precondition: call AFTER the eslint-rules-local/ rule files AND the scripts/fences-fire-fixtures/
# directory are in place — it reads the on-disk rule set and prunes fixtures whose rule is not in
# this stack's barrel.
# #882: also prunes eslint-rules-local/*.ts files that don't belong to the CURRENT $STACK before
# regenerating barrel content — closes the gap where a prior install/refresh with a DIFFERENT
# --stack left a stray preset-rule file that got silently re-registered into the barrel. Fix
# lives here (not in the copy loops in setup.d/40-configs.sh / install.sh's do_refresh) — see
# docs/superpowers/specs/2026-07-03-eslint-barrel-stack-prune-design.md "Rejected: consolidate
# the stack→dirs mapping into a new shared function" for why this stays a small, isolated
# mapping rather than a shared helper touching those two working call sites.
# Self-no-ops on --dry-run (the `if [ -z "$DRY_RUN" ]; then … fi` guard is INSIDE the helper, so
# callers don't need to guard). Called by BOTH setup.d/40-configs.sh (copy path) and do_refresh in
# install.sh (refresh path, #876) — do not duplicate this logic at either call site.
# Reads globals: PROJECT_ROOT, PKG_ROOT, DRY_RUN, STACK.
generate_eslint_barrel() {
  local _barrel _rf _b _camel _m _mstem _rid _rkey
  local _valid_dirs _vd _vf _valid_basenames _ef _eb
  local _fw_dir _fw_f _fw_basenames _ln _cb _kc _kept_pairs _kept_names _kept_n
  local _owned_barrel_rules _owned_rule_present
  if [ -z "$DRY_RUN" ]; then
    _barrel="$PROJECT_ROOT/eslint-rules-local/index.mjs"
    # The consumer owns the whole barrel when its sibling marker is present.
    # Keep its exact bytes and rule files, but still prune freshly delivered
    # framework fixtures below against the barrel that will actually execute.
    if [ -e "$_barrel.override.md" ]; then
      echo "  ⊝ eslint-rules-local/index.mjs (.override.md — consumer-owned, keeping)"
    else

    # #882: prune stray rule files from a DIFFERENT stack before generating barrel content below,
    # so a stranded rule from a prior install/refresh isn't re-registered. Small, isolated mapping
    # (not shared with the copy loops) — see design doc note above.
    _valid_dirs="packages/core/eslint-rules"
    # STACK is install.sh's global stack selector (set before this file is sourced), unrelated
    # to the lowercase `stack` local in _detect_stacks_per_workspace() above; shellcheck flags it
    # only because this is $STACK's first reference in THIS file, with no local assignment to see.
    # shellcheck disable=SC2153
    case "$STACK" in
      react-next) _valid_dirs="$_valid_dirs packages/preset-next-15-canonical/eslint-rules" ;;
    esac
    _valid_basenames=" "
    for _vd in $_valid_dirs; do
      for _vf in "$PKG_ROOT/$_vd"/*.ts; do
        [ -e "$_vf" ] || continue
        case "$_vf" in *.test.ts|*.d.ts|*/index.ts) continue ;; esac
        _valid_basenames="$_valid_basenames $(basename "$_vf" .ts) "
      done
    done
    # issue 1481 criterion, computed BEFORE the prune so the prune can reuse it (issue 1519):
    # a rule basename is FRAMEWORK-ATTRIBUTABLE iff it exists as a rule .ts in at least one
    # framework rules dir (core + all presets, across ALL stacks, not just the current
    # $STACK). Absent from every framework dir → consumer-owned → never pruned.
    _fw_basenames=" "
    for _fw_dir in "$PKG_ROOT"/packages/core/eslint-rules "$PKG_ROOT"/packages/*/eslint-rules; do
      [ -d "$_fw_dir" ] || continue
      for _fw_f in "$_fw_dir"/*.ts; do
        [ -e "$_fw_f" ] || continue
        case "$_fw_f" in *.test.ts|*.d.ts|*/index.ts) continue ;; esac
        _fw_basenames="$_fw_basenames $(basename "$_fw_f" .ts) "
      done
    done
    for _ef in "$PROJECT_ROOT"/eslint-rules-local/*.ts; do
      [ -e "$_ef" ] || continue
      case "$_ef" in *.d.ts) continue ;; esac
      _eb=$(basename "$_ef" .ts); [ "$_eb" = "index" ] && continue
      case "$_valid_basenames" in
        *" $_eb "*) ;;  # valid for this stack — keep
        *)
          # issue 1519: prune ONLY framework-attributable strays (#882 unchanged). A
          # basename absent from EVERY framework rules dir is consumer-owned (issue 1481
          # criterion) — its files are the consumer's own work and stay untouched, silently.
          case "$_fw_basenames" in
            *" $_eb "*)
              # ledger L-5: a basename collision proves the NAME is ours, never that the FILE is.
              # Ownership comes from the delivery manifest (_rule_basename_consumer_owned).
              if _rule_basename_consumer_owned "$_eb"; then
                echo "  · kept rule [$_eb] — locally modified or not framework-delivered (consumer-owned)"
              else
                rm -f "$PROJECT_ROOT/eslint-rules-local/$_eb.ts" \
                      "$PROJECT_ROOT/eslint-rules-local/$_eb.mjs" \
                      "$PROJECT_ROOT/eslint-rules-local/$_eb.d.ts"
                echo "  · pruned stale rule [$_eb] — not part of the $STACK stack"
              fi
              ;;
          esac
          ;;
      esac
    done

    # issue 1481 casualty 2: preserve CONSUMER-added barrel entries across regeneration.
    # A consumer hand-extends index.mjs with their own rule imports (compiled .mjs with NO .ts —
    # the no-tsc consumer reality, setup.d/40-configs.sh:449-454); regenerating from the on-disk
    # framework .ts set used to silently drop every such entry. Criterion (the issue's own):
    # an entry survives iff its rule basename is NOT framework-attributable — i.e. absent as a
    # rule .ts from EVERY framework rules dir (core + all presets, across ALL stacks, not just
    # the current $STACK). That keeps the #882 cross-stack prune intact: a stray rule from a
    # DIFFERENT --stack IS framework-attributable → still pruned and dropped, exactly as before.
    # An entry whose module is missing on disk after the prune above is dropped (dead import),
    # not preserved — a barrel entry pointing at a missing module kills ALL rules on config load.
    # With zero consumer entries the generated barrel is byte-identical to the pre-1481 output.
    # ($_fw_basenames is computed ABOVE the prune loop — issue 1519 — and reused here.)
    _kept_pairs=""
    _kept_names=" "
    if [ -f "$_barrel" ]; then
      while IFS= read -r _ln; do
        # Matches ONLY the generated import shape "import { camel } from './basename.mjs';" —
        # basename kebab-case per the file/key convention recorded at the 40-configs call site.
        _cb="$(printf '%s\n' "$_ln" | sed -n "s/^import { \(.*\) } from '\.\/\([a-z0-9-]*\)\.mjs';$/\2 \1/p")"
        [ -n "$_cb" ] || continue
        _kc="${_cb#* }"; _cb="${_cb%% *}"
        case "$_kept_names" in *" $_cb "*) continue ;; esac        # already kept — first entry wins
        # A PRISTINE framework rule is regenerated below, so its hand-copied entry is dropped
        # here. A consumer-owned one (ledger L-5) is not regenerated by anything — dropping its
        # entry would leave their surviving .mjs on disk and unloadable, which is the prune
        # defect moved one layer up.
        case "$_fw_basenames" in
          *" $_cb "*) _rule_basename_consumer_owned "$_cb" || continue ;;
        esac
        # issue 1519 RP-1b: a basename with a .ts on disk gets the CANONICAL entry from the
        # generation loops below — keeping the hand-added entry here too would emit a
        # duplicate import binding → hard ESM SyntaxError → the barrel fails to load and
        # EVERY rule dies. The 1481 preservation mechanism exists for entries generation
        # CANNOT see (the .mjs-only no-tsc consumer); an entry generation already covers is
        # redundant by construction.
        [ -f "$PROJECT_ROOT/eslint-rules-local/$_cb.ts" ] && continue
        [ -f "$PROJECT_ROOT/eslint-rules-local/$_cb.mjs" ] || continue  # dead import — drop
        _kept_names="$_kept_names$_cb "
        _kept_pairs="$_kept_pairs$_cb $_kc
"
      done < "$_barrel"
    fi
    {
      echo "// AUTO-GENERATED by install.sh — re-exports the compiled sibling rule files as one ESLint"
      echo "// plugin. Regenerated each install to match the shipped rule set; do not hand-edit."
      echo "// Variant A: compiled .mjs barrel (ESM by extension) — no TS loader, no package.json type field needed."
      for _rf in "$PROJECT_ROOT"/eslint-rules-local/*.ts; do
        case "$_rf" in *.d.ts) continue ;; esac  # skip type declarations emitted by tsc
        _b=$(basename "$_rf" .ts); [ "$_b" = "index" ] && continue
        _camel=$(echo "$_b" | awk -F- '{o=$1; for(i=2;i<=NF;i++) o=o toupper(substr($i,1,1)) substr($i,2); print o}')
        echo "import { $_camel } from './$_b.mjs';"
      done
      if [ -n "$_kept_pairs" ]; then
        printf '%s' "$_kept_pairs" | while read -r _b _camel; do
          echo "import { $_camel } from './$_b.mjs';"
        done
      fi
      echo "const plugin = {"
      echo "  meta: { name: '@rules-as-tests/local-eslint-rules', version: '0.1.0' },"
      echo "  rules: {"
      for _rf in "$PROJECT_ROOT"/eslint-rules-local/*.ts; do
        case "$_rf" in *.d.ts) continue ;; esac  # skip type declarations emitted by tsc
        _b=$(basename "$_rf" .ts); [ "$_b" = "index" ] && continue
        _camel=$(echo "$_b" | awk -F- '{o=$1; for(i=2;i<=NF;i++) o=o toupper(substr($i,1,1)) substr($i,2); print o}')
        echo "    '$_b': $_camel,"
      done
      if [ -n "$_kept_pairs" ]; then
        printf '%s' "$_kept_pairs" | while read -r _b _camel; do
          echo "    '$_b': $_camel,"
        done
      fi
      echo "  },"
      echo "};"
      echo "export default plugin;"
      echo "export const rules = plugin.rules;"
    } > "$_barrel"
    echo "  ✓ generated eslint-rules-local/index.mjs ($(grep -c '^import ' "$_barrel") rules)"
    if [ -n "$_kept_pairs" ]; then
      _kept_n="$(printf '%s' "$_kept_pairs" | wc -l | tr -d ' ')"
      echo "  ⊟ preserved $_kept_n consumer-added barrel entries (issue 1481)"
    fi

    fi

    # #838: a consumer must only carry fences-fire fixtures its OWN barrel can enforce.
    # Fixtures ship unconditionally above (step 5a), but stack-specific rules (e.g. R12
    # no-server-imports-in-client, react-next only) land per-stack — probing a fixture whose
    # rule is absent from the barrel makes linter.verify THROW ("Could not find <rule> in
    # plugin") → check:fences-fire false-REDs on every non-next stack. The loop below only
    # ever targets basenames of the manifests WE ship (it iterates the framework source dir,
    # never the consumer's own tree), so it can only ever delete FRAMEWORK fixtures.
    #
    # STALE CLAIM CORRECTED (ledger L-4b/L-4c): this comment used to continue «on --refresh the
    # fixtures dir itself is framework-owned: refresh_safe replaces the whole dir … so a consumer
    # file dropped into that dir WITHOUT the override is removed on refresh regardless of this
    # loop.» That stopped being true at ledger L-4. refresh_safe's directory arm no longer
    # rm -rf's a SHARED payload; it removes only what the refresh-baseline attributes to the
    # framework and KEEPS everything else (_refresh_dir_payload). So a consumer file dropped in
    # here survives every refresh with or without the override — pinned behaviourally by arm 1 of
    # tests/install-sh/refresh-dir-payload-ownership.test.sh — and so does residue of a prior
    # getff version, which is why each kept file is now named (_report_dir_residue).
    # Keeps the gate strict where it must be: on
    # react-next the R12 fixture still ships, so R12 vanishing from the barrel still turns
    # the gate RED.
    #
    # Honour that SAME Layer-3 signal here: refresh_safe (setup.d/lib.sh) skips the whole
    # scripts/fences-fire-fixtures dir when scripts/fences-fire-fixtures.override.md is
    # present, so the prune below MUST respect the identical signal — else it deletes
    # framework fixtures inside a consumer-owned dir, contradicting do_refresh's printed
    # ".override.md preserved" guarantee (adversarial-review Important, post-#876). The
    # Barrel ownership and fixture-directory ownership are independent. The fixture
    # prune still runs against the actual barrel when only the barrel is consumer-owned.
    if [ -e "$PROJECT_ROOT/scripts/fences-fire-fixtures.override.md" ]; then
      echo "  ⊝ scripts/fences-fire-fixtures prune skipped (.override.md — consumer-owned)"
    else
      _owned_barrel_rules=""
      if [ -e "$_barrel.override.md" ]; then
        # The owned barrel can use any valid JS property spelling. Resolve the
        # same default plugin as check-fences-fire, never infer absence by grep.
        if ! _owned_barrel_rules="$(node - "$_barrel" "$PKG_ROOT/packages/core/audit-self/fixtures/fences-fire" <<'OWNED_BARREL_RULES'
const { spawnSync } = require('node:child_process');
const source = `import { pathToFileURL } from 'node:url';
import { readdirSync, readFileSync, writeSync } from 'node:fs';
import { join } from 'node:path';
const module = await import(pathToFileURL(process.argv[2]).href);
const rules = module.default?.rules;
if (!rules || typeof rules !== 'object' || Array.isArray(rules)) throw new Error('default plugin rules unavailable');
const keys = [...new Set(readdirSync(process.argv[3]).filter(name => name.endsWith('.manifest.json')).map(name => {
  const manifest = JSON.parse(readFileSync(join(process.argv[3], name), 'utf8'));
  const id = manifest['rule-id'];
  if (typeof id !== 'string' || !id.includes('/')) throw new Error('invalid framework fixture rule identity');
  return id.slice(id.lastIndexOf('/') + 1);
}))];
// ESLint resolves rules?.[ruleName], including inherited/nonenumerable values.
writeSync(3, JSON.stringify({ kind: "getff-owned-barrel-membership-v1", keys: keys.filter(key => rules[key] !== undefined) }));`;
const result = spawnSync(process.execPath, ['--input-type=module', '-', process.argv[2], process.argv[3]],
  { input: source, encoding: 'utf8', timeout: 5000, killSignal: 'SIGKILL',
    maxBuffer: 65536, stdio: ['pipe', 'pipe', 'pipe', 'pipe'] });
// Import logs are diagnostics, not the membership/completion result channel.
process.stderr.write(result.stdout || '');
process.stderr.write(result.stderr || '');
if (result.status !== 0 || result.error) {
  process.stderr.write(String(result.error?.message || 'owned barrel membership probe failed') + '\n');
  process.exit(1);
}
try {
  const receipt = JSON.parse(result.output?.[3] || '');
  if (receipt.kind !== 'getff-owned-barrel-membership-v1') throw new Error('membership completion unavailable');
  const keys = receipt.keys;
  if (!Array.isArray(keys) || keys.some(key => typeof key !== 'string')) throw new Error('invalid membership output');
  process.stdout.write(JSON.stringify(keys));
} catch (error) { process.stderr.write(error.message + '\n'); process.exit(1); }
OWNED_BARREL_RULES
)"; then
          echo "  ✗ owned barrel rule membership unavailable — no framework fixtures removed" >&2
          note_not_wired "fences-fire fixtures — owned barrel could not load; install its module dependencies and retry"
          return 1
        fi
      fi
      for _m in "$PKG_ROOT"/packages/core/audit-self/fixtures/fences-fire/*.manifest.json; do
        [ -f "$_m" ] || continue
        _mstem="$(basename "$_m" .manifest.json)"
        _rid=$(sed -n 's/.*"rule-id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_m" | head -1)
        _rkey="${_rid##*/}"
        [ -n "$_rkey" ] || continue
        if [ -n "$_owned_barrel_rules" ]; then
          _owned_rule_present=$(node -e 'process.stdout.write(JSON.parse(process.argv[1]).includes(process.argv[2]) ? "yes" : "no")' "$_owned_barrel_rules" "$_rkey") || return 1
        elif grep -q "'$_rkey':" "$_barrel"; then
          _owned_rule_present=yes
        else
          _owned_rule_present=no
        fi
        if [ "$_owned_rule_present" = no ]; then
          rm -f "$PROJECT_ROOT/scripts/fences-fire-fixtures/$_mstem".*
          echo "  · fences fixture [$_mstem] not shipped — rule '$_rkey' not in this stack's barrel"
        fi
      done
    fi
  fi
}

# oxlint_register_jsplugin CONFIG BARREL [RULES_JSON] — register getff's lint plugin in a project's own
# oxlint config (one-button chain, part P4). oxlint loads ESLint-format plugins through `jsPlugins`
# (oxc.rs, writing-js-plugins); the same `eslint-rules-local/index.mjs` barrel that eslint.config.mjs
# imports is added as `{ name: "rules-as-tests", specifier: <barrel relative to CONFIG's directory> }`.
# The CALLER says which file is the project's oxlint config — detecting the linter is not done here.
# Every other key of the file is kept; an entry of the same name means «already registered», rc 0.
#
# RULES_JSON (an object of rule → setting) is written ONLY when GETFF_ENABLE_PLUGIN_RULES=1, and a rule
# the project already sets keeps its own value. Switching rules on is an open operator fork («whose
# setup wins» when a rule turns the project's own commands red), so the default writes no rule.
#
# Never a manual step: an absent config, a config written as code (.ts/.js and their module variants), a
# file that is not a plain JSON object (oxlint accepts comments; json_edit_node does not), or a jsPlugins /
# rules key of the wrong shape is left as it was and becomes a NOT-wired line naming that cause.
oxlint_register_jsplugin() {
  local config="$1" barrel="$2" rules="${3:-}" rel spec why rc=0
  rel="${config#"${PROJECT_ROOT:-}"/}"
  case "$config" in
    *.ts|*.mts|*.cts|*.js|*.mjs|*.cjs)
      echo "  ⊝ getff lint plugin not registered in $rel — the config is code"
      note_not_wired "getff lint plugin in $rel — the oxlint config is code, and getff edits only a JSON config"
      return 0 ;;
  esac
  if [ ! -f "$config" ]; then
    echo "  ⊝ getff lint plugin not registered — no oxlint config at $rel"
    note_not_wired "getff lint plugin in oxlint — no oxlint config at $rel, and getff does not create one"
    return 0
  fi
  # Name the real cause before editing: json_edit_node reports every failure as «not a valid JSON object».
  # shellcheck disable=SC2016  # JavaScript, not shell expansions
  why=$(node -e '
    const fs = require("fs"); const [cfg, rules] = process.argv.slice(1);
    let o; try { o = JSON.parse(fs.readFileSync(cfg, "utf8")); } catch { o = null; }
    const plain = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
    if (!plain(o)) console.log("it is not a plain JSON object (oxlint allows comments; getff edits only plain JSON)");
    else if ("jsPlugins" in o && !Array.isArray(o.jsPlugins)) console.log("its jsPlugins is not a list");
    else if ("rules" in o && !plain(o.rules)) console.log("its rules is not an object");
    else if (rules) { try { if (!plain(JSON.parse(rules))) throw 0; } catch { console.log("getff passed a rule list that is not a JSON object (a getff bug)"); } }
  ' "$config" "$rules" 2>/dev/null) || why="node could not read it"
  if [ -n "$why" ]; then
    echo "  ⚠ getff lint plugin NOT registered in $rel — $why"
    note_not_wired "getff lint plugin in $rel — $why, so it was left as it was"
    return 0
  fi
  spec=$(node -e 'const p=require("path");let r=p.relative(p.dirname(p.resolve(process.argv[1])),p.resolve(process.argv[2])).split(p.sep).join("/");console.log(r.startsWith(".")?r:"./"+r)' "$config" "$barrel" 2>/dev/null) || spec=""
  if [ -z "$spec" ]; then
    echo "  ⚠ getff lint plugin NOT registered in $rel — $(json_edit_node_why "$config")"
    note_not_wired "getff lint plugin in $rel — $(json_edit_node_why "$config")"
    return 0
  fi
  # The project's own file keeps its layout: prove-rules.mjs's keepLayout writes only what changed.
  local keep="${PKG_ROOT:-}/packages/core/audit-self/prove-rules.mjs"
  [ -f "$keep" ] || keep=""
  # shellcheck disable=SC2016  # JavaScript, not shell expansions
  GETFF_JSON_KEEP="$keep" json_edit_node "$config" '
    const [spec, rulesJson, enable] = args;
    let changed = false;
    const plugins = o.jsPlugins || [];
    // First in the list: the project'"'"'s file only grows at the start of it (Q4.7: insertions only).
    if (!plugins.some(p => p && typeof p === "object" && p.name === "rules-as-tests")) {
      o.jsPlugins = [{ name: "rules-as-tests", specifier: spec }].concat(plugins);
      changed = true;
    }
    if (enable === "1" && rulesJson) {
      const wanted = JSON.parse(rulesJson);
      o.rules = o.rules || {};
      // A rule the project sets anywhere (top level or in an override) keeps its own setting.
      const own = (k) => k in o.rules ||
        (Array.isArray(o.overrides) && o.overrides.some(ov => ov && ov.rules && k in ov.rules));
      for (const [k, v] of Object.entries(wanted))
        if (!own(k)) { o.rules[k] = v; changed = true; }
    }
    return changed ? o : undefined;' "$spec" "$rules" "${GETFF_ENABLE_PLUGIN_RULES:-0}" || rc=$?
  # With the rules switch on, the pass is the one after registration (place_lint_rules): it says nothing — the
  # placement that follows checks the rules against the project's lint and lists every rule it kept on.
  case "$rc:${GETFF_ENABLE_PLUGIN_RULES:-0}" in
    0:1|3:1) ;;
    0:*) echo "  ✓ getff lint plugin registered in $rel (jsPlugins → $spec)" ;;
    3:*) echo "  ⊝ getff lint plugin already registered in $rel" ;;
    *) echo "  ⚠ getff lint plugin NOT registered in $rel — $(json_edit_node_why "$config")"
       note_not_wired "getff lint plugin in $rel — $(json_edit_node_why "$config")" ;;
  esac
  return 0
}

# place_lint_rules — switch getff's lint rules on in the project's OWN linter config, green first (one-button
# chain, part P5; operator log entry 28, fork 1 = A: what was green stays green). Called by 99-finalize.sh after
# the oxlint registration above and before the arm pass, with PROJECT_ROOT, STACK and LINTER_SLOT set.
#   oxlint  the project's `npm run lint` runs once as it stands. Red → no rule is switched on, and the NOT-wired
#           list says why. Green → P4's oxlint_register_jsplugin gets the top-level rules with
#           GETFF_ENABLE_PLUGIN_RULES=1 for that one call, then scripts/prove-rules.mjs --place adds the stack's
#           rules and the H8 built-ins in getff-marked overrides entries and exempts, per file, what they find in
#           today's code (a new violation still fails).
#   eslint  only a config of the project's own (getff's own config is P2's arm pass: ESLint bulk suppressions).
#           Red only from getff's rules → a marked per-file getff block in that config; red from a rule of the
#           project's → nothing exempted, named NOT wired.
# Results: PLACE_LINT_OK=1 when `npm run lint` exits 0 at the end (the arm pass arms it); PLACE_EXTRA holds the
# lines for the project-checks record (`rule-not-placed: <rule|*> — <why>`, `lint-baseline:`), which the rule
# table (prove-rules.mjs) reads. Never aborts the install.
place_lint_rules() {
  PLACE_LINT_OK=""; PLACE_EXTRA=()
  local prove="$PROJECT_ROOT/scripts/prove-rules.mjs" cfg rel rc top res line
  case "${LINTER_SLOT:-}" in
    oxlint)
      cfg="$PROJECT_ROOT/.oxlintrc.json"
      # A missing, code or non-plain config was named NOT wired by oxlint_register_jsplugin already.
      [ -f "$cfg" ] && node -e 'const o=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.exit(o&&typeof o==="object"&&!Array.isArray(o)?0:1)' "$cfg" 2>/dev/null || return 0 ;;
    eslint)
      cfg=""
      for line in eslint.config.mjs eslint.config.js eslint.config.cjs eslint.config.ts eslint.config.mts eslint.config.cts; do
        [ -f "$PROJECT_ROOT/$line" ] && { cfg="$PROJECT_ROOT/$line"; break; }
      done
      [ -n "$cfg" ] || return 0
      ! getff_delivered "$cfg" || return 0 ;;
    *) return 0 ;;
  esac
  rel="${cfg#"$PROJECT_ROOT"/}"
  if [ ! -f "$prove" ] || ! command -v node >/dev/null 2>&1; then
    note_not_wired "getff's lint rules in $rel — not switched on: scripts/prove-rules.mjs or node is missing"
    return 0
  fi
  if ! node -e 'process.exit(typeof require(process.argv[1]).scripts?.lint==="string"?0:1)' "$PROJECT_ROOT/package.json" 2>/dev/null; then
    note_not_wired "getff's lint rules in $rel — not switched on: package.json has no lint script, and getff switches a rule on only through the project's own lint command"
    return 0
  fi
  ( cd "$PROJECT_ROOT" && npm run --silent lint ) >/dev/null 2>&1 && rc=0 || rc=$?
  if [ "$LINTER_SLOT" = oxlint ]; then
    if [ "$rc" -ne 0 ]; then
      # An earlier pass's rules (getff-marked entries, tagged carriers) are left as they were, and said to be on.
      if grep -qF -e '__getff_proof__' -e '[getff:' "$cfg"; then
        echo "  ⊝ getff's lint rules not placed again in $rel — your lint exits $rc as it stands; the earlier ones stay on"
        note_not_wired "getff's lint rules in $rel — not placed again: your lint exits $rc as it stands; the rules an earlier install placed stay on, as they were"
        PLACE_EXTRA+=("rule-not-placed: * — not placed again: your lint exits $rc as it stands; the rules an earlier install placed stay on, as they were")
      else
        echo "  ⊝ getff's lint rules not switched on in $rel — your lint exits $rc as it stands"
        note_not_wired "getff's lint rules in $rel — not switched on: your lint exits $rc before getff switches any rule on"
        PLACE_EXTRA+=("rule-not-placed: * — not switched on: your lint exits $rc before getff switches any rule on")
      fi
      return 0
    fi
    top=$( cd "$PROJECT_ROOT" && node "$prove" --wanted-top --stack "${STACK:-}" 2>/dev/null ) || top='{}'
    GETFF_ENABLE_PLUGIN_RULES=1 oxlint_register_jsplugin "$cfg" "$PROJECT_ROOT/eslint-rules-local/index.mjs" "$top"
  elif [ "$rc" -eq 0 ]; then
    PLACE_LINT_OK=1
    return 0
  fi
  res=$(mktemp)
  ( cd "$PROJECT_ROOT" && node "$prove" --place --linter "$LINTER_SLOT" --stack "${STACK:-}" --result "$res" ) || true
  while IFS=$'\t' read -r line top; do
    [ -n "$line" ] || continue
    if [ "$line" = '*' ]; then
      note_not_wired "getff's lint rules in $rel — $top"
      PLACE_EXTRA+=("rule-not-placed: * — $top")
    else
      note_not_wired "getff's lint rule $line in $rel — $top"
      PLACE_EXTRA+=("rule-not-placed: $line — $top")
    fi
  done < <(node -e 'for (const n of (JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).notPlaced||[])) console.log(n.rule+"\t"+n.reason)' "$res" 2>/dev/null)
  line=$(node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));if(r.exemptViolations)console.log(r.exemptViolations+" existing violations in "+r.exemptFiles+" files")' "$res" 2>/dev/null)
  [ -z "$line" ] || PLACE_EXTRA+=("lint-baseline: $rel — getff's rules are off per file for $line (entries marked getff); new ones block in every other file")
  # «armed with getff's rules switched on» needs a rule still on: a placement that took every rule back leaves
  # the oxlint config as the project had it, and the arm pass treats its lint like any other script.
  if [ "$LINTER_SLOT" = oxlint ] && ! node -e 'process.exit((JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).placed||[]).length?0:1)' "$res" 2>/dev/null; then
    rm -f "$res"
    return 0
  fi
  rm -f "$res"
  ( cd "$PROJECT_ROOT" && npm run --silent lint ) >/dev/null 2>&1 && PLACE_LINT_OK=1
  return 0
}

# format_getff_writes — a project file the install changed goes back through the PROJECT's own prettier when its
# committed version passes that prettier (P6 F8, 2026-09-30: create-vite's .oxlintrc.json passed prettier before
# the install and failed it after — getff's JSON writer lays a new short array out one element per line — so
# format:check was recorded not armed on a file getff broke). prettier is idempotent on the parts that were
# already in its style, so only getff's lines change. A file out of style in the commit is the project's own
# debt and is left as it is; a file the install did not change is never touched. No prettier, no commit → no-op.
# Limit: the committed version stands in for the file before the install, so an edit the project had not
# committed is formatted with getff's lines when the committed version was clean.
# A file git does not track in HEAD (P6 run 2 N5, seam agreed with P3: .claude/settings.local.json, created
# untracked and excluded through .git/info/exclude, which prettier does not read) takes its «before» from what
# .ai-factory/before-getff/ recorded: <rel>.absent = getff created it (no file before, clean by definition);
# <rel>.<sum8> = getff changed it and kept the original there (the newest copy when there are several). An
# untracked file with no such record is the project's own and is never touched. A record counts only for a file
# this run marked (keep_original_mark → KEPT_ORIGINALS), so a record from an earlier install never reformats a
# later hand edit.
format_getff_writes() {
  local pb="$PROJECT_ROOT/node_modules/.bin/prettier" rel before after kept kept_f seen="" f
  [ -x "$pb" ] || return 0
  git -C "$PROJECT_ROOT" rev-parse --verify -q HEAD >/dev/null 2>&1 || return 0
  before=$(mktemp); after=$(mktemp)
  # _fgw_write <rel> <before-file|""> — --write <rel> when <before-file> is prettier-clean («""» = clean).
  _fgw_write() {
    if [ -n "$2" ]; then
      # prettier prints an ignored or unsupported file unchanged, so it counts as clean and --write leaves it.
      ( cd "$PROJECT_ROOT" && "$pb" --stdin-filepath "$1" < "$2" > "$after" 2>/dev/null ) || return 0
      cmp -s "$2" "$after" || return 0
    fi
    ( cd "$PROJECT_ROOT" && "$pb" --write --log-level=silent -- "$1" ) >/dev/null 2>&1 || true
  }
  while IFS= read -r -d '' rel; do
    [ -f "$PROJECT_ROOT/$rel" ] || continue
    git -C "$PROJECT_ROOT" show "HEAD:$rel" > "$before" 2>/dev/null || continue
    _fgw_write "$rel" "$before"
  done < <(git -C "$PROJECT_ROOT" diff --name-only -z HEAD -- 2>/dev/null)
  kept="$PROJECT_ROOT/.ai-factory/before-getff"
  if [ -d "$kept" ]; then
    while IFS= read -r -d '' f; do
      rel="${f#"$kept"/}"
      case "$rel" in
        *.absent) rel="${rel%.absent}" ;;
        *.[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) rel="${rel%.*}" ;;
        *) continue ;;
      esac
      case "$seen" in *"|$rel|"*) continue ;; esac
      seen="$seen|$rel|"
      [ -f "$PROJECT_ROOT/$rel" ] || continue
      git -C "$PROJECT_ROOT" cat-file -e "HEAD:$rel" 2>/dev/null && continue   # tracked: the git-diff arm above
      # only a file THIS run wrote: its writer called keep_original_mark (the settle callers in 99-finalize,
      # session-settings.sh on create). A record left by an earlier run does not reach a later hand edit.
      # The probe canonicalizes like the mark (KEPT_ORIGINALS keys are _keep_original_canon spellings),
      # so a symlinked project root — the writers' logical $PROJECT_ROOT against the wire's pwd -P —
      # still matches (rework review 56ca7a86b7e4).
      case " ${KEPT_ORIGINALS[*]-} " in *" $(_keep_original_canon "$PROJECT_ROOT/$rel") "*) ;; *) continue ;; esac
      # the newest record for this path is the state just before the latest install that wrote it
      for kept_f in "$kept/$rel".*; do
        case "${kept_f#"$kept/$rel".}" in   # <rel>.bak.<sum8> is another path's record, not this one's
          absent|[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) [ "$kept_f" -nt "$f" ] && f="$kept_f" ;;
        esac
      done
      if [ "${f%.absent}" != "$f" ]; then _fgw_write "$rel" ""; else _fgw_write "$rel" "$f"; fi
    done < <(find "$kept" -type f -print0 2>/dev/null)
  fi
  unset -f _fgw_write
  rm -f "$before" "$after"
  return 0
}

# ── #811 preset staleness guard (live-research-default-delivery, D4) ───────────
# Deps-free, no-network major-version drift WARN: a shipped preset is a frozen snapshot
# (preset.meta.json pins) that goes stale as the ecosystem moves. When the consumer's
# installed tool major differs from the preset's recorded major, surface a WARN steering
# them to live-research delivery. Reads package.json TEXT (deps may be uninstalled at
# install time — no module/require check). exit stays 0; --dry-run handled by the caller.

# _json_meta_major <preset.meta.json> <key>  — read a numeric pin from the meta "pins" block.
_json_meta_major() {
  grep -oE "\"$2\"[[:space:]]*:[[:space:]]*[0-9]+" "$1" 2>/dev/null | grep -oE '[0-9]+' | tail -1
}

# _pkg_major <package.json> <dep>  — leading integer of the dep's version range (^15.4.0 → 15).
# The `"dep":` anchor (closing quote before the colon) avoids matching `eslint-config-*` for
# the `eslint` key. Scans both dependencies + devDependencies (flat text grep).
_pkg_major() {
  local pj="$1" dep="$2" entry ver
  entry=$(grep -oE "\"${dep}\"[[:space:]]*:[[:space:]]*\"[^\"]+\"" "$pj" 2>/dev/null | head -1)
  [ -n "$entry" ] || return 1
  ver=$(printf '%s' "$entry" | grep -oE '"[^"]+"[[:space:]]*$' | tr -d '"')
  printf '%s' "$ver" | grep -oE '[0-9]+' | head -1
}

# warn_preset_staleness <preset.meta.json> <consumer package.json>
# Emits a WARN block (and returns 0) when ≥1 pinned tool major differs from the consumer's.
warn_preset_staleness() {
  local meta="$1" pj="$2" drift=0 out="" key pin cur snap
  [ -f "$meta" ] || return 0
  [ -f "$pj" ] || return 0
  for key in next eslint prettier typescript-eslint; do
    pin=$(_json_meta_major "$meta" "$key")
    [ -n "$pin" ] || continue
    cur=$(_pkg_major "$pj" "$key") || continue
    [ -n "$cur" ] || continue
    if [ "$cur" != "$pin" ]; then
      out="${out}     - ${key}: preset pinned to v${pin}, you are on v${cur}\n"
      drift=1
    fi
  done
  if [ "$drift" = "1" ]; then
    snap=$(grep -oE '"snapshotDate"[[:space:]]*:[[:space:]]*"[^"]+"' "$meta" 2>/dev/null | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}' | head -1)
    echo ""
    echo "⚠  This preset is a frozen Next-15 snapshot (${snap:-unknown}) — your installed tool majors differ:"
    printf '%b' "$out"
    # A fact, not a step (Q4.7): the preset is what got installed, and live research is not part of
    # an install.
    echo "   The rules installed are this preset's, pinned to the versions above; rules researched for your"
    echo "   current versions come from the rule-research protocol (agents/rule-researcher.md), which an"
    echo "   install does not run. Presets are the fallback baseline, not the source of truth."
  fi
}

# ci_gate_detect — fill _aif_missing / _aif_steps / _aif_cmds with each rule-enforcement gate whose
# artefact is installed but that no workflow under .github/workflows/ references (#507/#521 CI-orphan).
# Read-only. Shared by setup.d/60-ci.sh §6c (WARN + opt-in yq wiring) and install.sh do_refresh, which
# names each missing gate and never edits the workflow (refresh sweep 2026-09-29 G6).
_ci_gate_check() { # $1 "gate — what it enforces"  $2 wired-grep  $3 installed-artifact  $4 paste-step
  [ -e "$PROJECT_ROOT/$3" ] || return 0          # gate not installed for this stack → nothing to warn
  local _wf
  for _wf in "$PROJECT_ROOT/.github/workflows/"*.yml "$PROJECT_ROOT/.github/workflows/"*.yaml; do
    [ -f "$_wf" ] || continue
    # grep inside `if` is set-e-safe (non-zero no-match is consumed by the if-test, not seen by set -e)
    if grep -qE "$2" "$_wf" 2>/dev/null; then return 0; fi   # referenced by some workflow → wired
  done
  _aif_missing+=("$1"); _aif_steps+=("$4"); _aif_cmds+=("${4#- run: }")
}
ci_gate_detect() {   # (re)build the missing-set from scratch — idempotent, callable again post-wire
  _aif_missing=(); _aif_steps=(); _aif_cmds=()
  # arch:check's artifact is whichever dependency-cruiser config is on disk: ours, or the
  # consumer's own that 40-configs.sh kept (copy_unless_foreign).
  local _dc; _dc=$(depcruise_config "$PROJECT_ROOT")
  _ci_gate_check "check:globs — R2/R7/R8 ESLint-rule liveness"        'check-rule-globs\.sh|check:globs'               "scripts/check-rule-globs.sh"          "- run: bash scripts/check-rule-globs.sh"
  _ci_gate_check "check:enforced — R2 actually applied (per-pkg cfg)"  'check-rule-enforced\.sh|check:enforced'         "scripts/check-rule-enforced.sh"       "- run: bash scripts/check-rule-enforced.sh"
  _ci_gate_check "arch:check — R3 architecture boundaries"            'arch:check|depcruise'                           "${_dc:-.dependency-cruiser.mjs}"       "- run: npm run arch:check"
  _ci_gate_check "check:arch-boundaries — R3 monorepo-boundary liveness" 'check-arch-boundaries\.sh|check:arch-boundaries' "scripts/check-arch-boundaries.sh"     "- run: bash scripts/check-arch-boundaries.sh"
  _ci_gate_check "audit:docs — AI-documentation drift"               'audit:docs|audit-ai-docs\.sh'                   "scripts/audit-ai-docs.sh"             "- run: bash scripts/audit-ai-docs.sh"
  _ci_gate_check "check:lintstaged — lint-staged binaries resolve"   'check:lintstaged|check-lintstaged-resolves\.sh' "scripts/check-lintstaged-resolves.sh" "- run: bash scripts/check-lintstaged-resolves.sh"
}

# merge_canonical_scripts <install|refresh> — FQA S1-A W4: add the canonical package.json scripts
# (validate, check:*, prepare …) the consumer lacks, never overwriting a key they have. `install`
# also adds the hook devDependencies (husky, lint-staged, sort-package-json) that §8 then installs.
# `refresh` does NOT: --refresh installs no dependencies, and a devDependency written without an
# install puts package.json out of step with the lockfile (`npm ci` fails) — each missing one is a
# NOT wired line instead, and package.json is rewritten only when a script was added. Shared by
# setup.d/70-deps.sh §7 and install.sh do_refresh (refresh sweep 2026-09-29 G5).
merge_canonical_scripts() {
  local AIF_MERGE_MODE="${1:-install}" _mcs_out _mcs_tag _mcs_dev _mcs_ver
  if [ -f "$PROJECT_ROOT/package.json" ]; then
    if [ -n "$DRY_RUN" ]; then
      echo "▶ package.json scripts → [dry-run] would merge canonical block (non-destructive)"
    elif command -v node >/dev/null 2>&1; then
      echo "▶ Merging canonical scripts → package.json (non-destructive)"
      # #508: arch:check target. A pnpm monorepo has no root src/ (only apps/*/src, packages/*/src),
      # so a hardcoded `depcruise … src` hard-fails (exit 1, "Can't open 'src'") and breaks the
      # shipped CI's architecture job. Resolve to source roots that EXIST so arch:check cruises
      # something on flat, layered, AND monorepo shapes instead of crashing on a missing dir. The
      # layer rules in .dependency-cruiser.mjs match nested package src via (?:^|/)src/<layer>.
      # The target must NEVER be a non-existent dir (that is the crash). Resolution order:
      #   1. workspace + a known package root present → that root (apps/packages/services/libs/modules)
      #   2. else a root src/ present → src
      #   3. else → "." (cwd always exists; never "Can't open"). Exotic-named workspace roots fall to
      #      (2)/(3); a one-line arch:check edit lets the consumer point at their exact roots.
      # #508 arch:check target signal — kept as-is (only the mutation-wiring signal below changes,
      # per plan Amendment A1). AIF_MONOREPO_SIG / AIF_ARCH_TARGET stay the manifest-key-based check.
      AIF_MONOREPO_SIG=0
      if [ -f "$PROJECT_ROOT/pnpm-workspace.yaml" ] || grep -q '"workspaces"' "$PROJECT_ROOT/package.json" 2>/dev/null; then
        AIF_MONOREPO_SIG=1
      fi
      AIF_ARCH_TARGET=""
      if [ "$AIF_MONOREPO_SIG" = "1" ]; then
        for _d in apps packages services libs modules; do
          [ -d "$PROJECT_ROOT/$_d" ] && AIF_ARCH_TARGET="$AIF_ARCH_TARGET $_d"
        done
        AIF_ARCH_TARGET="${AIF_ARCH_TARGET# }"
      fi
      if [ -z "$AIF_ARCH_TARGET" ]; then
        if [ -d "$PROJECT_ROOT/src" ]; then AIF_ARCH_TARGET="src"; else AIF_ARCH_TARGET="."; fi
      fi
      # #931 PR-2 (C2 fix, plan Amendment A1): test:mutation must route to the per-package wrapper
      # based on ARTIFACT PRESENCE (scripts/run-mutation.sh), NOT the AIF_MONOREPO_SIG manifest
      # signal above. AIF_MONOREPO_SIG (pnpm-workspace.yaml / "workspaces" key) and the EMIT gate in
      # setup.d/40-configs.sh (_ws_lines — a conventional-dir enumeration: apps|packages|services|
      # libs|modules — that does NOT consult the workspace manifest) are two DIFFERENT signals that
      # diverge both ways: a `packages/*` monorepo with no manifest key would wire "stryker run"
      # against configs that were never emitted (SF-1 stays unfixed); a
      # `"workspaces":["client","server"]` repo with non-conventional dirs would wire the wrapper
      # form even though 40-configs.sh took the FLAT branch (no wrapper ever copied) — a hard error
      # on first run (working → broken regression). 40-configs.sh runs BEFORE 70-deps.sh (setup.d
      # numeric order), so the wrapper's on-disk presence is the authoritative "per-workspace
      # configs were emitted" signal — wire⟺emit by construction.
      AIF_HAS_MUTATION_WRAPPER=0
      [ -f "$PROJECT_ROOT/scripts/run-mutation.sh" ] && AIF_HAS_MUTATION_WRAPPER=1
      # arch:check cruises with the config that is on disk after 40-configs.sh: ours
      # (.dependency-cruiser.mjs), or the consumer's own under any name dependency-cruiser reads —
      # 40-configs.sh placed nothing beside it (copy_unless_foreign), so naming ours would crash.
      AIF_DEPCRUISE_CFG=$(depcruise_config "$PROJECT_ROOT")
      AIF_DEPCRUISE_CFG="${AIF_DEPCRUISE_CFG:-.dependency-cruiser.mjs}"
      # P2 G4: a solution tsconfig (`"files": []` + `"references"`, create-vite's shape) makes
      # `tsc --noEmit` check NO file (measured: a planted TS2322 → `tsc --noEmit` exit 0, `tsc -b`
      # exit 2); `tsc -b` builds the references, as the project's own `build` script already does.
      AIF_TYPECHECK="tsc --noEmit"
      grep -Eq '^[[:space:]]*"references"[[:space:]]*:' "$PROJECT_ROOT/tsconfig.json" 2>/dev/null && AIF_TYPECHECK="tsc -b"
      # P2 G5: lint / format follow the project's linter and formatter slots. 40-configs.sh sets them on
      # install; do_refresh does not run it, so an empty slot is derived here from the project itself.
      AIF_LINTER="${LINTER_SLOT:-$(project_linter "$PROJECT_ROOT")}"
      AIF_FORMATTER="${FORMATTER_SLOT:-$(project_formatter "$PROJECT_ROOT")}"
      _mcs_out=$(AIF_MERGE_MODE="$AIF_MERGE_MODE" AIF_PKG="$PROJECT_ROOT/package.json" AIF_ARCH_TARGET="$AIF_ARCH_TARGET" AIF_DEPCRUISE_CFG="$AIF_DEPCRUISE_CFG" AIF_STACK="$STACK" AIF_HAS_MUTATION_WRAPPER="$AIF_HAS_MUTATION_WRAPPER" AIF_TYPECHECK="$AIF_TYPECHECK" AIF_LINTER="$AIF_LINTER" AIF_FORMATTER="$AIF_FORMATTER" node -e '
        const fs = require("fs");
        const p = process.env.AIF_PKG;
        const pkg = JSON.parse(fs.readFileSync(p, "utf8"));
        pkg.scripts = pkg.scripts || {};
        // #931 PR-2 (C2 fix): route test:mutation to the per-package wrapper IFF setup.d/40-configs.sh
        // actually emitted it (scripts/run-mutation.sh on disk) — see the AIF_HAS_MUTATION_WRAPPER
        // comment above for why this replaced the AIF_MONOREPO_SIG manifest-key signal.
        const hasMutationWrapper = process.env.AIF_HAS_MUTATION_WRAPPER === "1";
        // P2 G5: the lint / format scripts follow the linter and formatter slots of the project.
        const linter = process.env.AIF_LINTER, formatter = process.env.AIF_FORMATTER;
        const lintCmd = { oxlint: "oxlint", biome: "biome lint ." }[linter] || "eslint . --max-warnings=0";
        const lintFix = { oxlint: "oxlint --fix", biome: "biome lint --write ." }[linter] || "eslint . --fix";
        const fmt = { biome: ["biome format --write .", "biome format ."], dprint: ["dprint fmt", "dprint check"] }[formatter]
          || ["prettier --write .", "prettier --check ."];
        const want = {
          "lint": lintCmd,
          "lint:fix": lintFix,
          "format": fmt[0],
          "format:check": fmt[1],
          "typecheck": process.env.AIF_TYPECHECK || "tsc --noEmit",
          "test": "vitest run",
          "test:watch": "vitest",
          "test:coverage": "vitest run --coverage",
          "test:integration": "vitest run -- --include 'src/**/*.integration.{ts,tsx}'",
          "test:mutation": hasMutationWrapper ? "bash scripts/run-mutation.sh" : "stryker run",
          "test:mutation:incremental": hasMutationWrapper ? "bash scripts/run-mutation.sh --incremental" : "stryker run --incremental",
          "arch:check": "depcruise --config " + (process.env.AIF_DEPCRUISE_CFG || ".dependency-cruiser.mjs") + " " + (process.env.AIF_ARCH_TARGET || "src"),
          "audit:docs": "./scripts/audit-ai-docs.sh",
          "check:globs": "bash scripts/check-rule-globs.sh",
          "check:enforced": "bash scripts/check-rule-enforced.sh",
          "check:arch-boundaries": "bash scripts/check-arch-boundaries.sh",
          "check:lintstaged": "bash scripts/check-lintstaged-resolves.sh",
          "check:fences-fire": "bash scripts/check-fences-fire.sh",
          "check:shields-up": "bash scripts/check-shields-up.sh",
          "test:mutation:generated": "bash scripts/run-generated-rule-mutation.sh",
          // P2 C3: validate runs what the record arms (.ai-factory/tool-decisions.md, written by
          // 99-finalize) — every armed check, labelled, not stopping at a failure — and probes the rest.
          "validate": "bash scripts/run-armed.sh validate",
          "prepare": "husky"
        };
        // react-next only: the shipped ci.yml test-storybook job calls build-storybook +
        // test-storybook (github-actions-ci-ui.yml:152-157). Scripts were historically merged by
        // retired setup.sh Batch K (storybook-package-additions.json, #946) — this is that merge,
        // relocated to the live path. Same non-destructive guard as the rest of `want`.
        if (process.env.AIF_STACK === "react-next") {
          want["storybook"] = "storybook dev -p 6006";
          want["build-storybook"] = "storybook build";
          want["test-storybook"] = "test-storybook";
        }
        // Refresh sweep G5 (review finding): `prepare: husky` runs on every `npm install`, so with no
        // husky devDependency behind it (a consumer who moved to another hook manager) it would fail
        // that install with exit 127. A refresh writes no devDependency, so it withholds prepare too.
        if (process.env.AIF_MERGE_MODE === "refresh" && !("prepare" in pkg.scripts)
            && !("husky" in (pkg.devDependencies || {})) && !("husky" in (pkg.dependencies || {}))) {
          delete want["prepare"];
          process.stdout.write("WITHHELD_PREPARE\n");
        }
        // Snapshot BEFORE the merge: which canonical keys the consumer already had (for the
        // kept-names log line below, #1531 observability).
        const preExisting = new Set(Object.keys(pkg.scripts));
        let added = 0;
        for (const [k, v] of Object.entries(want)) if (!(k in pkg.scripts)) { pkg.scripts[k] = v; added++; }
        // #1531: AFTER the strictly non-destructive merge, exact-string overwrite of the npm-init
        // `test` placeholder. `npm init` seeds scripts.test with a placeholder whose string is
        // npm-init noise ("Error: no test specified"), not consumer intent; the merge above KEPT
        // it forever and the shipped `validate` (whose last lane is `test`) was permanently red on
        // every npm-init consumer: npm runs the KEPT string (`echo … && exit 1`), so no green path
        // existed until the consumer rewrote it. Overwrite ONLY the exact placeholder string; any
        // other existing `test` value is deliberate consumer wiring and stays kept (and is named
        // below).
        // (NOTE: this JS lives inside the bash single-quoted node -e block opened below the want
        // map — never put an apostrophe in JS here: it would end the bash string and the segment
        // between the apostrophes is re-glued UNQUOTED, so any space or double-ampersand inside it
        // word-splits the script. Hence the \" escapes instead of apostrophe literals.)
        const NPM_INIT_TEST_PLACEHOLDER = "echo \"Error: no test specified\" && exit 1";
        let placeholderReplaced = false;
        if (pkg.scripts.test === NPM_INIT_TEST_PLACEHOLDER) {
          pkg.scripts.test = want["test"];
          placeholderReplaced = true;
        }
        // Kept-key NAMES, not just a count: a kept `test` on a brownfield now says "your own test
        // wiring survived" instead of hiding behind "1 already present".
        const keptNames = Object.keys(want).filter(k => preExisting.has(k) && !(k === "test" && placeholderReplaced));
        // P2 C3: the scripts whose command is still the one getff writes (added now, or by an earlier
        // install) — 99-finalize runs only those at install to arm them; a script the project wrote
        // itself is never run by the install. (No apostrophe in this JS: see the NOTE above.)
        process.stdout.write("GETFF_SCRIPTS " + Object.keys(want).filter(k => pkg.scripts[k] === want[k]).join(" ") + "\n");
        // cih-s1 F2: also merge the devDeps the SHIPPED HOOKS need so they run, not just exist.
        // .husky/pre-commit calls `npx lint-staged`; the canonical scripts call `husky` (prepare)
        // and sort-package-json. Without these the hooks are dead even after `npm install`. Same
        // non-destructive guard as scripts: only keys the consumer lacks. 2026-08-08: these three
        // specs now mirror CORE_DEVDEPS below EXACTLY — tilde, not caret, where the node-20.19
        // engines floor forced a pin below registry latest (the floor has moved WITHIN a major, so
        // a caret would re-open it). Fourth copy of the same specs lives in
        // tests/install-sh/f2-hook-activation.test.sh:34 (strict equality).
        // devDependencies object created if absent.
        const wantDev = {
          "husky": "^9.1.7",
          "lint-staged": "~16.4.0",
          "sort-package-json": "~3.7.1"
        };
        // Refresh sweep G5: --refresh installs no dependency, so it writes none either (a key with no
        // install breaks `npm ci` on the lockfile); each missing one is printed for the caller to name.
        if (process.env.AIF_MERGE_MODE === "refresh") {
          const haveDev = pkg.devDependencies || {};
          for (const k of Object.keys(wantDev)) if (!(k in haveDev)) process.stdout.write("MISSING_DEV " + k + " " + wantDev[k] + "\n");
          if (added > 0 || placeholderReplaced) fs.writeFileSync(p, JSON.stringify(pkg, null, 2) + "\n");
          process.stderr.write("  ✓ added " + added + " script(s); " + keptNames.length + " already present (kept: " + (keptNames.length ? keptNames.join(", ") : "none") + ")\n");
          if (placeholderReplaced) {
            process.stderr.write("  ✓ replaced npm-init \"test\" placeholder → \"" + want["test"] + "\" (the placeholder is npm-init noise, not consumer wiring; GH #1531)\n");
          }
          process.exit(0);
        }
        pkg.devDependencies = pkg.devDependencies || {};
        let addedDev = 0;
        for (const [k, v] of Object.entries(wantDev)) if (!(k in pkg.devDependencies)) { pkg.devDependencies[k] = v; addedDev++; }
        fs.writeFileSync(p, JSON.stringify(pkg, null, 2) + "\n");
        process.stderr.write("  ✓ added " + added + " script(s); " + keptNames.length + " already present (kept: " + (keptNames.length ? keptNames.join(", ") : "none") + ")\n");
        if (placeholderReplaced) {
          process.stderr.write("  ✓ replaced npm-init \"test\" placeholder → \"" + want["test"] + "\" (the placeholder is npm-init noise, not consumer wiring; GH #1531)\n");
        }
        process.stderr.write("  ✓ added " + addedDev + " hook devDep(s); " + (Object.keys(wantDev).length - addedDev) + " already present (kept)\n");
      ') || {
        # An unparseable package.json (a BOM, comments, a conflict marker): the install stops here as
        # it always has; a refresh names it and goes on, so the delivery baseline is still flushed.
        [ "$AIF_MERGE_MODE" = refresh ] || return 1
        note_not_wired "package.json scripts — not merged: package.json does not parse as JSON, and getff edits it only through a JSON parser"
        return 0
      }
      while IFS=' ' read -r _mcs_tag _mcs_dev _mcs_ver; do
        # DEPS_GETFF_SCRIPTS (read by 99-finalize) — the names on the GETFF_SCRIPTS line.
        if [ "$_mcs_tag" = GETFF_SCRIPTS ]; then DEPS_GETFF_SCRIPTS="$_mcs_dev${_mcs_ver:+ $_mcs_ver}"; continue; fi
        if [ "$_mcs_tag" = WITHHELD_PREPARE ]; then
          note_not_wired "script \"prepare\" in package.json — not added: it runs husky, which is not among your dependencies, and --refresh installs none (npm would then fail on \`npm install\`)"
        fi
        [ "$_mcs_tag" = MISSING_DEV ] || continue
        note_not_wired "devDependency $_mcs_dev ($_mcs_ver) in package.json — not added: --refresh installs no dependencies, and a devDependency written without an install puts package.json out of step with the lockfile (\`npm ci\` would then fail)"
      done <<< "$_mcs_out"
    else
      echo "  ⚠  node not found — package.json scripts NOT merged"
      note_not_wired "package.json scripts (validate, check:*, prepare) and the husky / lint-staged / sort-package-json devDependencies — not added: node is not on PATH, and getff edits package.json only through node"
    fi
  fi
}

# arm_recap_gate <settings> [install|refresh] — write env.AIF_RECAP_GATE=1 into .claude/settings.json (R-15: the
# recap-gate REJECTION ships dormant; `--full` arms it). The caller gates on --full. Temp file next
# to the target, `jq -e .` validate, atomic mv, skip when already set; no jq → the same merge through
# node. Shared by setup.d/10-skills.sh §1c and install.sh do_refresh under `--refresh --full`
# (refresh sweep 2026-09-29 G8, operator decision: --full on refresh arms what --full on install arms).
arm_recap_gate() {
  local settings="$1" _rg_mode="${2:-install}" _rg_rc _rg_tmp _rg_cur=""
  # On refresh a value the consumer set is theirs: an explicit "0" is an opt-out, kept and named.
  # (At install time no such value can exist yet, so the install path is unchanged.)
  if [ "$_rg_mode" = refresh ]; then
    if command -v jq >/dev/null 2>&1; then
      _rg_cur=$(jq -r '.env.AIF_RECAP_GATE // empty | tostring' "$settings" 2>/dev/null || true)
    elif command -v node >/dev/null 2>&1; then
      _rg_cur=$(AIF_S="$settings" node -e 'try { const v = ((JSON.parse(require("fs").readFileSync(process.env.AIF_S, "utf8")).env) || {}).AIF_RECAP_GATE; if (v !== undefined && v !== null) process.stdout.write(String(v)); } catch (e) {}' 2>/dev/null || true)
    fi
    if [ -n "$_rg_cur" ] && [ "$_rg_cur" != 1 ]; then
      echo "  ⊝ AIF_RECAP_GATE=$_rg_cur kept — a value set in .claude/settings.json is yours"
      note_not_wired "AIF_RECAP_GATE in .claude/settings.json — not armed: it is set to \"$_rg_cur\", a value you set, and --refresh does not overwrite it"
      return 0
    fi
  fi
  # jq absence is REPORTED, never silent: `--full` is an explicit request to arm, and a
  # no-op that prints nothing leaves the operator believing the gate is on when it is not.
  # Same shape as the deps-hash-check jq-less branch of setup.d/10-skills.sh §1b.
  if ! command -v jq >/dev/null 2>&1; then
    # No jq: the same env merge through node (lib.sh json_edit_node); rc 3 = already armed.
    _rg_rc=0
    json_edit_node "$settings" '
      if ((o.env || {}).AIF_RECAP_GATE === "1") return;
      o.env = Object.assign({}, o.env, { AIF_RECAP_GATE: "1" });
      return o;' || _rg_rc=$?
    case "$_rg_rc" in
      0) echo "  ✓ AIF_RECAP_GATE armed in .claude/settings.json (through node: jq is not on PATH)" ;;
      3) echo "  AIF_RECAP_GATE already armed" ;;
      *) echo "  ⚠ AIF_RECAP_GATE NOT armed — $(json_edit_node_why "$settings")" >&2
         note_not_wired "AIF_RECAP_GATE in .claude/settings.json — $(json_edit_node_why "$settings")" ;;
    esac
  elif [ "$(jq -r '.env.AIF_RECAP_GATE // empty' "$settings" 2>/dev/null)" = "1" ]; then
    echo "  AIF_RECAP_GATE already armed"
  else
    # Temp file NEXT TO the target, never in $TMPDIR: `mv` across devices is a copy
    # that can fail half-way, and register_cc_hook (lib.sh) writes "$settings.tmp" for
    # exactly this reason. The `mv` gets its own `if` — as an AND-list a failed rename
    # under `set -euo pipefail` neither aborts nor prints, so a read-only tree finished
    # the install clean while the operator believed the gate was armed (review M-7).
    _rg_tmp="$settings.recapgate.tmp"
    if jq '.env = ((.env // {}) + {AIF_RECAP_GATE: "1"})' "$settings" > "$_rg_tmp" 2>/dev/null \
       && jq -e . "$_rg_tmp" >/dev/null 2>&1; then
      if mv "$_rg_tmp" "$settings"; then
        echo "  AIF_RECAP_GATE=1 armed (--full)"
      else
        rm -f "$_rg_tmp"; echo "  ⚠ could not write $settings — AIF_RECAP_GATE NOT armed"
      fi
    else
      rm -f "$_rg_tmp"; echo "  ⚠ could not arm AIF_RECAP_GATE — $settings left untouched"
    fi
  fi
}

# activate_husky_hookspath — point core.hooksPath at .husky so the shipped .husky/* hooks run
# (cih-s1 F2), never over a hook setup the consumer already runs (husky_hookspath_blocker) — that
# case is a NOT wired line with the reason. Sets HUSKY_HOOKSPATH_OWNED / HUSKY_HOOKS_BLOCKED for
# 99-finalize. Shared by setup.d/50-hooks.sh and install.sh do_refresh (refresh sweep 2026-09-29 G2):
# before it was shared, a --refresh never activated the hooks it had just re-copied.
activate_husky_hookspath() {
  local _hp_block _hp_prefix
  if [ -n "$DRY_RUN" ]; then
    echo "▶ git hooks → [dry-run] would set core.hooksPath=.husky"
  elif git -C "$PROJECT_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    # critical-review S4-3: never repoint a hook setup the consumer already runs (their own
    # hooksPath, live .git/hooks) or a hooksPath that would resolve outside this install root.
    _hp_block=$(husky_hookspath_blocker "$PROJECT_ROOT")
    if [ -n "$_hp_block" ]; then
      HUSKY_HOOKSPATH_OWNED=0
      HUSKY_HOOKS_BLOCKED="$_hp_block"
      echo "  ⊝ git hooks NOT activated: $_hp_block — kept as is"
      # Reason only (operator directive 2026-09-28): the consumer's own hook setup stays in charge,
      # and a subdirectory install would repoint the hooks of the whole repository — both are the
      # consumer's to decide, so the line names what is not active and why, with no command.
      _hp_prefix=$(git -C "$PROJECT_ROOT" rev-parse --show-prefix 2>/dev/null || true)
      note_not_wired "framework git hooks (${_hp_prefix}.husky/) — not active: $_hp_block, and getff does not repoint a hook setup the repository already has or one that covers more than this install"
    elif [ "$(git -C "$PROJECT_ROOT" config --get core.hooksPath 2>/dev/null)" = ".husky/_" ]; then
      HUSKY_HOOKSPATH_OWNED=0
      echo "▶ git hooks → core.hooksPath=.husky/_ kept (husky v9 runs .husky/pre-commit + pre-push)"
    else
      HUSKY_HOOKSPATH_OWNED=1
      git -C "$PROJECT_ROOT" config core.hooksPath .husky
      echo "▶ Activated git hooks → core.hooksPath=.husky"
    fi
  else
    echo "  ⊝ git hooks NOT activated — not a git repository"
    note_not_wired "framework git hooks (.husky/) — not active: $PROJECT_ROOT is not a git repository, so there is no core.hooksPath to set"
  fi
}

# husky_hookspath_blocker PROJECT_ROOT (critical-review S4-3)
# Echo ONE line naming why core.hooksPath must NOT be pointed at .husky — empty output means it is
# safe. Blocked when the consumer already runs its own hooks: a core.hooksPath other than ours
# (.husky, or husky v9's .husky/_ which calls .husky/<hook>), or — with core.hooksPath unset — any
# live non-sample hook in the hooks dir (lefthook, pre-commit, hand-written). Also blocked when the
# install root is below the git toplevel: a relative hooksPath resolves against the toplevel, where
# this .husky does not exist, so setting it would switch every hook off. Never fails (rc 0).
husky_hookspath_blocker() {
  local proj="$1" cur top here hooks_dir h
  git -C "$proj" rev-parse --git-dir >/dev/null 2>&1 || return 0
  cur=$(git -C "$proj" config --get core.hooksPath 2>/dev/null || true)
  case "$cur" in
    ""|.husky|.husky/|.husky/_|.husky/_/) ;;
    *) echo "core.hooksPath is already '$cur' (your own hooks)"; return 0 ;;
  esac
  top=$(git -C "$proj" rev-parse --show-toplevel 2>/dev/null || true)
  here=$(cd "$proj" 2>/dev/null && pwd -P)
  if [ -n "$top" ] && [ "$here" != "$(cd "$top" 2>/dev/null && pwd -P)" ]; then
    echo "the install root is not the git toplevel ($top)"; return 0
  fi
  if [ -z "$cur" ]; then
    hooks_dir=$(if cd "$proj" 2>/dev/null && cd "$(git rev-parse --git-path hooks 2>/dev/null)" 2>/dev/null; then pwd -P; fi)
    if [ -n "$hooks_dir" ]; then
      for h in "$hooks_dir"/*; do
        case "$h" in *.sample) continue ;; esac
        if [ -f "$h" ] && [ -x "$h" ]; then
          echo "live git hook ${h##*/} in $hooks_dir"; return 0
        fi
      done
    fi
  fi
  return 0
}

# note_not_wired <line> — record a framework piece left unwired because the consumer owns that
# surface (printed in the 99-finalize summary). Tolerates NOT_WIRED being undeclared (lib-only use).
note_not_wired() {
  NOT_WIRED+=("$1")
}

# print_not_wired — print the NOT-wired summary: a header, then one «- …» line per piece. Shared by
# 99-finalize and the toolchain lanes, which exit before 99-finalize runs and so print their own.
# Operator directive 2026-09-28 (Q4.7): each line names what was left undone and why; nothing here
# tells the reader what to do. The kept-values summary (print_kept_values) follows it, so every
# place that reports the install's gaps also reports what of the project's own it left in place.
# print_getff_added — the consumer-owned files getff inserted its block into this run (Q4.7,
# note_getff_added), each original kept in .ai-factory/before-getff/. Shared by setup.d/99-finalize.sh
# and install.sh do_refresh, whose eslint wiring can insert into the consumer's own configs too.
print_getff_added() {
  [ "${#GETFF_ADDED_TO[@]}" -gt 0 ] || return 0
  echo ""
  echo "✓  getff's block added to ${#GETFF_ADDED_TO[@]} of your own file(s) — by insertions only; each original is kept in .ai-factory/before-getff/:"
  printf '      - %s\n' "${GETFF_ADDED_TO[@]}"
}

print_not_wired() {
  if [ "${#NOT_WIRED[@]}" -gt 0 ]; then
    echo ""
    echo "⚠  ${#NOT_WIRED[@]} framework piece(s) NOT wired, or wired only in part — each line says why:"
    printf '      - %s\n' "${NOT_WIRED[@]}"
    echo ""
  fi
  print_kept_values
}

# note_getff_added <rel> — record a consumer file getff added its block to by insertions only (Q4.7),
# for 99-finalize's summary. Once per file: in a multi-stack monorepo the per-workspace synth-wire
# and the R2 wirer can both add to the same consumer config (cold review, 2026-09-28).
note_getff_added() {
  local _a
  for _a in ${GETFF_ADDED_TO[@]+"${GETFF_ADDED_TO[@]}"}; do [ "$_a" = "$1" ] && return 0; done
  GETFF_ADDED_TO+=("$1")
}

# note_kept_value <line> — record a value the project already had where getff would have written
# another (one-button fork 1 = A, operator log entry 28: the project's own setup wins). getff never
# replaces it; the line names where it is, the project's value and getff's. GETFF_KEPT_VALUES is
# created on the first call (install.sh does not declare it, so its cited line numbers stay put).
note_kept_value() {
  GETFF_KEPT_VALUES+=("$1")
}

# print_kept_values — the summary of note_kept_value lines; print_not_wired calls it.
print_kept_values() {
  [ -n "${GETFF_KEPT_VALUES+x}" ] || return 0
  [ "${#GETFF_KEPT_VALUES[@]}" -gt 0 ] || return 0
  echo ""
  echo "·  ${#GETFF_KEPT_VALUES[@]} of the project's own value(s) kept where getff uses another — getff does not replace them:"
  printf '      - %s\n' "${GETFF_KEPT_VALUES[@]}"
}

# handoff_ignore_local <root> — keep the handoff group's per-session files (_handoff-<id>.md,
# _residue-<id>.md under an orchestrator-prompts dir, setup.d/10-skills.sh §1k) out of git through
# <root>/.git/info/exclude: the clone's own list, so the project's .gitignore is left alone.
# Outside a git work tree there is nothing to commit them to, and nothing is done. Idempotent.
handoff_ignore_local() {
  local ex p added=""
  command -v git >/dev/null 2>&1 || return 0
  git -C "$1" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  ex="$(git -C "$1" rev-parse --git-path info/exclude 2>/dev/null)" || return 0
  case "$ex" in /*) ;; *) ex="$1/$ex" ;; esac
  mkdir -p "$(dirname "$ex")" 2>/dev/null || return 0
  for p in '**/orchestrator-prompts/_handoff-*.md' '**/orchestrator-prompts/_residue-*.md'; do
    grep -qxF -- "$p" "$ex" 2>/dev/null && continue
    printf '%s\n' "$p" >> "$ex" 2>/dev/null && added=1
  done
  [ -n "$added" ] && echo "  ✓ the handoff group's per-session files are git-ignored through .git/info/exclude (the project .gitignore is unchanged)"
  return 0
}

# DEPCRUISE_CONFIG_NAMES — the config names dependency-cruiser loads by default, in its own lookup
# order (doc/cli.md `--config`: .js, .cjs, .mjs, .ts, .cts, .mts, .json). Shared by
# foreign_tool_config and depcruise_config; packages/core/audit-self/check-arch-boundaries.sh ships
# to the consumer without lib.sh and repeats the list.
DEPCRUISE_CONFIG_NAMES=".dependency-cruiser.js .dependency-cruiser.cjs .dependency-cruiser.mjs .dependency-cruiser.ts .dependency-cruiser.cts .dependency-cruiser.mts .dependency-cruiser.json"

# depcruise_config <dir> — echo the dependency-cruiser config in <dir> that dependency-cruiser itself
# would load (the first of DEPCRUISE_CONFIG_NAMES present), or nothing.
depcruise_config() {
  local dir="$1" f
  for f in $DEPCRUISE_CONFIG_NAMES; do
    if [ -e "$dir/$f" ]; then echo "$f"; return 0; fi
  done
  return 0
}

# ESLINT_FLAT_CONFIG_NAMES — the flat config names ESLint 9 looks for in a directory, in its own
# lookup order (eslint lib/config/config-loader.js FLAT_CONFIG_FILENAMES): the first one present is
# the config ESLint loads there. packages/core/audit-self/check-rule-globs.sh and
# check-rule-enforced.sh ship to the consumer without lib.sh and repeat the list.
ESLINT_FLAT_CONFIG_NAMES="eslint.config.js eslint.config.mjs eslint.config.cjs eslint.config.ts eslint.config.mts eslint.config.cts"

# eslint_flat_config <dir> — echo the name of the flat config ESLint loads in <dir>, or nothing.
eslint_flat_config() {
  local dir="$1" f
  for f in $ESLINT_FLAT_CONFIG_NAMES; do
    if [ -e "$dir/$f" ]; then echo "$f"; return 0; fi
  done
  return 0
}

# eslint_flat_configs_under <dir> — the config ESLint loads in each directory at or under <dir> that
# has one (eslint_flat_config), NUL-terminated, once per directory. Pruned: node_modules, build output
# (dist, coverage, .stryker-tmp, .next), .git, and .claude/worktrees — Claude Code's checked-out copies
# of the repo, not packages of it. That is CFG_PRUNE of the push gates (check-rule-globs.sh,
# check-rule-enforced.sh) less its ./packages/core/{hooks,audit-self,principles,eslint-rules}: the
# subtrees the install vendors hold no config, so both find the same workspace configs and the install
# writes to the ones the gates then read. -mindepth 1: <dir> itself is never pruned, whatever its name. The
# per-package and per-workspace passes of 99-finalize read a directory the way ESLint does, so a
# package's own eslint.config.js is found as the root one is (they used to look for
# eslint.config.mjs only, and an eslint.config.js got nothing, unreported).
eslint_flat_configs_under() {
  local n f d seen="|" names=()
  for n in $ESLINT_FLAT_CONFIG_NAMES; do names+=( -o -name "$n" ); done
  while IFS= read -r -d '' f; do
    d=$(dirname "$f")
    case "$seen" in *"|$d|"*) continue ;; esac
    seen="$seen$d|"
    n=$(eslint_flat_config "$d")
    [ -z "$n" ] || printf '%s\0' "$d/$n"
  done < <(find "$1" -mindepth 1 \( -name node_modules -o -name dist -o -name coverage -o -name .stryker-tmp \
               -o -name .next -o -name .git -o -path '*/.claude/worktrees' \) -prune \
             -o \( "${names[@]:1}" \) -print0 2>/dev/null)
  return 0
}

# eslint_config_code <file> — <file> with its // and /* */ comments cut out, as the ESLint config's
# code: quoted strings stay, a /* */ comment may span lines, and a template literal's text and a regex
# literal are cut too (neither is a rule id). The install's greps for a rule id, RULE_GLOBS or a boundary
# glob read this, not the raw file — `// TODO: turn on 'rules-as-tests/no-unsafe-zod-parse'` is not R2
# wired (#1889 observation 7). uncomment() and the regexctx() it calls are the push gates' own (the
# rule-globs reader in packages/core/audit-self/check-rule-globs.sh and check-rule-enforced.sh, which
# ship without lib.sh), byte for byte: tests/install-sh/installer-greps-read-code.test.sh compares them.
# Prints nothing for a missing file, so a grep over the result is false as a grep of that file would be.
ESLINT_UNCOMMENT_AWK='
function regexctx(out,   w) {
  if (last == "" || index("(,=:[!&|?{};+-*%<>~^}", last) > 0) return 1
  if (last !~ /[A-Za-z]/) return 0
  w = out; sub(/[[:space:]]+$/, "", w)
  if (!match(w, /[A-Za-z_$][A-Za-z0-9_$]*$/)) return 0
  return substr(w, RSTART) ~ /^(return|typeof|case|in|of|delete|void|throw|new|else|do|yield|await|instanceof)$/
}
function uncomment(s,   out, c, q, i, j, n, cls) {
  out = ""; q = ""; n = length(s)
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (incmt) { if (c == "*" && substr(s, i + 1, 1) == "/") { incmt = 0; i++ }; continue }
    if (intpl) { if (c == "\\") i++; else if (c == "`") { intpl = 0; out = out c; last = c }; continue }
    if (q != "") { out = out c; if (c == "\\") { out = out substr(s, i + 1, 1); i++ } else if (c == q) { q = ""; last = c }; continue }
    if (c == "/" && substr(s, i + 1, 1) == "/") break
    if (c == "/" && substr(s, i + 1, 1) == "*") { incmt = 1; i++; continue }
    if (c == "/" && regexctx(out)) {
      cls = 0
      for (j = i + 1; j <= n; j++) {
        c = substr(s, j, 1)
        if (c == "\\") j++
        else if (cls) { if (c == "]") cls = 0 }
        else if (c == "[") cls = 1
        else if (c == "/") break
      }
      if (j <= n) { out = out "0"; last = "0"; i = j; continue }
      c = "/"
    }
    if (c == "`") { intpl = 1; out = out c; last = c; continue }
    if (c == sq || c == dq) q = c
    out = out c
    if (c !~ /[[:space:]]/) last = c
  }
  return out
}
'
eslint_config_code() {
  [ -f "$1" ] && [ -r "$1" ] || return 0
  awk -v sq="'" -v dq='"' "$ESLINT_UNCOMMENT_AWK"'{ print uncomment($0) }' "$1" 2>/dev/null || return 0
}

# eslint_config_has_getff_rules <file> — true when the config names one of getff's rules
# (rules-as-tests/…) or imports / re-exports / require()s, by a relative path, a config that does: a
# workspace config spreading a sibling's getff preset has getff's rules (second cold review, after
# #1868). Every relative import on a line counts (third cold review). Followed up to
# four imports deep, each file read once, so an import cycle ends. A bare package import is not
# followed — what it resolves to is not a file of this project to read. Each file is read as code
# (eslint_config_code): a rule id or an import in a comment does not count.
eslint_config_has_getff_rules() {
  local seen="|" f dir spec code depth=0
  local queue=("$1") next
  while [ "${#queue[@]}" -gt 0 ] && [ "$depth" -le 4 ]; do
    next=()
    for f in "${queue[@]}"; do
      case "$seen" in *"|$f|"*) continue ;; esac
      seen="$seen$f|"
      [ -f "$f" ] || continue
      code=$(eslint_config_code "$f")   # a rule or an import in a comment is not in the config
      grep -q 'rules-as-tests/' <<<"$code" && return 0
      dir=$(dirname "$f")
      while IFS= read -r spec; do
        [ -n "$spec" ] && next+=("$dir/$spec")
      done < <(grep -oE "(from|import|require)[[:space:]]*[(]?[[:space:]]*['\"]\.\.?/[^'\"]+['\"]" <<<"$code" \
                 | sed -E "s/.*['\"](\.\.?\/[^'\"]+)['\"]$/\1/")
    done
    queue=(${next[@]+"${next[@]}"})
    depth=$((depth + 1))
  done
  return 1
}

# note_eslint_config_not_esm <abs-dir> <config-name> — the not-wired line for a flat config getff does
# not add its block to: an eslint.config.cjs/.ts/.mts/.cts has no ES-module export to append to.
# Named once however many steps reach it — 40-configs places nothing beside it, and each 99-finalize
# pass that would add to it finds it again.
note_eslint_config_not_esm() {
  local line n where="$1"
  # The directory as the summary names it: project-relative, never the absolute install path (#1878).
  if [ "$where" = "${PROJECT_ROOT:-}" ]; then where="the project root"; else where="${where#"${PROJECT_ROOT:-}"/}"; fi
  line="eslint: getff's rules are not in the ESLint config of $where — your $2 configures ESLint there, and getff adds its block only to an ES-module flat config (eslint.config.js or eslint.config.mjs)"
  for n in ${NOT_WIRED[@]+"${NOT_WIRED[@]}"}; do [ "$n" = "$line" ] && return 0; done
  note_not_wired "$line"
}

# KEPT_ORIGINALS — the files whose original this install run has kept (keep_original_mark). A file
# two passes write — the live snippet, then R2, into one workspace config — is snapshotted by the
# first only: the second pass's copy would already carry the first pass's block, and be announced
# as a second «original» (cold-review F9). Keyed on the PHYSICAL path (_keep_original_canon): the
# writers spell one file differently — session-settings marks install.sh's logical $PROJECT_ROOT,
# the wire resolves pwd -P — and an exact compare then double-keeps settings.local.json when the
# install runs from a symlinked project root (rework review 56ca7a86b7e4): the second original
# holds the intermediate, and the undo command restores that instead of the person's file.
KEPT_ORIGINALS=()

# _keep_original_canon <path> — echo <path> in the one KEPT_ORIGINALS spelling: its real directory
# (cd + pwd -P, what bridge_wire_project already resolves) + the final component, built from shell
# expansions only — W7e runs the keep with a PATH that has neither dirname nor basename. A path
# whose directory cannot be resolved echoes unchanged, so the key stays stable for it.
_keep_original_canon() {
  local d b
  case "$1" in
    */*) d="${1%/*}" b="${1##*/}" ;;
    *) d=. b="$1" ;;
  esac
  d=$(cd "$d" 2>/dev/null && pwd -P) || { echo "$1"; return 0; }
  echo "$d/$b"
}

# keep_original_snapshot <abs-file> — before getff writes into a file the consumer owns (operator
# decision Q4.7, 2026-09-28: getff adds its block to the consumer's ESLint config itself, keeping
# the original), copy the file aside and echo the copy's path. Pair it with keep_original_settle.
# Echoes nothing for a file whose original this run already kept (KEPT_ORIGINALS) — the compare is
# on the canonical spelling, so the writers' differing path spellings cannot double-keep.
keep_original_snapshot() {
  local f k snap
  f=$(_keep_original_canon "$1")
  for k in ${KEPT_ORIGINALS[@]+"${KEPT_ORIGINALS[@]}"}; do [ "$k" = "$f" ] && return 0; done
  snap=$(mktemp "${TMPDIR:-/tmp}/getff-before.XXXXXX") || return 1
  if ! cp "$f" "$snap" 2>/dev/null; then rm -f "$snap"; return 1; fi
  echo "$snap"
}

# keep_original_mark <abs-file> — record that this run kept <abs-file>'s original (keep_original_settle
# echoed where), so a later keep_original_snapshot of it keeps nothing more. The key is canonical
# (_keep_original_canon), one spelling for every writer. Call it in the install's own shell: settle
# runs inside $(…), where a global it set would be lost.
keep_original_mark() {
  KEPT_ORIGINALS+=("$(_keep_original_canon "$1")")
}

# keep_original_settle <abs-file> <snapshot> — after the write: when it changed the file, move the
# snapshot to .ai-factory/before-getff/<path from the project root>.<sha8> and echo where it went
# (the same <name>.<sha8> shape as .ai-factory/refresh-conflicts/); when it did not, drop the
# snapshot and echo nothing, so a re-install that adds nothing keeps no second copy.
# When the changed file's original cannot be kept aside (mkdir/mv fails), the write is undone — the
# original goes back in place, a warning names the file on stderr — and it returns 1: the caller
# reports getff's block as not wired (cold-review F10: the snapshot used to be deleted silently).
keep_original_settle() {
  local f snap sum8 dest rel root
  f=$(_keep_original_canon "$1")
  snap="$2"
  [ -n "$snap" ] && [ -f "$snap" ] || return 0
  if cmp -s "$snap" "$f"; then rm -f "$snap"; return 0; fi
  sum8=$(_hash256 "$snap") || sum8=original
  # The rel strip compares one spelling on both sides: a caller's file under a symlinked project
  # root (the wire's pwd -P against install.sh's logical $PROJECT_ROOT) strips to the same
  # relative path as the agreeing case, so the original lands at .ai-factory/before-getff/<rel>
  # and not nested under a spelled-out absolute path.
  root=$(_keep_original_canon "${PROJECT_ROOT:-.}")
  rel="${f#"$root"/}"
  dest="${PROJECT_ROOT:-.}/.ai-factory/before-getff/$rel.${sum8:0:8}"
  if mkdir -p "$(dirname "$dest")" 2>/dev/null && mv "$snap" "$dest" 2>/dev/null; then
    echo "$dest"
    return 0
  fi
  if cp "$snap" "$f" 2>/dev/null; then
    rm -f "$snap"
    echo "  ⚠ could not keep your original $rel at ${dest#"${PROJECT_ROOT:-.}"/} — getff's changes to it are undone, it is as it was" >&2
  else
    echo "  ⚠ could not keep your original $rel at ${dest#"${PROJECT_ROOT:-.}"/}, nor put it back — it is at $snap" >&2
  fi
  return 1
}

# foreign_tool_config <dir> <eslint|lint-staged|prettier|dependency-cruiser> — echo the consumer's own config for that
# tool in <dir> under any name OTHER than the one we ship (critical-review S4-2/S4-4/S4-5). copy_safe
# only sees its exact destination name, so a consumer eslint.config.cjs, .prettierrc or
# package.json#lint-staged used to get our file placed beside it — and each tool picks ours first,
# which switched the consumer's settings off without a word. Echoes nothing when there is none.
# The package.json key is read as JSON (node): a devDependency named "lint-staged" is not a config.
foreign_tool_config() {
  local dir="$1" kind="$2" names key f
  case "$kind" in
    eslint)
      # Flat names only: the install pins eslint@^9 (70-deps CORE_DEVDEPS), which never reads an
      # .eslintrc* / package.json#eslintConfig — see legacy_eslint_config below.
      names="eslint.config.js eslint.config.cjs eslint.config.ts eslint.config.mts eslint.config.cts"
      key="" ;;
    lint-staged)
      names=".lintstagedrc .lintstagedrc.js .lintstagedrc.cjs .lintstagedrc.mjs .lintstagedrc.ts .lintstagedrc.yaml .lintstagedrc.yml lint-staged.config.js lint-staged.config.cjs lint-staged.config.mjs lint-staged.config.ts"
      key=lint-staged ;;
    prettier)
      names=".prettierrc .prettierrc.yaml .prettierrc.yml .prettierrc.json5 .prettierrc.js .prettierrc.cjs .prettierrc.mjs .prettierrc.ts .prettierrc.toml prettier.config.js prettier.config.cjs prettier.config.mjs prettier.config.ts"
      key=prettier ;;
    dependency-cruiser)
      # Every name dependency-cruiser loads by default except the .mjs we ship — a .cjs left by an
      # earlier getff install is consumer-owned after that install (refresh never touches it).
      names="${DEPCRUISE_CONFIG_NAMES/.dependency-cruiser.mjs /}"
      key="" ;;
    *) return 0 ;;
  esac
  for f in $names; do
    if [ -e "$dir/$f" ]; then echo "$f"; return 0; fi
  done
  if [ -n "$key" ] && [ -f "$dir/package.json" ] && command -v node >/dev/null 2>&1 \
    && GETFF_PKG="$dir/package.json" GETFF_KEY="$key" node -e '
      const p = JSON.parse(require("fs").readFileSync(process.env.GETFF_PKG, "utf8"));
      process.exit(p && Object.prototype.hasOwnProperty.call(p, process.env.GETFF_KEY) ? 0 : 1);
    ' 2>/dev/null; then
    echo "package.json#$key"
  fi
  return 0
}

# legacy_eslint_config <dir> — echo the eslintrc-format config in <dir> (.eslintrc*, or
# package.json#eslintConfig), or nothing. ESLint 9 ignores these, so they are NOT a reason to skip
# the flat config (skipping left ESLint with no config and the placed lint-staged `eslint --fix`
# failed every commit — critical-review cold pass M1); the consumer is told instead.
legacy_eslint_config() {
  local dir="$1" f
  for f in .eslintrc .eslintrc.js .eslintrc.cjs .eslintrc.json .eslintrc.yml .eslintrc.yaml; do
    if [ -e "$dir/$f" ]; then echo "$f"; return 0; fi
  done
  if [ -f "$dir/package.json" ] && command -v node >/dev/null 2>&1 \
    && GETFF_PKG="$dir/package.json" node -e '
      const p = JSON.parse(require("fs").readFileSync(process.env.GETFF_PKG, "utf8"));
      process.exit(p && Object.prototype.hasOwnProperty.call(p, "eslintConfig") ? 0 : 1);
    ' 2>/dev/null; then
    echo "package.json#eslintConfig"
  fi
  return 0
}

# project_linter <dir> — the linter the project in <dir> runs: eslint | oxlint | biome | none (P2 §1,
# the linter slot). `scripts.lint` names it first (its first word: eslint / next → eslint, oxlint,
# biome); otherwise the tool's own config file names (oxlint: .oxlintrc.json(c), oxlint.config.(m)ts;
# Biome: biome.json(c), .biome.json(c); ESLint: a flat or eslintrc config). Never guessed past that.
project_linter() {
  local dir="$1" first="" f
  if [ -f "$dir/package.json" ] && command -v node >/dev/null 2>&1; then
    first=$(GETFF_PKG="$dir/package.json" node -e '
      try { const s = (JSON.parse(require("fs").readFileSync(process.env.GETFF_PKG, "utf8")).scripts || {}).lint;
        if (typeof s === "string") console.log(s.trim().split(/\s+/)[0]); } catch {}' 2>/dev/null)
  fi
  case "$first" in
    eslint|next) echo eslint; return 0 ;;
    oxlint|biome) echo "$first"; return 0 ;;
  esac
  for f in .oxlintrc.json .oxlintrc.jsonc oxlint.config.ts oxlint.config.mts; do
    [ -e "$dir/$f" ] && { echo oxlint; return 0; }
  done
  for f in biome.json biome.jsonc .biome.json .biome.jsonc; do
    [ -e "$dir/$f" ] && { echo biome; return 0; }
  done
  if [ -e "$dir/eslint.config.mjs" ] || [ -n "$(foreign_tool_config "$dir" eslint)" ] \
    || [ -n "$(legacy_eslint_config "$dir")" ]; then
    echo eslint; return 0
  fi
  echo none
}

# W2: nonempty scripts.lint is the proof-driving command, independent of preset selection.
project_lint_command() {
  local dir="$1"
  if [ -f "$dir/package.json" ] && command -v node >/dev/null 2>&1; then
    GETFF_PKG="$dir/package.json" node -e '
      try { const s = (JSON.parse(require("fs").readFileSync(process.env.GETFF_PKG, "utf8")).scripts || {}).lint;
        if (typeof s === "string" && s.trim()) console.log(s); } catch {}' 2>/dev/null
  elif [ -f "$dir/package.json" ]; then
    grep -qE '"lint"[[:space:]]*:[[:space:]]*"[^"]' "$dir/package.json" && echo "(lint key present)"
    return 0
  fi
  return 0
}

# project_formatter <dir> — the formatter the project in <dir> has: prettier | biome | dprint | none.
project_formatter() {
  local dir="$1" f
  if [ -e "$dir/.prettierrc.json" ] || [ -n "$(foreign_tool_config "$dir" prettier)" ]; then echo prettier; return 0; fi
  for f in biome.json biome.jsonc .biome.json .biome.jsonc; do
    [ -e "$dir/$f" ] && { echo biome; return 0; }
  done
  for f in dprint.json .dprint.json dprint.jsonc .dprint.jsonc; do
    [ -e "$dir/$f" ] && { echo dprint; return 0; }
  done
  echo none
}

# record_project_checks <file> <body> — write <body> as the <!-- aif:project-checks:begin/end -->
# block of <file> (.ai-factory/tool-decisions.md): the block is replaced in place when present, else
# appended. Every other line of the file — another tool's block before or after it included — is
# left byte-for-byte. The record's readers: scripts/run-armed.sh (validate, CI, lint-staged, the
# pre-push probe) and the agent report (P1, P5).
record_project_checks() {
  local file="$1" body="$2" tmp
  local b='<!-- aif:project-checks:begin -->' e='<!-- aif:project-checks:end -->'
  mkdir -p "$(dirname "$file")" || return 1
  [ -f "$file" ] || printf '# Tool decisions\n' > "$file"
  tmp=$(mktemp) || return 1
  if grep -qxF "$b" "$file" && grep -qxF "$e" "$file"; then
    GETFF_BODY="$body" awk -v b="$b" -v e="$e" '
      $0==b { print; print ENVIRON["GETFF_BODY"]; skip=1; next }
      $0==e { skip=0 }
      !skip' "$file" > "$tmp"
  else
    { cat "$file"; [ -z "$(tail -c1 "$file")" ] || echo; echo; echo "$b"; printf '%s\n' "$body"; echo "$e"; } > "$tmp"
  fi
  # The WRITE's status is the function's — a failed final cat (read-only .ai-factory/, a 444
  # record file, ENOSPC mid-write) must reach every caller's not-wired arm, not be swallowed by
  # rm's 0. Callers branch on this status to decide between «recorded» and the loud
  # note_not_wired degradation (99-finalize.sh arm pass, record_lane_checks, the python lane's
  # _py_record_project_checks, whose runner ships only behind a written record).
  local rc=0
  cat "$tmp" > "$file" || rc=1
  rm -f "$tmp"
  return "$rc"
}

# record_add_unlisted <file> <reason> <command…> — each command the record lists under neither
# heading goes in as a not-armed line with <reason>; every line already there is kept byte-for-byte.
# run-armed.sh runs a command its record does not list, so a check a newer getff (or another writer,
# such as the rule generator) brings must be listed before a hook runs it.
record_add_unlisted() {
  local file="$1" why="$2" c add="" tmp listed
  local b='<!-- aif:project-checks:begin -->' e='<!-- aif:project-checks:end -->'
  shift 2
  grep -qxF "$b" "$file" 2>/dev/null || return 1
  # The listed commands, read once; a here-string, not a pipe, into grep -q (pipefail: an early
  # exit can SIGPIPE the producer and read a listed command as missing).
  listed=$(awk -v b="$b" -v e="$e" '{sub(/\r$/,"")} $0==e{f=0} f; $0==b{f=1}' "$file" | sed -n 's/^- //p' | sed 's/ # .*$//')
  for c in "$@"; do
    grep -qxF -- "$c" <<<"$listed" || add="$add- $c # $why"$'\n'
  done
  [ -n "$add" ] || return 0
  tmp=$(mktemp) || return 1
  GETFF_ADD="$add" awk -v b="$b" -v e="$e" '{r=$0; sub(/\r$/,"",r)} r==b{f=1} r==e{f=0} {print}
    f && r=="not-armed:" {printf "%s", ENVIRON["GETFF_ADD"]}' "$file" > "$tmp" && cat "$tmp" > "$file"
  rm -f "$tmp"
}

# The package.json scripts the record governs: each check getff adds to a blocking channel
# (validate, CI, lint-staged, pre-push). 99-finalize's arm pass and --refresh's record read them.
PROJECT_CHECKS=(typecheck lint format:check arch:check audit:docs check:globs check:enforced check:arch-boundaries check:lintstaged check:fences-fire check:shields-up test)
# The pre-push sections that read the project's own files (P2, advisor: the P6 blocker class) run on
# their own through these delivered scripts: no package.json script, no dependencies needed. The
# generated-rule mutation runner (P5) is recorded here too, but from the rule generator's verdict:
# the arm pass never runs it (gen_mut_not_armed_why).
PROJECT_HOOK_CHECKS=(check-ci-pins.sh check-doc-links.sh run-generated-rule-mutation.sh)

# gen_mut_not_armed_why — why the generated-rule mutation check is not armed, or nothing when it is.
# The verdict is the rule generator's own run (P5: setup.d/80-rule-bootstrap.sh exports GEN_MUT_RC and
# GEN_MUT_WHY only when it proved the rules it wrote); it is reused, never re-run. One line, with no
# « # » — that is the record's command/reason separator.
gen_mut_not_armed_why() {
  case "${GEN_MUT_RC:-}" in
    0) ;;
    "") echo "no generated rules this pass" ;;
    *) printf '%s\n' "${GEN_MUT_WHY:-exits $GEN_MUT_RC at install}" | head -1 | sed 's/ # / - /g' ;;
  esac
}

# project_hook_checks — the record command of each PROJECT_HOOK_CHECKS script this project has.
project_hook_checks() {
  local f
  # ${A[@]+…} guard: install.sh:1823 assigns PROJECT_HOOK_CHECKS=() for stack «generic», so the
  # array can be empty — bash <4.4 aborts the bare expansion under set -u (B32-EMPTY).
  for f in ${PROJECT_HOOK_CHECKS[@]+"${PROJECT_HOOK_CHECKS[@]}"}; do [ -f "$PROJECT_ROOT/scripts/$f" ] && echo "bash scripts/$f"; done
  return 0
}

# project_check_scripts — `<name>\t<script value>` for each PROJECT_CHECKS script in the project's
# package.json (nothing without a package.json or node).
project_check_scripts() {
  [ -f "$PROJECT_ROOT/package.json" ] && command -v node >/dev/null 2>&1 || return 0
  GETFF_PKG="$PROJECT_ROOT/package.json" GETFF_NAMES="${PROJECT_CHECKS[*]+"${PROJECT_CHECKS[*]}"}" node -e '
    const s = JSON.parse(require("fs").readFileSync(process.env.GETFF_PKG, "utf8")).scripts || {};
    for (const n of process.env.GETFF_NAMES.split(" "))
      if (typeof s[n] === "string") console.log(n + "\t" + s[n].replace(/[\t\n]/g, " "));' 2>/dev/null || true
}

# project_check_cmd <name> <script value> — the check as the project would type it (a record line).
project_check_cmd() {
  if [[ "$2" =~ ^(bash\ )?(\./)?scripts/([A-Za-z0-9._-]+\.sh)$ ]]; then echo "bash scripts/${BASH_REMATCH[3]}"
  elif [ "$1" = test ]; then echo "npm test"
  else echo "npm run $1"; fi
}

# project_check_structural_why <linter> <name> — the «not wired:» reason of a check that cannot run
# with this linter, or nothing. P2 G5: these gates read getff's ESLint config, which an oxlint / Biome
# project does not get; run-armed --probe never re-runs a line with this prefix. 99-finalize's arm pass
# and --refresh's record (record_unrun_checks) share it.
project_check_structural_why() {
  case "$1:$2" in
    oxlint:check:globs|oxlint:check:enforced|oxlint:check:fences-fire|biome:check:globs|biome:check:enforced|biome:check:fences-fire)
      echo "not wired: reads getff's ESLint config, and this project lints with $1" ;;
  esac
}

# lint_script_pass_unpruned <root> — once the install records existing findings in
# eslint-suppressions.json, fixing one leaves a suppression that no longer occurs, and a plain
# `eslint .` exits 2 on it: the armed lint would turn red because old code got better (P2 cold review
# M2). getff's own ESLint `lint` script gains --pass-on-unpruned-suppressions; any other is left alone.
lint_script_pass_unpruned() {
  node -e '
    const fs = require("fs"); const f = process.argv[1]; const j = JSON.parse(fs.readFileSync(f, "utf8"));
    const s = (j.scripts || {}).lint || ""; const flag = "--pass-on-unpruned-suppressions";
    if (!/^eslint\s/.test(s) || s.includes(flag)) process.exit(0);
    j.scripts.lint = s + " " + flag; fs.writeFileSync(f, JSON.stringify(j, null, 2) + "\n");
  ' "$1/package.json"
}

# record_unrun_checks — --refresh on a project installed before the record: it now gets
# scripts/run-armed.sh, which the refreshed pre-push hook reads, so it needs a record. Every check is
# recorded not-armed, not run: the first validate or push probes each one and arms it once it exits 0.
# A record already there keeps every line (it carries what the project has armed since); a hook check
# or a check script it does not list yet — one the refresh's package.json merge just added, say — is
# added not-armed, not run (a check that cannot run with the project's linter gets its «not wired:»
# reason). do_refresh calls this after merge_canonical_scripts for that reason.
record_unrun_checks() {
  local f="$PROJECT_ROOT/.ai-factory/tool-decisions.md" body n v c s lin
  local why="recorded by --refresh, not run yet: the first validate or push arms it once it exits 0"
  local hc=()
  [ "${DRY_RUN:-}" = "--dry-run" ] && return 0
  while IFS= read -r c; do [ -n "$c" ] && hc+=("$c"); done <<< "$(project_hook_checks)"
  if grep -qxF '<!-- aif:project-checks:begin -->' "$f" 2>/dev/null; then
    lin="${LINTER_SLOT:-$(project_linter "$PROJECT_ROOT")}"
    while IFS=$'\t' read -r n v; do
      [ -n "$n" ] || continue
      c=$(project_check_cmd "$n" "$v"); s=$(project_check_structural_why "$lin" "$n")
      if [ -n "$s" ]; then
        record_add_unlisted "$f" "$s" "$c" \
          || note_not_wired "$c — not added to the project-checks record, so validate runs it whatever it returns"
      else hc+=("$c"); fi
    done <<< "$(project_check_scripts)"
    [ "${#hc[@]}" -eq 0 ] || record_add_unlisted "$f" "$why" "${hc[@]}" \
      || note_not_wired "${hc[*]} — not added to the project-checks record, so the pre-push hook runs them whatever they return"
    return 0
  fi
  body="### How this project checks itself (recorded by install.sh --refresh)
stack: ${STACK:-unknown}
linter: $(project_linter "$PROJECT_ROOT")
formatter: $(project_formatter "$PROJECT_ROOT")
armed:
not-armed:"
  while IFS=$'\t' read -r n v; do
    [ -n "$n" ] || continue
    body="$body
- $(project_check_cmd "$n" "$v") # $why"
  done <<< "$(project_check_scripts)"
  for c in ${hc[@]+"${hc[@]}"}; do body="$body
- $c # $why"; done
  if record_project_checks "$f" "$body"; then
    echo "  ✓ .ai-factory/tool-decisions.md: recorded how this project checks itself — nothing armed yet; the first validate or push arms each check once it exits 0"
  else
    note_not_wired "the project-checks record in .ai-factory/tool-decisions.md — not written, so scripts/run-armed.sh (the pre-push hook) stops with «no readable record»"
  fi
}

# record_lane_checks <lane> — the record of an alpha toolchain lane (python / cargo / go): the lane
# places no getff check in a blocking channel the record governs, so both lists are empty — present,
# because an empty list is valid only when the record says so (P2 C7). --dry-run writes nothing.
record_lane_checks() {
  [ "${DRY_RUN:-}" = "--dry-run" ] && return 0
  record_project_checks "$PROJECT_ROOT/.ai-factory/tool-decisions.md" "### How this project checks itself (recorded by install.sh)
stack: $1
armed:
not-armed:" || note_not_wired "the project-checks record in .ai-factory/tool-decisions.md — not written"
}

# copy_unless_foreign <eslint|lint-staged|prettier|dependency-cruiser> <src> <dst> [copy_safe args…] — copy_safe, unless
# the consumer already configures that tool under another name in dst's directory: then place
# nothing, keep theirs, and record it for the not-wired summary (operator decision 2026-09-23:
# skip + report, never overwrite or merge a consumer's tool config). An eslint.config.js is not
# recorded, at the root or in a workspace: 99-finalize adds getff's block to it (operator decision Q4.7).
copy_unless_foreign() {
  local kind="$1" src="$2" dst="$3" own where
  shift 3
  # P2 G5 / K4: a project that lints with oxlint or Biome, or formats with Biome or dprint (the slots
  # 40-configs read before anything was placed), keeps that tool as its only one: getff places no
  # ESLint / prettier config beside it. Not a gap — the project's own tool runs.
  if { [ "$kind" = eslint ] && { [ "${LINTER_SLOT:-}" = oxlint ] || [ "${LINTER_SLOT:-}" = biome ]; }; } \
     || { [ "$kind" = prettier ] && { [ "${FORMATTER_SLOT:-}" = biome ] || [ "${FORMATTER_SLOT:-}" = dprint ]; }; }; then
    own=$FORMATTER_SLOT; [ "$kind" = eslint ] && own=$LINTER_SLOT
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would skip: $dst (your project runs $own instead)"
    else
      echo "  ⊝ ${dst#"${PROJECT_ROOT:-}"/} not placed — your project runs $own instead"
    fi
    return 0
  fi
  own=$(foreign_tool_config "$(dirname "$dst")" "$kind")
  # The directory as the summary names it: project-relative, never the absolute install path.
  where="${dst%/*}"
  if [ "$where" = "${PROJECT_ROOT:-}" ]; then where="the project root"; else where="${where#"${PROJECT_ROOT:-}"/}"; fi
  if [ -n "$own" ]; then
    if [ "$DRY_RUN" = "--dry-run" ]; then
      echo "  [dry-run] would skip: $dst (your own $kind config $own is kept)"
    else
      echo "  ⊝ $dst not placed — your own $kind config ($own) is kept"
    fi
    if [ "$kind" != "eslint" ]; then
      # Reason only (operator directive 2026-09-28): getff adds its block to a consumer's own ESLint
      # config (Q4.7) but not to a prettier / lint-staged / dependency-cruiser one (decision
      # 2026-09-23 stands for those), so the line names what stays out and why — no merge step.
      note_not_wired "$kind: getff's ${dst##*/} is not in $where — your $own configures $kind there, and getff does not change a project's own $kind config, so $kind runs with your settings only"
    elif [ "$own" = "eslint.config.js" ]; then
      # 99-finalize adds getff's block to an eslint.config.js — at the root and in a workspace — the
      # way it does to a consumer's own eslint.config.mjs (operator decision Q4.7), and reports the
      # outcome there.
      :
    else
      note_eslint_config_not_esm "$(dirname "$dst")" "$own"
      # The root ESLint config is what the self-verify fences-fire claim is about (99-finalize).
      if [ "$(dirname "$dst")" = "${PROJECT_ROOT:-}" ]; then
        ESLINT_ROOT_NOT_WIRED=1
      fi
    fi
    return 0
  fi
  copy_safe "$src" "$dst" "$@"
  if [ "$kind" = "eslint" ] && [ "$DRY_RUN" != "--dry-run" ]; then
    own=$(legacy_eslint_config "$(dirname "$dst")")
    # Reason only: carrying the eslintrc rules over is a migration getff does not run — the
    # official @eslint/migrate-config writes eslint.config.mjs (the file getff just placed), needs
    # the network and new packages, and drops any logic in a JS eslintrc (prior-art-evaluations.md#289).
    [ -z "$own" ] || note_not_wired "eslint: your $own in $where is not read by ESLint 9 (flat config only), so its rules are not in the lint — ${dst##*/} drives lint there, and getff does not migrate an eslintrc"
  fi
}

# husky_note_consumer_hooks PKG_ROOT PROJECT_ROOT (critical-review S3-1)
# Call BEFORE 50-hooks' copy_safe of .husky/pre-{commit,push}. Appends to HUSKY_CONSUMER_HOOKS the
# name of every hook already on disk whose bytes differ from the shipped template and that lacks
# the framework's identity marker: those are the consumer's own, copy_safe will keep them, and
# reassert_husky_shields must keep them too. A hook byte-identical to the template, or marked as
# the framework's, is the framework's own delivery and stays re-assertable. Under
# --force the consumer asked for the overwrite (copy_safe preserves a copy), so nothing is noted.
HUSKY_CONSUMER_HOOKS=""
husky_note_consumer_hooks() {
  local fw_root="$1" proj="$2" hook src dst
  [ "${FORCE:-}" = "--force" ] && return 0
  for hook in pre-commit pre-push; do
    src="$fw_root/packages/core/templates/shared/husky-$hook.sh"; dst="$proj/.husky/$hook"
    [ -e "$dst" ] || continue
    cmp -s "$src" "$dst" && continue
    # An older framework revision carries the hook's identity marker (pre-commit since #1001,
    # pre-push since 2026-05-22): still the framework's, still re-assertable on an upgrade.
    case "$hook" in
      pre-commit) grep -q '@aif-shield: pre-commit' "$dst" 2>/dev/null && continue ;;
      pre-push)   grep -q 'shipped by install.sh via husky-pre-push.sh' "$dst" 2>/dev/null && continue ;;
    esac
    HUSKY_CONSUMER_HOOKS="$HUSKY_CONSUMER_HOOKS $hook"
  done
  return 0
}

# reassert_husky_shields PKG_ROOT PROJECT_ROOT (GH #975)
# 50-hooks copies .husky/pre-{commit,push} + sets core.hooksPath BEFORE 70-deps. A consumer
# whose package.json declares a `prepare`-driven git-hooks manager (simple-git-hooks, or husky
# re-init) has that lifecycle FIRE during 70-deps' package-manager install — regenerating
# `.husky/` from ITS config and, having no pre-push entry, REMOVING the framework's
# `.husky/pre-push` (and replacing pre-commit). The framework push shield is then gone before
# self-verify runs. Re-assert the framework shields AFTER deps: force-overwrite each hook only
# when its content differs from the shipped template (idempotent), re-chmod, and re-pin
# core.hooksPath (a competing manager may have repointed it). Echoes an honest WARN naming the
# competing manager when it actually re-asserted (a FUTURE install may re-clobber). Callers gate
# this on DEPS_INSTALLED=1 (a --force/no-deps install never runs the prepare lifecycle).
reassert_husky_shields() {
  # NB: local is `fw_root`, NOT `pkg_root` — a `pkg_root` local is a case-variant of the
  # global PKG_ROOT and trips shellcheck 0.9.0 SC2153 on the pre-existing PKG_ROOT uses.
  local fw_root="$1" proj="$2"
  local reasserted=0 pair src dst
  for pair in \
    "packages/core/templates/shared/husky-pre-commit.sh:.husky/pre-commit" \
    "packages/core/templates/shared/husky-pre-push.sh:.husky/pre-push"; do
    src="$fw_root/${pair%%:*}"; dst="$proj/${pair##*:}"
    [ -f "$src" ] || continue
    # S3-1: a hook the consumer owned before this install is theirs — never re-assert over it.
    case " ${HUSKY_CONSUMER_HOOKS:-} " in *" ${dst##*/} "*) continue ;; esac
    if [ ! -f "$dst" ] || ! cmp -s "$src" "$dst"; then
      mkdir -p "$(dirname "$dst")"
      cp "$src" "$dst"
      chmod +x "$dst" 2>/dev/null || true
      reasserted=1
    fi
  done
  # S4-3: re-pin only when this install is the one that pointed core.hooksPath at .husky (50-hooks
  # sets HUSKY_HOOKSPATH_OWNED=1) — never over a hook setup the consumer owns. Lib-only callers
  # (tests) that do not set it keep the historical re-pin.
  if [ "${HUSKY_HOOKSPATH_OWNED:-1}" = "1" ]; then
    git -C "$proj" config core.hooksPath .husky 2>/dev/null || true
  fi
  if [ "$reasserted" = "1" ]; then
    local mgr=""
    grep -q '"simple-git-hooks"' "$proj/package.json" 2>/dev/null && mgr="simple-git-hooks"
    echo "⚠  re-asserted framework .husky/pre-push + pre-commit after dep-install${mgr:+ (a competing \"$mgr\" prepare hook had clobbered them)} — a later package-manager install can clobber them again while that manager's hooks stay installed. (GH #975)"
  fi
  return 0
}

# json_edit_node FILE JS [ARG…] — the jq-less path for the installer's JSON writes (.claude/settings.json,
# .mcp.json). Reads FILE as JSON (an absent file reads as {}), runs JS as the body of a function
# (o, args) — o the parsed object, args the ARGs — and writes what it returns next to FILE, then renames
# it into place. JS returning nothing means «already there»: nothing is written, rc 3. rc 1 = node is
# not on PATH, FILE is not JSON, or the write failed; FILE is then left as it was and no .tmp remains.
# Before this helper a missing jq printed «add manually to …» — a manual step (operator directive
# 2026-09-28: the install never hands one back); node is present wherever the JS/TS install runs.
json_edit_node() {
  local file="$1" js="$2"
  shift 2
  command -v node >/dev/null 2>&1 || return 1
  GETFF_JSON_FILE="$file" GETFF_JSON_JS="$js" node -e '
    const fs = require("fs");
    const f = process.env.GETFF_JSON_FILE, tmp = f + ".tmp", keep = process.env.GETFF_JSON_KEEP;
    const fail = () => {
      try { fs.unlinkSync(tmp); } catch (_) { /* no tmp was written */ }
      process.exit(1);
    };
    try {
      const before = fs.existsSync(f) ? fs.readFileSync(f, "utf8") : "{}";
      const o = JSON.parse(before);
      // Only a JSON object is a settings/.mcp.json: `[]`, a string or a number would be written back
      // unchanged while the caller printed «✓ registered» (cold review, 2026-09-28).
      if (o === null || typeof o !== "object" || Array.isArray(o)) process.exit(1);
      const out = new Function("o", "args", process.env.GETFF_JSON_JS)(o, process.argv.slice(1));
      if (out === undefined) process.exit(3);
      const put = (text) => { fs.writeFileSync(tmp, text); fs.renameSync(tmp, f); };
      // GETFF_JSON_KEEP names prove-rules.mjs: its keepLayout writes only the parts that changed (a project'"'"'s file).
      if (keep) import(require("url").pathToFileURL(keep).href).then((m) => put(m.keepLayout(before, out))).catch(fail);
      else put(JSON.stringify(out, null, 2) + "\n");
    } catch (e) {
      fail();
    }' "$@" 2>/dev/null
}

# json_edit_node_why FILE — the reason a json_edit_node write did not happen, for a NOT-wired line.
json_edit_node_why() {
  if ! command -v node >/dev/null 2>&1; then
    echo "neither jq nor node is on PATH, and getff edits JSON only through one of them"
  else
    echo "${1#"${PROJECT_ROOT:-}"/} is not a valid JSON object or could not be written, so it was left as it was"
  fi
}

# ── Project MCP servers (05-mcp, the python lane) — ONE writer for both lanes ────────────────
# getff's own .mcp.json runs context7 and deepwiki as http remotes (.mcp.json at the repo root), so a
# consumer gets the same form: nothing is executed locally and there is no client-side version to
# pin (one-button P3 F2; the former `npx -y @upstash/context7-mcp@latest` stdio entry had no recorded
# reason). deepwiki goes into the project only when it is NOT configured machine-wide (operator,
# one-button log entry 18: «deepwiki в проект если нет глобально»); under --global the user-scope
# manifest row (companions.manifest, kind=mcp) installs it instead.
GETFF_MCP_CONTEXT7_URL="https://mcp.context7.com/mcp"
GETFF_MCP_DEEPWIKI_URL="https://mcp.deepwiki.com/mcp"

# getff_deepwiki_machine_wide — 0 when deepwiki is configured at USER scope on this machine.
# `claude mcp list` has no --scope option (Claude Code 2.1.270: «unknown option '--scope'»), so the
# probe is `claude mcp get`, whose output names the scope. GETFF_DEEPWIKI_MACHINE_WIDE=1|0 overrides
# the probe (deterministic install baselines; a machine without the claude CLI reads «not found»).
getff_deepwiki_machine_wide() {
  case "${GETFF_DEEPWIKI_MACHINE_WIDE:-}" in
    1) return 0 ;;
    0) return 1 ;;
  esac
  command -v claude >/dev/null 2>&1 || return 1
  local _out
  _out=$(claude mcp get deepwiki 2>/dev/null || true)
  case "$_out" in
    *"Scope: User"*) return 0 ;;
  esac
  return 1
}

# _getff_mcp_entry FILE KEY URL — what FILE's .mcpServers.KEY is, as one word:
#   absent — no entry (or no file, or a file jq/node cannot read: the write then reports the failure);
#   ours   — exactly getff's http entry {type:"http", url: URL};
#   former — getff's earlier stdio form of context7 (`npx -y @upstash/context7-mcp@latest`): getff's
#            own write, so it is moved to the http form, --force or not;
#   theirs — anything else: the project's own entry.
_getff_mcp_entry() {
  local file="$1" key="$2" url="$3"
  [ -f "$file" ] || { echo absent; return 0; }
  if command -v jq >/dev/null 2>&1; then
    # shellcheck disable=SC2016  # jq program, not shell expansions
    jq -r --arg k "$key" --arg u "$url" '
      (.mcpServers // {})[$k] as $e
      | if $e == null then "absent"
        elif $e == {type: "http", url: $u} then "ours"
        elif $k == "context7" and $e == {command: "npx", args: ["-y", "@upstash/context7-mcp@latest"]} then "former"
        else "theirs" end' "$file" 2>/dev/null || echo absent
  elif command -v node >/dev/null 2>&1; then
    # shellcheck disable=SC2016  # JavaScript, not shell expansions
    GETFF_F="$file" GETFF_K="$key" GETFF_U="$url" node -e '
      const e = ((JSON.parse(require("fs").readFileSync(process.env.GETFF_F, "utf8")) || {}).mcpServers || {})[process.env.GETFF_K];
      const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
      console.log(e == null ? "absent"
        : same(e, { type: "http", url: process.env.GETFF_U }) ? "ours"
        : process.env.GETFF_K === "context7" && same(e, { command: "npx", args: ["-y", "@upstash/context7-mcp@latest"] }) ? "former"
        : "theirs");' 2>/dev/null || echo absent
  else
    echo absent
  fi
}

# add_getff_mcp_servers FILE — additive merge of getff's project MCP servers into FILE:
#   context7 — unless FILE already has a context7 entry;
#   deepwiki — only when it is absent machine-wide and --global is not set, and never over an entry.
# The project's own entry always wins, --force or not (one-button fork 1 = A, operator log entry 28):
# it is kept and reported (note_kept_value), never replaced. The one exception is getff's own
# earlier stdio context7 entry, which getff moves to the http form.
# jq when present, else node (json_edit_node); a failed write is a NOT-wired line, never a silent skip.
add_getff_mcp_servers() {
  local file="$1" want_c7=1 want_dw=1 _state
  _state=$(_getff_mcp_entry "$file" context7 "$GETFF_MCP_CONTEXT7_URL")
  case "$_state" in
    ours) want_c7=0; echo "  ⊝ context7 already in ${file##*/} (http) — nothing to change" ;;
    theirs)
      want_c7=0
      echo "  ⊝ context7 already in ${file##*/} as the project's own entry — kept as it is"
      note_kept_value "${file##*/}: context7 — the project's own entry kept (getff's: http $GETFF_MCP_CONTEXT7_URL)" ;;
    former) echo "  · context7 in ${file##*/} is getff's earlier local form (npx @latest) — moved to http" ;;
  esac
  if [ "${GETFF_GLOBAL:-}" = "1" ]; then
    want_dw=0
  elif getff_deepwiki_machine_wide; then
    want_dw=0
    echo "  ⊝ deepwiki is configured machine-wide (user scope) — not added to ${file##*/}"
  else
    _state=$(_getff_mcp_entry "$file" deepwiki "$GETFF_MCP_DEEPWIKI_URL")
    case "$_state" in
      ours) want_dw=0; echo "  ⊝ deepwiki already in ${file##*/} (http) — nothing to change" ;;
      theirs)
        want_dw=0
        echo "  ⊝ deepwiki already in ${file##*/} as the project's own entry — kept as it is"
        note_kept_value "${file##*/}: deepwiki — the project's own entry kept (getff's: http $GETFF_MCP_DEEPWIKI_URL)" ;;
    esac
  fi
  [ "$want_c7" = 0 ] && [ "$want_dw" = 0 ] && return 0
  if [ -n "${DRY_RUN:-}" ]; then
    [ "$want_c7" = 1 ] && echo "  [dry-run] would: add context7 (http) to ${file##*/}"
    [ "$want_dw" = 1 ] && echo "  [dry-run] would: add deepwiki (http) to ${file##*/}"
    return 0
  fi
  local _names=""
  [ "$want_c7" = 1 ] && _names="context7"
  [ "$want_dw" = 1 ] && _names="${_names:+$_names + }deepwiki"
  if command -v jq >/dev/null 2>&1; then
    local _src="$file" _tmp="$file.tmp"
    [ -f "$file" ] || _src=/dev/null
    # ledger A1-9 (the A1-8 class): an unconditional ✓ over a failed rewrite is the defect —
    # report honestly and leave no half-written .tmp behind.
    if { [ "$_src" = /dev/null ] && echo '{}' || cat "$_src"; } \
        | jq --arg c7 "$GETFF_MCP_CONTEXT7_URL" --arg dw "$GETFF_MCP_DEEPWIKI_URL" \
             --argjson wc "$want_c7" --argjson wd "$want_dw" '
          .mcpServers = (.mcpServers // {})
          | if $wc == 1 then .mcpServers.context7 = {type: "http", url: $c7} else . end
          | if $wd == 1 then .mcpServers.deepwiki = {type: "http", url: $dw} else . end' \
        > "$_tmp" && jq -e . "$_tmp" >/dev/null 2>&1 && mv "$_tmp" "$file"; then
      echo "  ✓ ${file##*/}: $_names (http)"
    else
      rm -f "$_tmp" 2>/dev/null || true
      echo "  ⚠ ${file##*/}: $_names NOT added — the jq rewrite failed, file left unchanged" >&2
      note_not_wired "$_names MCP server(s) in ${file#"${PROJECT_ROOT:-}"/} — the jq rewrite failed"
    fi
  elif GETFF_WC="$want_c7" GETFF_WD="$want_dw" json_edit_node "$file" '
      o.mcpServers = o.mcpServers || {};
      if (process.env.GETFF_WC === "1") o.mcpServers.context7 = { type: "http", url: "'"$GETFF_MCP_CONTEXT7_URL"'" };
      if (process.env.GETFF_WD === "1") o.mcpServers.deepwiki = { type: "http", url: "'"$GETFF_MCP_DEEPWIKI_URL"'" };
      return o;'; then
    echo "  ✓ ${file##*/}: $_names (http, through node: jq is not on PATH)"
  else
    echo "  ⚠ ${file##*/}: $_names NOT added — $(json_edit_node_why "$file")"
    note_not_wired "$_names MCP server(s) in ${file#"${PROJECT_ROOT:-}"/} — $(json_edit_node_why "$file")"
  fi
  return 0
}

# register_cc_hook SETTINGS EVENT CMD MARKER [MATCHER] (GH #934)
# Idempotently register a Claude Code hook in .claude/settings.json under EVENT
# (Stop / UserPromptSubmit / PostToolUse / …), NON-DESTRUCTIVELY: appends to any
# existing hooks on that event (never clobbers a consumer-authored hook), and no-ops
# when MARKER is already present (re-run adds nothing). Creates a minimal settings.json
# if absent. SSOT for the settings hooks-merge so install (setup.d) + refresh (do_refresh)
# share one implementation (dual-implementation-discipline §7). The merge is JSON-safe (the
# shipped commands carry embedded quotes for $CLAUDE_PROJECT_DIR): jq, or node through
# json_edit_node when jq is absent; with neither, the hook is a NOT-wired line with that reason —
# never a silent skip, and never a manual step.
#
# Optional 5th arg MATCHER: for tool-scoped events (PreToolUse / PostToolUse) pass the
# tool-name matcher (e.g. "AskUserQuestion", "Edit|Write") so the entry gets a `matcher`
# field — parity with the framework's own settings.json shape. When MATCHER is empty
# (Stop / UserPromptSubmit — no tool scope) the entry is written matcher-less, byte-for-byte
# as before (the #1003 Stop path is unchanged).
register_cc_hook() {
  local settings="$1" event="$2" cmd="$3" marker="$4" matcher="${5:-}" rc=0
  if ! command -v jq >/dev/null 2>&1; then
    # No jq: the same append through node (json_edit_node), with the same per-event idempotence.
    # shellcheck disable=SC2016  # JavaScript, not shell expansions
    json_edit_node "$settings" '
      const [e, c, m, marker] = args;
      o.hooks = o.hooks || {};
      const list = o.hooks[e] || [];
      // A null group or a handler with no string command (a prompt hook) is never a match.
      if (list.some(g => g && Array.isArray(g.hooks) && g.hooks.some(h =>
        h && typeof h.command === "string" && new RegExp(marker).test(h.command)))) return;
      o.hooks[e] = list.concat([m ? { matcher: m, hooks: [{ type: "command", command: c }] }
                                  : { hooks: [{ type: "command", command: c }] }]);
      return o;' "$event" "$cmd" "$matcher" "$marker" || rc=$?
    case "$rc" in
      0) echo "  ✓ $marker registered as a $event hook in .claude/settings.json (through node: jq is not on PATH)" ;;
      3) echo "  ⊝ $marker already registered on $event in .claude/settings.json" ;;
      *) echo "  ⚠ $marker NOT registered on $event — $(json_edit_node_why "$settings")"
         note_not_wired "Claude Code hook $marker on $event in .claude/settings.json — $(json_edit_node_why "$settings")" ;;
    esac
    return 0
  fi
  # Build the single hook-group object once (with or without a matcher field) so the
  # create + append paths share one shape (no drift between the two branches).
  local group_filter
  if [ -n "$matcher" ]; then
    group_filter='{matcher:$m, hooks:[{"type":"command","command":$c}]}'
  else
    group_filter='{"hooks":[{"type":"command","command":$c}]}'
  fi
  if [ ! -f "$settings" ]; then
    # ledger A1-9b (sibling of A1-9 below, same "✓ as a success claim" family): this used to be
    # `jq -n … > "$settings"` followed by an UNCONDITIONAL ✓. Because the redirect creates the
    # file BEFORE jq runs, a failing jq (absent filter support, OOM, a read-only tree) left a
    # ZERO-BYTE .claude/settings.json in the consumer tree — which Claude Code rejects outright
    # and which every later `jq -e … "$settings"` in the same install then fails to parse.
    # Unlike the append path this is a SIMPLE command, so under install.sh's `set -euo pipefail`
    # it aborted the whole install message-lessly right after the empty file appeared; in any
    # set -e-exempt context it printed the ✓ over the empty file instead. Write to a tmp, ✓ only
    # after the mv, drop the tmp and warn on failure, and never leave a half-created settings.json.
    if jq -n --arg e "$event" --arg c "$cmd" --arg m "$matcher" \
      "{hooks: {(\$e): [$group_filter]}}" > "$settings.tmp" && mv "$settings.tmp" "$settings"; then
      echo "  ✓ .claude/settings.json created with $event hook ($marker)"
    else
      rm -f "$settings.tmp" 2>/dev/null || true
      echo "  ⚠ jq could not create $settings — no settings file written, $marker NOT registered on $event" >&2
    fi
  elif jq -e --arg e "$event" --arg m "$marker" \
      '[(.hooks[$e] // [])[] | objects | .hooks[]? | objects | .command | strings] | any(test($m))' \
      "$settings" >/dev/null 2>&1; then
    # Idempotence is PER-EVENT (not whole-file): the same hook may register on two events
    # (e.g. inject-project-digest on UserPromptSubmit AND SubagentStart) — a whole-file grep
    # would false-match the first event's entry and skip the second. GH #934 batch D.
    # Only string commands are compared: a prompt hook has no `command`, and on one of those the
    # old `.hooks[].command | test` threw, read as «absent», and appended a duplicate per run.
    echo "  ⊝ $marker already registered on $event in .claude/settings.json"
  else
    # ledger A1-9 (the A1-8 class, fixed for merge_fenced in #1632): the unconditional ✓ below used
    # to print even when jq or the redirect failed — `&&` skipped the mv, the consumer's
    # settings.json kept its old content with the hook absent, and settings.json.tmp was left in
    # their tree. Every caller of register_cc_hook shipped that lie.
    if jq --arg e "$event" --arg c "$cmd" --arg m "$matcher" \
      ".hooks[\$e] = ((.hooks[\$e] // []) + [$group_filter])" \
      "$settings" > "$settings.tmp" && mv "$settings.tmp" "$settings"; then
      echo "  ✓ $marker registered as a $event hook in .claude/settings.json"
    else
      rm -f "$settings.tmp" 2>/dev/null || true
      echo "  ⚠ jq rewrite of $settings failed — file left unchanged, $marker NOT registered on $event" >&2
    fi
  fi
}

# unregister_cc_hook SETTINGS EVENT MARKER — the inverse of register_cc_hook, for a hook getff MOVES
# to another event. Drops every handler on EVENT whose command runs getff's own script
# `.claude/hooks/<MARKER>.sh` (anchored — a consumer's `my-<MARKER>-v2.sh` is not ours), then a
# group that held such a handler and is left empty, then the EVENT key if it is left empty. Every
# other handler, group (malformed ones included) and event is kept as it was.
# Silent when nothing matches (the common re-install case); absent settings file → no-op.
# Why it exists (2026-09-29): inject-project-digest + inject-output-language moved from
# UserPromptSubmit (fired on EVERY prompt) to SessionStart (once per context). register_cc_hook is
# add-only, so without this a consumer installed before the move kept the per-prompt registration
# next to the new one after a re-install — the injection would have grown, not shrunk.
unregister_cc_hook() {
  local settings="$1" event="$2" marker="$3" rc=0 re
  [ -f "$settings" ] || return 0
  re="\\.claude/hooks/${marker}\\.sh([\"' ]|\$)"
  if ! command -v jq >/dev/null 2>&1; then
    # shellcheck disable=SC2016  # JavaScript, not shell expansions
    json_edit_node "$settings" '
      const [e, src] = args;
      const re = new RegExp(src);
      const list = (o.hooks || {})[e];
      if (!Array.isArray(list)) return;
      const ours = g => Array.isArray(g.hooks) && g.hooks.some(h => re.test(h.command || ""));
      if (!list.some(ours)) return;
      const kept = [];
      for (const g of list) {
        if (!ours(g)) { kept.push(g); continue; }
        const hooks = g.hooks.filter(h => !re.test(h.command || ""));
        if (hooks.length) kept.push(Object.assign({}, g, { hooks }));
      }
      if (kept.length) o.hooks[e] = kept; else delete o.hooks[e];
      return o;' "$event" "$re" || rc=$?
    case "$rc" in
      0) echo "  ✓ $marker removed from $event in .claude/settings.json (through node: jq is not on PATH)" ;;
      3) : ;;
      *) echo "  ⚠ $marker NOT removed from $event — $(json_edit_node_why "$settings")"
         note_not_wired "removal of the stale Claude Code hook $marker on $event in .claude/settings.json — $(json_edit_node_why "$settings")" ;;
    esac
    return 0
  fi
  jq -e --arg e "$event" --arg m "$re" \
    '((.hooks[$e] // []) | map(.hooks[]?.command // "") | any(test($m)))' "$settings" >/dev/null 2>&1 || return 0
  if jq --arg e "$event" --arg m "$re" '
      def ours: (.hooks | type) == "array" and any(.hooks[]; (.command // "") | test($m));
      .hooks[$e] = [ .hooks[$e][]
                     | if ours then (.hooks = [ .hooks[] | select(((.command // "") | test($m)) | not) ]
                                     | select((.hooks | length) > 0))
                       else . end ]
      | if (.hooks[$e] | length) == 0 then del(.hooks[$e]) else . end' \
      "$settings" > "$settings.tmp" && mv "$settings.tmp" "$settings"; then
    echo "  ✓ $marker removed from $event in .claude/settings.json (moved to another event)"
  else
    rm -f "$settings.tmp" 2>/dev/null || true
    echo "  ⚠ jq rewrite of $settings failed — file left unchanged, $marker still registered on $event" >&2
    note_not_wired "removal of the stale Claude Code hook $marker on $event in .claude/settings.json — jq rewrite failed"
  fi
}

# register_imr_hooks SETTINGS — the three registrations of inject-matching-rule (trigger build,
# slice 1): PostToolUse "Edit|Write|MultiEdit|Read" (edit arm + the `on: read` arm), PreToolUse
# "Bash" (the `events:` arm), SessionStart "compact" (the once-cache reset). One function for both
# callers (setup.d/10-skills.sh §1e and the install.sh --refresh arm) so the two cannot drift.
# The PostToolUse matcher WIDENED: register_cc_hook is add-only and idempotent per event, so an
# install from before slice 1 would keep its old matcher and the Read arm would never fire. A group
# of ours whose matcher is one getff itself wrote — "Edit|Write" (2752282c083, 2026-07-13) or
# "Edit|Write|MultiEdit" — is widened IN PLACE, so every other field of it stays (a `timeout` the
# consumer set, say); when a consumer handler shares that group, it keeps the old matcher and ours
# moves to a group of its own. Any other matcher (a catch-all, one naming Read, one the consumer
# narrowed) is the consumer's choice and is left as it is. Both back-ends: jq, else node.
register_imr_hooks() {
  local settings="$1" rc=0 new="Edit|Write|MultiEdit|Read"
  # shellcheck disable=SC2016  # $CLAUDE_PROJECT_DIR is expanded by Claude Code, not here
  local cmd='bash "$CLAUDE_PROJECT_DIR/.claude/hooks/inject-matching-rule.sh"'
  local re="\\.claude/hooks/inject-matching-rule\\.sh([\"' ]|\$)"
  # A group or handler of an odd shape (null, a non-string command, a prompt handler with none)
  # is never ours and never crashes the check; both back-ends read it the same way.
  if [ -f "$settings" ] && command -v jq >/dev/null 2>&1; then
    if jq -e --arg re "$re" '
        def ours: type == "object" and (.command | type) == "string" and (.command | test($re));
        any((.hooks.PostToolUse // [])[] | objects;
            (.matcher == "Edit|Write" or .matcher == "Edit|Write|MultiEdit")
            and (.hooks | type) == "array" and any(.hooks[]; ours))' \
        "$settings" >/dev/null 2>&1; then
      if jq --arg re "$re" --arg new "$new" '
          def ours: type == "object" and (.command | type) == "string" and (.command | test($re));
          .hooks.PostToolUse = [ .hooks.PostToolUse[]
            | if type == "object" and (.matcher == "Edit|Write" or .matcher == "Edit|Write|MultiEdit")
                 and (.hooks | type) == "array" and any(.hooks[]; ours)
              then if all(.hooks[]; ours) then .matcher = $new
                   else (.hooks |= map(select(ours | not))),
                        (. + {matcher: $new, hooks: [.hooks[] | select(ours)]})
                   end
              else . end ]' "$settings" > "$settings.tmp" && mv "$settings.tmp" "$settings"; then
        echo "  ✓ inject-matching-rule PostToolUse matcher widened to $new in .claude/settings.json"
      else
        rm -f "$settings.tmp" 2>/dev/null || true
        echo "  ⚠ jq rewrite of $settings failed — the inject-matching-rule Read arm NOT wired" >&2
        note_not_wired "the Read arm of inject-matching-rule (PostToolUse matcher $new) in .claude/settings.json — jq rewrite failed"
      fi
    fi
  elif [ -f "$settings" ]; then
    # shellcheck disable=SC2016  # JavaScript, not shell expansions
    json_edit_node "$settings" '
      const [src, nm] = args;
      const re = new RegExp(src);
      const list = (o.hooks || {}).PostToolUse;
      if (!Array.isArray(list)) return;
      const ours = h => !!h && typeof h.command === "string" && re.test(h.command);
      const legacy = g => !!g && (g.matcher === "Edit|Write" || g.matcher === "Edit|Write|MultiEdit")
        && Array.isArray(g.hooks) && g.hooks.some(ours);
      if (!list.some(legacy)) return;
      o.hooks.PostToolUse = list.flatMap(g => !legacy(g) ? [g]
        : g.hooks.every(ours) ? [Object.assign({}, g, { matcher: nm })]
        : [Object.assign({}, g, { hooks: g.hooks.filter(h => !ours(h)) }),
           Object.assign({}, g, { matcher: nm, hooks: g.hooks.filter(ours) })]);
      return o;' "$re" "$new" || rc=$?
    case "$rc" in
      0) echo "  ✓ inject-matching-rule PostToolUse matcher widened to $new in .claude/settings.json (through node: jq is not on PATH)" ;;
      # 1 = no node, or a file that is not a JSON object: register_cc_hook, next, reports that
      # same cause once, as the jq arm leaves it to.
      *) : ;;
    esac
  fi
  register_cc_hook "$settings" "PostToolUse" "$cmd" "inject-matching-rule" "$new"
  register_cc_hook "$settings" "PreToolUse" "$cmd" "inject-matching-rule" "Bash"
  register_cc_hook "$settings" "SessionStart" "$cmd" "inject-matching-rule" "compact"
}

# rule_globs_boundary <file> — RULE_GLOBS.boundary of an ESLint flat config, read the way getff's
# own-config wirer reads it (wireOwnConfig, packages/core/install/wire-eslint-r2.ts), for a caller
# that must say what that wirer would do without running it. First line: `none` when the file
# declares no top-level RULE_GLOBS; `no-array` when it declares one whose value is not an object
# literal with a `boundary: [` array of its own (the wirer refuses R2 there); `array` otherwise,
# followed by the array's string elements, one per line. Elements, not text: a glob in a comment, in
# another key or in a nested object is none of them. A tokenizer, not a parser — a regex literal
# holding a quote or `//` can throw it off. Exit 1 (nothing printed) when <file> is no file.
rule_globs_boundary() {
  [ -f "$1" ] || return 1
  awk -v sq="'" '
    function tok(type, val) { nt++; tt[nt] = type; tv[nt] = val }
    function opens(k) { return tt[k] == "p" && (tv[k] == "{" || tv[k] == "[" || tv[k] == "(") }
    function closes(k) { return tt[k] == "p" && (tv[k] == "}" || tv[k] == "]" || tv[k] == ")") }
    { src = src $0 "\n" }
    END {
      n = length(src); i = 1; nt = 0
      while (i <= n) {
        c = substr(src, i, 1)
        if (c == " " || c == "\t" || c == "\n" || c == "\r") { i++; continue }
        if (c == "/" && substr(src, i + 1, 1) == "/") {
          j = index(substr(src, i), "\n"); i = (j ? i + j : n + 1); continue
        }
        if (c == "/" && substr(src, i + 1, 1) == "*") {
          j = index(substr(src, i + 2), "*/"); i = (j ? i + j + 3 : n + 1); continue
        }
        if (c == sq || c == "\"" || c == "`") {
          # A template literal with a ${…} substitution is no string element for the wirer either.
          q = c; v = ""; plain = 1; i++
          while (i <= n) {
            d = substr(src, i, 1)
            if (d == "\\") { v = v substr(src, i + 1, 1); i += 2; continue }
            if (d == q) break
            if (q == "`" && d == "$" && substr(src, i + 1, 1) == "{") plain = 0
            v = v d; i++
          }
          i++; tok(plain ? "str" : "tpl", v); continue
        }
        if (c ~ /[A-Za-z_$]/) {
          v = c; i++
          while (i <= n && substr(src, i, 1) ~ /[A-Za-z0-9_$]/) { v = v substr(src, i, 1); i++ }
          tok("id", v); continue
        }
        tok("p", c); i++
      }
      # The declaration: `const|let|var RULE_GLOBS` outside every bracket, as the wirer takes only
      # a top-level one.
      depth = 0; decl = 0
      for (k = 1; k <= nt; k++) {
        if (depth == 0 && tt[k] == "id" && (tv[k] == "const" || tv[k] == "let" || tv[k] == "var") &&
            tt[k + 1] == "id" && tv[k + 1] == "RULE_GLOBS") { decl = k + 1; break }
        if (opens(k)) depth++; else if (closes(k)) depth--
      }
      if (!decl) { print "none"; exit }
      if (!(tv[decl + 1] == "=" && tt[decl + 2] == "p" && tv[decl + 2] == "{")) { print "no-array"; exit }
      # Its own `boundary:` key (depth 1 of the object literal), and that key holding an array.
      rd = 1; arr = 0
      for (k = decl + 3; k <= nt && rd > 0; k++) {
        if (opens(k)) { rd++; continue }
        if (closes(k)) { rd--; continue }
        if (rd == 1 && tt[k] == "id" && tv[k] == "boundary" && tv[k + 1] == ":") {
          if (tv[k + 2] == "[" && tt[k + 2] == "p") arr = k + 2
          break
        }
      }
      if (!arr) { print "no-array"; exit }
      print "array"
      ad = 1
      for (k = arr + 1; k <= nt && ad > 0; k++) {
        if (opens(k)) { ad++; continue }
        if (closes(k)) { ad--; continue }
        if (ad == 1 && tt[k] == "str") print tv[k]
      }
    }' "$1"
}

# ── merge_fenced marker location ──────────────────────────────────────────────
# _merge_fenced_locate <file> <begin-prefix> <end-marker> — where merge_fenced's section sits.
# A marker counts only as a WHOLE line (a trailing \r or blanks allowed): the begin marker is
# <begin-prefix> followed by ` -->` or ` <attributes> -->`, the end marker is exactly <end-marker>.
# A co-owner's rule that QUOTES a marker inside a sentence is prose, never a fence. The original
# substring match took such a quote for the begin marker and spliced from there, deleting the
# co-owner's text between the quote and the real block (/aif-evolve, measured 2026-09-28).
# Sets MERGE_FENCED_BEGIN_LINE / MERGE_FENCED_END_LINE, and MERGE_FENCED_PROBLEM +
# MERGE_FENCED_HINT when the pair is unusable (no end marker, or more than one begin marker —
# which block is getff's cannot be told, so nothing is guessed). Returns 1 when there is no begin
# marker line at all.
_merge_fenced_locate() {
  local out nb
  MERGE_FENCED_BEGIN_LINE=0; MERGE_FENCED_END_LINE=0; MERGE_FENCED_PROBLEM=""; MERGE_FENCED_HINT=""
  [ -f "$1" ] || return 1
  # A failed scan is «unknown», never «no markers» — that would append a second block.
  if ! out=$(awk -v BEG="$2" -v END_TOK="$3" '
    { sub(/\r$/, ""); sub(/[ \t]+$/, "") }
    index($0, BEG) == 1 && substr($0, length(BEG) + 1) ~ /^ ([^>]* )?-->$/ { nb++; if (!b) b = NR; next }
    b && !e && $0 == END_TOK { e = NR }
    END { print nb + 0, b + 0, e + 0 }' "$1"); then
    MERGE_FENCED_PROBLEM="could not scan for the section markers (awk failed)"
    MERGE_FENCED_HINT="nothing was written"
    return 0
  fi
  read -r nb MERGE_FENCED_BEGIN_LINE MERGE_FENCED_END_LINE <<EOF
$out
EOF
  [ "${nb:-0}" -gt 0 ] || return 1
  if [ "$nb" -gt 1 ]; then
    MERGE_FENCED_PROBLEM="$nb whole-line '$2' markers — which block is getff's cannot be told"
    MERGE_FENCED_HINT="the file is left as it is and getff's section is not updated in it"
  elif [ "$MERGE_FENCED_END_LINE" = 0 ]; then
    MERGE_FENCED_PROBLEM="'$2' present but no matching '$3'"
    MERGE_FENCED_HINT="an unterminated fence would delete everything to EOF, so the file is left as it is and getff's section is not in it"
  fi
  return 0
}

# ── Skill-context co-ownership (AI Factory /aif-evolve store) ─────────────────
# The shipped skill-context overrides (.ai-factory/skill-context/<skill>/SKILL.md) are CO-OWNED
# with AI Factory's /aif-evolve, which writes project rules into exactly that file (see
# install_skill_context). SSOT for the section id and the in-block note, both lanes.
SKILL_CONTEXT_FENCE_SECTION='getff-skill-context'
SKILL_CONTEXT_NOTE_LEAD='> Managed by getff:'
# shellcheck disable=SC2016  # backticks are Markdown code spans in the delivered file, not expansions
SKILL_CONTEXT_FENCE_NOTE="$SKILL_CONTEXT_NOTE_LEAD"' `install.sh --refresh` rewrites only the text between the getff markers. Project rules, including everything `/aif-evolve` adds, belong outside the markers and are never touched.'

# Every revision of each skill-context template getff has shipped, one row per revision:
#   <skill> <file lines> <file sha256> <body lines> <body sha256>
# where the body is the file minus its YAML frontmatter and outer blank lines — what the fenced
# block carries after the note. Rows make getff's own old bytes recognisable: a fence-less copy of
# ANY revision is replaced rather than left beside the new block, and a block still holding a
# shipped body is refreshed without parking a copy. APPEND-ONLY — a template edit adds its new
# row (`_skill_context_revision_row <skill> <file>` prints it);
# tests/install-sh/skill-context-evolve-coownership.test.sh §0 fails until every revision in git
# history and the working tree is listed.
SKILL_CONTEXT_SHIPPED_REVISIONS='
aif-orchestrator-discipline 59 825145afc8dae2a6cca9d3014f5119df5dfeea44547fb7bc56f855f5863536e6 55 bc0159f192e25a613ccc228bd88bccbbf139d62f7a7bae272dc3700cc109c777
aif-orchestrator-discipline 120 aee5830a0e5760545b1dea92d7a35b16ca90bbdb5043b45ea538fdbcc57205da 116 a4bb23e831f64ae675b7d36f88010b90cae50c7ba349011fba3d27e273ffbef7
aif-orchestrator-discipline 123 6fccf9a6157fcf1a338aac779af29d4cba3e9dc3a5f8c88d20c4e2e8ecb99753 119 15530613ee63585bc5b5c242496983f9170bc73f4fc3e5f16ccdd8061c052f2b
aif-orchestrator-discipline 123 7a0a04091d03f039d9f025b8278bac98966e5a9b5ae51a7b636e42e31f9cba57 119 88e16a15ce964ead848ce6ce02bc113a0c8e8946dc8ce34c97ebe8d6192ee21f
aif-review 40 8bd23ebbc6a7ab41a680c5e17895a1df3f8492090354ffe7ab4a83bda2c61f09 36 7660177c2193e1317a5dc0297310d65e7c0e03ccb87f61aeec0e02a7b78d5a73
aif-review 40 6d2d6dba33149923b748ac55138e5e2ba548752b6c23e41628aed850e6082343 36 098ffe62f7297978d85099fe412611bd2efc2f07bb3ab4c719486948e9324aa6
aif-review 42 e32999457cbeb08fbc13bce4e304afaa3075c3503a47b00a7866cb74370ea3e7 38 66b4b8e709b8be5a930a847de01ae616ef6ad247a77f8adfdf91d0de11b3fc1d
aif-review 42 fcf5933063730451f53ada7b865c4774d3808d6c7be9df6633b1fa73091f699a 38 b94c51259d7ce17a8de99d36fbcfa1263ef757799fd69eb7370547e4c8cba3b1
aif-review 52 ac1ff1a71bcf4d1f18f71de5dfdbac4f1db8934ab83eb00ddf167a40aa71a990 48 e27fd3962806dff4a6fcd5069837752b43c28ce883b86920f6147af0858af8ed
aif-rules-check 42 ef8609433e8fbd9ecad4fa332a78eda10c0f2bd6c43dc19ceb168550cebbf75f 38 1f3e7c3022c6f43a62517279a315471a5d171112cce145cdfb160635ec008008
aif-rules-check 42 7d6b6061459f0939e64358447d0905329ddd4c52abd459ee8d9d201653ffb791 38 b9a59089f5cc1ec4bb3d2ce0fd554d7fb694f047f0ca3fb5005f1a405b3e2e5b
aif-rules-check 42 27ad895b2f17b72d95f60e32eadbdc70182f99962cabbd9fd31cfd21f91fd448 38 f7c6deab98cb56e9c164bcdc76bf7c1551622bc8de391c97e94b6842feda2409
aif-review 62 3106251f0e08b06a73313587198bf09b0c31af14ba7d52c08a9d8c193902c5d0 58 765d916798c21ea14443d8f976c8fd8d06cc61bfadd67e8ac95114333bf13a86
aif-review 70 0a6fd2c24253e661a998318e241a379a6609b8f74dffb575715b413aac0dc24f 66 54a39c501bfb963dcc5a677ec2acc35945c1f186058d99590d2aea04ace98786
aif-review 64 83f1dd00c313f3bb801d7e8a683e52f54881324c5fc6e5daee632adf0ed5a754 60 964a659d7a5db0bd98e8d541754fba60e2051fe989ea8c813874f665f63c0279
aif-review 75 00a342144fc9f29d411acc4c500e94fa67fafdd3a920b42ebf969df30a92a2ef 71 c39a2e9821527a3c1dbfdf2836ea4a19202f646dd51a779b7f8f8e457bd9f87f
aif-review 82 74fca6e15adeca5bbf12a7403999301fc998564f590d9f75b36f831975470d89 78 347468409bb70c4acdce4acf125cafccaa8979835b43a2ff7264aa0a2366a6ee
aif-review 92 6de1a9a91552361fdcf432b95f11b650795ede405785fb367013ef8792266811 88 88b095990f8a20ec024be4075f6bb31ff17e19a2b1afeeccc74a1eafe26ba396
aif-review 109 7fad3b43a8c04031815e6d653f028c87da00fafbbb6fbc71b719516df86a07a2 105 13b93f9477adc667594a34ab58150fd7de5dcb2a88209e7400a5ddc315aedc33
aif-review 113 26ace4c284364f9887e07c8ab5ffb55202d803fb9d96985f2d1dbc4d0a967e76 109 b895d2fe72eeb061babe1582337b1c8883d265fcb58ef5396557d3fffdd55133
'

# install_skill_context <src> <dst>
# The ONLY delivery verb for the shipped skill-context overrides, on install AND on --refresh, on
# every lane (setup.d/20-agents.sh, install.sh do_refresh, setup.d/45-python.sh).
#
# WHY NOT copy_safe / refresh_safe: `.ai-factory/skill-context/<skill>/SKILL.md` is AI Factory's
# evolution store — aif-evolve/SKILL.md (AIF 2.11.0, lines 40-45) calls it «the ONLY correct target
# for built-in skill improvements» and its Artifact Ownership section claims the whole directory.
# AIF reads that one file per skill and nothing else: no fenced section it preserves, no sibling
# file, no include. Whole-file delivery therefore lost one side every time (measured 2026-09-28):
# copy_safe skipped an evolved file, so getff's content never arrived; refresh_safe overwrote it,
# so every evolved rule left the file AIF reads. This verb owns ONLY a merge_fenced block
# (section=getff-skill-context); the text outside the markers is /aif-evolve's and is never
# rewritten. Layer 3 (`SKILL.override.md` sibling) and --dry-run behave as in merge_fenced;
# --force is a no-op there too, since a co-owned file has no «whole file» for getff to overwrite.
#
# The block body is the template with its YAML frontmatter dropped (frontmatter is only valid at
# the top of a file, and the file's top belongs to whoever wrote first) and SKILL_CONTEXT_FENCE_NOTE
# prepended, so /aif-evolve reading the file is told where its rules go. A block whose old body is
# a shipped revision is refreshed silently; one somebody edited is parked first, as
# refresh-conflicts/<skill>-SKILL.md.<sha8> (three skills share the basename SKILL.md).
#
# GETFF TEXT WITHOUT MARKERS — only bytes PROVABLY delivered by getff are ever removed:
#   - LEGACY (every consumer installed before this verb): the file starts with a whole shipped
#     revision (SKILL_CONTEXT_SHIPPED_REVISIONS, or the current template), line for line — those
#     lines become the fenced block and the rest of the file is kept;
#   - STRIPPED (a rewrite dropped the HTML-comment markers): the note line followed by a shipped
#     body — those lines go and the fenced block is appended.
# Anything else (evolve edits inside getff's text) cannot be told apart from project rules, so
# nothing is removed: the block is appended and the old text stays, named once in the install
# output. CR line ends are ignored for these comparisons. The irreversible branch is never the
# default (T-Upgrade-A).
install_skill_context() {
  local src="$1" dst="$2"
  local plan body n kl rest h1 skill
  local beg="<!-- getff:begin section=$SKILL_CONTEXT_FENCE_SECTION"
  local end="<!-- getff:end section=$SKILL_CONTEXT_FENCE_SECTION -->"
  # Read by merge_fenced / _merge_fenced_keep_copy (dynamic scope): quiet refresh of a shipped
  # body, and a skill-qualified name for a parked copy.
  local MERGE_FENCED_SHIPPED_BODY=0 MERGE_FENCED_COPY_NAME
  [ -f "$src" ] || return 0
  skill=$(basename "$(dirname "$dst")")
  MERGE_FENCED_COPY_NAME="$skill-$(basename "$dst")"
  plan="${src#"${PKG_ROOT:-}"/}"
  if [ -e "${dst%.md}.override.md" ]; then   # Layer 3 — merge_fenced reports the skip
    merge_fenced "$src" "$dst" "$SKILL_CONTEXT_FENCE_SECTION" "$plan"
    return 0
  fi
  body=$(mktemp) || { echo "  ⚠ $dst: mktemp failed — skill-context not delivered" >&2; return 0; }
  _skill_context_body "$src" > "$body"
  rest="${dst}.getff.tmp"
  if [ -f "$dst" ] && ! _merge_fenced_locate "$dst" "$beg" "$end"; then
    if kl=$(_skill_context_stripped_block "$dst"); then
      if [ "$DRY_RUN" = "--dry-run" ]; then
        echo "  [dry-run] would replace the marker-less getff block in $dst (lines ${kl% *}-${kl#* }) with section=$SKILL_CONTEXT_FENCE_SECTION"
        rm -f "$body"
        return 0
      fi
      if awk -v K="${kl% *}" -v L="${kl#* }" 'NR < K || NR > L' "$dst" > "$rest" && mv "$rest" "$dst"; then
        echo "  · $dst: getff block without its markers (lines ${kl% *}-${kl#* }) replaced by the fenced block; everything else kept"
      else
        rm -f "$rest" 2>/dev/null || true
        echo "  ⚠ $dst: could not remove the marker-less getff block — left unchanged" >&2
        rm -f "$body"
        return 0
      fi
    elif n=$(_skill_context_delivered_lines "$src" "$dst"); then
      if [ "$DRY_RUN" = "--dry-run" ]; then
        echo "  [dry-run] would adopt the pre-fence getff copy in $dst into section=$SKILL_CONTEXT_FENCE_SECTION (lines after $n kept)"
        rm -f "$body"
        return 0
      fi
      # Keep everything after the provable getff prefix (leading blank lines trimmed), then let
      # merge_fenced append the current block — to an empty file when nothing followed.
      if tail -n +"$((n + 1))" "$dst" | awk '/[^ \t\r]/ { p = 1 } p' > "$rest" && mv "$rest" "$dst"; then
        if [ -s "$dst" ]; then
          echo "  · $dst: pre-fence getff copy (first $n lines) moved into the fenced block; the project rules after it kept"
        else
          rm -f "$dst"
        fi
      else
        rm -f "$rest" 2>/dev/null || true
        echo "  ⚠ $dst: could not split the pre-fence getff copy — left unchanged" >&2
        rm -f "$body"
        return 0
      fi
    elif [ "$DRY_RUN" != "--dry-run" ] && h1=$(_skill_context_h1 "$src") && [ -n "$h1" ] \
      && grep -qxF "$h1" <<<"$(tr -d '\r' < "$dst")"; then
      echo "  · $dst: holds an older getff copy that cannot be told apart from project rules — kept as-is; the current version is appended in its own block"
    fi
  elif [ -f "$dst" ] && [ -z "$MERGE_FENCED_PROBLEM" ] && _skill_context_block_is_shipped "$dst"; then
    MERGE_FENCED_SHIPPED_BODY=1
  fi
  merge_fenced "$body" "$dst" "$SKILL_CONTEXT_FENCE_SECTION" "$plan"
  rm -f "$body"
}

# _skill_context_trim — stdin → stdout without leading and trailing blank lines.
_skill_context_trim() {
  awk '/[^ \t]/ { p = 1 } p { buf[++n] = $0 }
       END { while (n > 0 && buf[n] !~ /[^ \t]/) n--; for (i = 1; i <= n; i++) print buf[i] }'
}

# _skill_context_template_body <file> — the template without its leading YAML frontmatter, trimmed.
_skill_context_template_body() {
  awk 'NR == 1 && $0 == "---" { fm = 1; next }
       fm == 1 { if ($0 == "---") fm = 2; next }
       { fm = 2; print }' "$1" | _skill_context_trim
}

# _skill_context_body <src> — stdout: SKILL_CONTEXT_FENCE_NOTE, a blank line, the template body.
_skill_context_body() {
  printf '%s\n\n' "$SKILL_CONTEXT_FENCE_NOTE"
  _skill_context_template_body "$1"
}

# _skill_context_h1 <src> — the template's first H1 line (the legacy-residue name check above).
_skill_context_h1() {
  awk '/^# / { print; exit }' "$1"
}

# _skill_context_revisions <skill> — that skill's SKILL_CONTEXT_SHIPPED_REVISIONS rows.
_skill_context_revisions() {
  printf '%s\n' "$SKILL_CONTEXT_SHIPPED_REVISIONS" | awk -v S="$1" '$1 == S'
}

# _skill_context_revision_row <skill> <file> — the register row for a template revision.
_skill_context_revision_row() {
  local tb sha="" bsha=""
  tb=$(mktemp) || return 1
  _skill_context_template_body "$2" > "$tb"
  if sha=$(_hash256 "$2") && bsha=$(_hash256 "$tb"); then
    echo "$1 $(wc -l < "$2" | tr -d ' ') $sha $(wc -l < "$tb" | tr -d ' ') $bsha"
  fi
  rm -f "$tb"
  [ -n "$bsha" ]
}

# _skill_context_delivered_lines <src> <dst> — echo N and exit 0 IFF the first N lines of the
# fence-less <dst> (CR ignored) are a whole template getff shipped: the current <src>, or any
# registered revision of this skill. When several revisions match — a template that grew by
# appending makes an older revision a strict line-prefix of a newer one (aif-review 2026-11:
# 42-line 478b1a62 prefixed the 62/64-line revisions, so the first-match split stranded their
# tail lines as fake project rules) — the LONGEST provable prefix wins: every match is
# hash-pinned to a registered shipped revision, so a longer match never absorbs consumer bytes.
# Exit 1 = not provable.
_skill_context_delivered_lines() {
  local src="$1" dst="$2" lf probe total n _skill lines sha _bl _bh h best=0
  lf=$(mktemp) || return 1
  probe=$(mktemp) || { rm -f "$lf"; return 1; }
  tr -d '\r' < "$dst" > "$lf"
  total=$(wc -l < "$lf" | tr -d ' ')
  n=$(wc -l < "$src" | tr -d ' ')
  if [ "$n" -gt 0 ] && [ "$n" -le "$total" ] && head -n "$n" "$lf" | cmp -s - "$src"; then
    best=$n
  fi
  while read -r _skill lines sha _bl _bh; do
    if [ -z "$sha" ] || [ "$lines" -le "$best" ] || [ "$lines" -gt "$total" ]; then continue; fi
    head -n "$lines" "$lf" > "$probe"
    if h=$(_hash256 "$probe") && [ "$h" = "$sha" ]; then
      best=$lines
    fi
  done <<EOF
$(_skill_context_revisions "$(basename "$(dirname "$dst")")")
EOF
  rm -f "$lf" "$probe"
  if [ "$best" -gt 0 ]; then echo "$best"; return 0; fi
  return 1
}

# _skill_context_stripped_block <dst> — echo "K L" and exit 0 IFF the fence-less <dst> holds a
# getff block whose markers were removed: SKILL_CONTEXT_NOTE_LEAD at line K, then (after blank
# lines) a registered body of this skill ending at line L. Longest registered body wins, for the
# same reason as _skill_context_delivered_lines: an older revision's body is a line-prefix of a
# newer one when the template grew by appending, and the first match would strand the tail. CR
# ignored.
_skill_context_stripped_block() {
  local dst="$1" lf probe k start _skill _l _h bl bh h end=0 endbl=0
  lf=$(mktemp) || return 1
  probe=$(mktemp) || { rm -f "$lf"; return 1; }
  tr -d '\r' < "$dst" > "$lf"
  k=$(awk -v P="$SKILL_CONTEXT_NOTE_LEAD" 'index($0, P) == 1 { print NR; exit }' "$lf")
  start=""
  [ -n "$k" ] && start=$(awk -v K="$k" 'NR > K && /[^ \t]/ { print NR; exit }' "$lf")
  if [ -n "$start" ]; then
    while read -r _skill _l _h bl bh; do
      [ -n "$bh" ] || continue
      [ "$bl" -le "$endbl" ] && continue
      sed -n "${start},$((start + bl - 1))p" "$lf" > "$probe"
      if h=$(_hash256 "$probe") && [ "$h" = "$bh" ]; then
        end=$((start + bl - 1)); endbl=$bl
      fi
    done <<EOF
$(_skill_context_revisions "$(basename "$(dirname "$dst")")")
EOF
  fi
  rm -f "$lf" "$probe"
  if [ "$end" -gt 0 ]; then echo "$k $end"; return 0; fi
  return 1
}

# _skill_context_block_is_shipped <dst> — exit 0 IFF the fenced block _merge_fenced_locate just
# found holds, after the note, a registered body of this skill (so replacing it loses nothing).
_skill_context_block_is_shipped() {
  local dst="$1" probe h
  probe=$(mktemp) || return 1
  awk -v B="$MERGE_FENCED_BEGIN_LINE" -v E="$MERGE_FENCED_END_LINE" 'NR > B && NR < E' "$dst" \
    | tr -d '\r' | _skill_context_trim \
    | awk -v P="$SKILL_CONTEXT_NOTE_LEAD" 'NR == 1 && index($0, P) == 1 { next } { print }' \
    | _skill_context_trim > "$probe"
  h=$(_hash256 "$probe"); rm -f "$probe"
  [ -n "$h" ] && _skill_context_revisions "$(basename "$(dirname "$dst")")" \
    | awk -v H="$h" '$5 == H { f = 1 } END { exit !f }'
}

# getff_bytes_intact <abs-dst> — the content twin of getff_delivered: exit 0 IFF <abs-dst> still
# holds the bytes getff left in it: this run staged it (the delivery itself, or a later write of
# getff's own — see below), or its sha256 equals the refresh-baseline entry an earlier install
# recorded. A getff_delivered file the consumer edited since fails it — those bytes are theirs now —
# and so does an unknown one (no entry, no jq, no sha256 tool): the safe side. The manifest hashes
# only what a run staged, so a later install that writes into an intact getff file (60-ci's
# boundary globs, a synth-wire or R2 write on getff's branch) stages it again with
# refresh_baseline_stage; otherwise its own write reads as the consumer's edit on the next check.
getff_bytes_intact() {
  local dst="$1" p cur
  for p in ${REFRESH_BASELINE_STAGED[@]+"${REFRESH_BASELINE_STAGED[@]}"} \
    ${REFRESH_BASELINE_STAGED_WEAK[@]+"${REFRESH_BASELINE_STAGED_WEAK[@]}"}; do
    [ "$p" = "$dst" ] && return 0
  done
  [ -f "$dst" ] || return 1
  _refresh_baseline_lookup "$dst"
  [ -n "$REFRESH_BASELINE_ENTRY" ] || return 1
  cur=$(_hash256 "$dst") || return 1
  [ "$cur" = "$REFRESH_BASELINE_ENTRY" ]
}

# getff_dep_names — the bare name of every package getff's own install may add to package.json,
# whatever the stack: one per line, sorted, unique. A check that reads the project's dependencies
# skips these (the vendor-MCP lookup): getff's own tools are a fixed set, so their MCP servers are
# decided once in getff, not looked up per project (P6 run 3, N7; operator decision 2026-09-30).
# The set's one home stays the five arrays of setup.d/70-deps.sh, which tests read by that path;
# bash itself evaluates their definitions here, so a line break or a pin inside an array is read
# exactly as the install reads it.
getff_dep_names() {
  local f; f="$(dirname "${BASH_SOURCE[0]}")/70-deps.sh"
  (
    eval "$(awk '/^(CORE_DEVDEPS|REACT_DEVDEPS|REACT_SPA_DEVDEPS|REACT_NATIVE_DEVDEPS|CORE_RUNTIME_DEPS)=\(/{f=1}
      f{print} f && /\)[[:space:]]*$/{f=0}' "$f" 2>/dev/null)" 2>/dev/null
    for s in ${CORE_DEVDEPS[@]+"${CORE_DEVDEPS[@]}"} ${REACT_DEVDEPS[@]+"${REACT_DEVDEPS[@]}"} \
      ${REACT_SPA_DEVDEPS[@]+"${REACT_SPA_DEVDEPS[@]}"} ${REACT_NATIVE_DEVDEPS[@]+"${REACT_NATIVE_DEVDEPS[@]}"} \
      ${CORE_RUNTIME_DEPS[@]+"${CORE_RUNTIME_DEPS[@]}"}; do
      printf '%s\n' "$s"
    done | sed -e '/^@/s/^\(@[^@]*\)@.*/\1/' -e '/^[^@]/s/@.*//' | sort -u
  )
  return 0
}

# Pure portable definitions belong to the library contract too. Initialize the
# hook source and expose every helper before the library-only early return.
GETFF_HOOK_SOURCE="${PKG_ROOT:-.}/.claude/hooks"
[ ! -d "${PKG_ROOT:-.}/.agents/hooks" ] || GETFF_HOOK_SOURCE="${PKG_ROOT:-.}/.agents/hooks"

source "${BASH_SOURCE[0]%/*}/portable-bindings.sh"

# ── O1 fix: INSTALL_SH_LIB_ONLY guard is LAST (after all helpers are defined) ──
# When sourced directly with INSTALL_SH_LIB_ONLY=1, expose all helpers and stop here.
# When sourced by install.sh, this guard fires and returns from the `source setup.d/lib.sh`
# call in install.sh — install.sh then checks its own guard (which also returns 0).
if [ "${INSTALL_SH_LIB_ONLY:-}" = "1" ]; then
  return 0 2>/dev/null || true
fi
