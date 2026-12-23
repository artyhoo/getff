/**
 * pre-push.ts — TS-core pre-push orchestrator (Wave 10.1 / 10.2).
 *
 * Invoked by the 10-line `.husky/pre-push` dispatcher via
 * `node --import tsx/esm packages/core/hooks/pre-push.ts`. Replaces the bash
 * body of the former 476-line hook. Every "pure delegation" section (§3.1
 * OWN-BUILD classification) runs through the single tested `runCheck()` helper
 * (utils/run-check.ts), which is the Aider-derived abstraction adopted in
 * research patch §4.8.X.1 — turning previously un-unit-tested `execSync`
 * shell-outs into thin, individually-tested call sites (closes C3 for the
 * delegation sections).
 *
 * Both trailer checks are now TS-native: §7 Prior-art → `checks/prior-art.ts`
 * (Wave 10.2), §1.7 discipline trailer → `checks/s17.ts` (Wave 10.3), both over
 * `utils/git.ts`. The former bash shim (`legacy-trailer-checks.sh`) is deleted;
 * no bash trailer logic remains.
 *
 * Behaviour parity with the former bash hook is byte-faithful for the delegation
 * sections; documented deviations:
 *   - actionlint is invoked with an explicit, fs-resolved `.github/workflows/*.yml`
 *     list (vs shell glob) — equivalent set, and empty-dir is skipped rather than
 *     passing a literal unmatched glob.
 *   - section output is captured and re-emitted after each check rather than
 *     streamed live (acceptable for sub-second checks).
 */
import {
  existsSync,
  readdirSync,
  readFileSync,
  realpathSync,
  statSync,
} from 'node:fs';
import { resolve, dirname } from 'node:path';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
// NOTE: this file is the entry of pre-push.bundle.mjs (scripts/build-runtime-bundles.mjs), the
// single prebuilt hook file a consumer receives (copied by setup.d/50-hooks.sh; --refresh: install.sh).
// The bundle inlines every import and must stay free of third-party code (`thirdParty: false`),
// because a consumer has no getff dependency installed and a missing package crashes the
// hook with ERR_MODULE_NOT_FOUND *before any gate runs* (#735/#636). `picomatch` used to be
// imported here for the arch-v2 S-E P2b local-shadow section; that section was removed
// (its premise was disproven — see the removal commit), and with it the only reason this
// hook referenced picomatch. Keep it that way: a new dependency here breaks the bundle
// build, and a gate whose module must stay OFF the bundle goes behind a lazy
// `await import()` + `die()`, the shape guard-liveness uses below and honours via
// the bundle's `external` list. Since trigger build S3 that list is ONE module long:
// cmd-script-liveness ships to consumers (owner `both`), so it is statically
// imported and INLINED into the bundle like every other consumer-visible check.
import {
  DEFAULT_TIMEOUT_MS,
  runCheck,
  type CheckResult,
} from './utils/run-check.ts';
import {
  runPriorArtCheck,
  loadSsotIds,
  loadSsotRowTitles,
  loadSsotRowMoves,
} from './checks/prior-art.ts';
import { runCmdScriptLivenessGate } from './checks/cmd-script-liveness.ts';
import { runS17Check } from './checks/s17.ts';
import { runDocsCardCheck } from './checks/docs-card.ts';
import { ensureOwnHooks } from './checks/hooks-path.ts';
import {
  checkUnpinnedToolInstalls,
  isShellScriptPopulationFile,
} from './checks/unpinned-tool-install.ts';
// NOTE: checks/guard-liveness.ts is intentionally NOT imported statically — see
// guardLivenessSection. Its import chain (eslint → @typescript-eslint/parser →
// core+preset plugins → @typescript-eslint/utils) only resolves after a
// root-level workspace install, and this orchestrator must stay loadable in
// ESLint-stack-free topologies (CI principles job installs packages/core only).
import {
  getCommits,
  getChangedFiles,
  upstreamExists,
  resolveDefaultBase,
  realGit,
  parsePushRefs,
  commitsNotOnRemotes,
  Z40,
} from './utils/git.ts';

const HERE = dirname(fileURLToPath(import.meta.url));
// packages/core/hooks → repo root
const REPO_ROOT = resolve(HERE, '../../..');
const CORE = resolve(REPO_ROOT, 'packages/core');

/**
 * Worktree-discovery vars git exports to THIS hook must not leak into the hook's
 * children. Measured 2026-10-07 (#2081): under a real pre-push from a linked worktree a
 * child inheriting GIT_DIR re-targets every fixture git call there — `git init --bare`
 * in a suite RE-INITIALIZED the shared repo config with core.bare=true on every push,
 * and the rule-index gate's probes misread the corrupted listings as a dead glob.
 * Deliberately narrow: GIT_OBJECT_DIRECTORY / GIT_ALTERNATE_OBJECT_DIRECTORIES /
 * GIT_QUARANTINE_PATH stay exported — arms reading the pushed (quarantined) objects need
 * them, and the suites audit the working tree, losing nothing.
 */
const HOOK_LEAKED_DISCOVERY_VARS = [
  'GIT_DIR',
  'GIT_WORK_TREE',
  'GIT_INDEX_FILE',
  'GIT_COMMON_DIR',
  'GIT_PREFIX',
  'GIT_IMPLICIT_WORK_TREE',
  'GIT_INTERNAL_SUPER_PREFIX',
] as const;

// GIT_ENV_SCRUB — file-scope marker read by principle 46: this hook is not loaded
// by vitest, and every child it spawns hands out process.env minus the table above —
// via run() (the default path) or via runCoreSuite()'s PREPUSH_HEAVY_RUNNER dispatch
// (D2081-S01: a direct runCheck() call that used to pass the RAW environment, so a
// runner child's fixture git re-targeted the invoking worktree exactly like any
// other unscrubbed child would).
const scrubbedHookEnv = (): NodeJS.ProcessEnv => {
  const env = { ...process.env };
  for (const key of HOOK_LEAKED_DISCOVERY_VARS) delete env[key];
  return env;
};

const run = (cmd: string, args: readonly string[] = []): CheckResult =>
  runCheck(cmd, args, { cwd: REPO_ROOT, env: scrubbedHookEnv() });

/**
 * The empty-tree object SHA — a tree-ish that exists in every repo. Used as the
 * diff base for a root push (a brand-new branch whose oldest new commit has no
 * parent) so `git diff <EMPTY_TREE>..HEAD` enumerates every file.
 */
const EMPTY_TREE = '4b825dc642cb6eb9a060e54bf8d69288fbee4904';

/** Read git's pre-push stdin (the ref lines), or '' when none is piped. */
function readPushStdin(): string {
  // Only read when fd 0 is NOT a tty — git pipes the ref lines on a push and
  // closes the pipe (EOF), but an interactive `node pre-push.ts` would block on
  // a tty read. Defensive: any read error degrades to "no stdin".
  if (process.stdin.isTTY) return '';
  try {
    return readFileSync(0, 'utf8');
  } catch {
    return '';
  }
}

/**
 * The base the trailer checks diff against, resolved without guessing a trunk
 * name. Replaces the former hard-coded `origin/staging` default (which silently
 * no-op'd on any consumer repo lacking a `staging` branch — see the
 * hook-base-ref-detection research patch). Precedence:
 *
 *   1. `PREPUSH_UPSTREAM_REF` env — the CI backstop's full-PR base
 *      (`origin/${github.base_ref}`); also a manual local override.
 *   2. git pre-push **stdin** `remote_sha` — the canonical, trunk-agnostic
 *      signal (what HEAD is actually being pushed against). For a new branch
 *      (`remote_sha` == {@link Z40}) the checked set is "commits not on any
 *      remote" (ADAPT of pre-commit's stdin handling).
 *   3. the derived default branch (origin/HEAD → origin/staging|main|master),
 *      *only if one exists* (GH #568, via {@link resolveDefaultBase}); else a
 *      visible warning + skip.
 *
 * Returns `{ base: null, commits: null }` when nothing resolves — callers emit a
 * VISIBLE warning and skip, never a silent pass (research-patch finding F2).
 */
interface ResolvedBase {
  /** True only when raw stdin permits a single-range optimization (missing = full checks). */
  scopeSafe?: boolean;
  /** Tree-ish for `<base>..<head>` changed-file diffs; null when unresolvable. */
  base: string | null;
  /**
   * The diff/range endpoint — what the push range runs *to*. The pushed ref's
   * `local_sha` on a real `git push` (so the range follows the branch being
   * pushed, even when the checkout's HEAD is on a different branch — the
   * 2026-06-17 cross-checkout incident); `HEAD` for a manual run / CI backstop
   * where the checkout IS the thing being checked.
   */
  head: string;
  /** Explicit commit list (new-branch Z40 case); null = derive from `base..head`. */
  commits: string[] | null;
  /**
   * Ref whose reachable commits are EXEMPT from the commit-scoped trailer gates
   * (`rev-list base..head --not <exclude>`) — the resolved trunk, or null when
   * none resolves. The merge-forward range fix (2026-08-07): a published PR
   * branch that merged the base in (git-conflict-merge-forward.md §2) must not
   * be gated on the trunk's own squash commits — those were already gated at
   * their own push or by the server-side PR-body gate (#1098) at merge. Set on
   * the env + stdin paths; the default path's base IS the trunk (no-op) and the
   * Z40 path's `--not --remotes` is a superset, so both stay null.
   */
  exclude: string | null;
  source: 'env' | 'stdin' | 'stdin-new-branch' | 'default' | 'unresolved';
}

export function resolveBase(): ResolvedBase {
  const env = process.env['PREPUSH_UPSTREAM_REF'];
  const stdin = readPushStdin();
  const scopeSafe = kickoffPushShapeSafe(stdin, Boolean(env));
  // CI backstop / manual override: HEAD is the thing being checked against the
  // override base (the CI job checks out the PR head), so the endpoint is HEAD.
  // Trunk exclusion applies here too (no-op when the override IS the trunk;
  // fixes the same merge-forward sweep for an epic-based PR range in CI).
  if (env)
    return {
      base: env,
      commits: null,
      head: 'HEAD',
      exclude: resolveDefaultBase(),
      source: 'env',
      scopeSafe,
    };

  const refs = parsePushRefs(stdin);
  if (refs.length > 0) {
    const r = refs[0];
    // `^{commit}` peels to a commit object — parity with the fallback's check,
    // and rejects a tag sha (which would not be a valid `..head` diff base).
    if (r.remoteSha !== Z40 && upstreamExists(`${r.remoteSha}^{commit}`)) {
      // Range endpoint is the PUSHED ref's local_sha, NOT HEAD: pushing `feat`
      // from a checkout on `staging` must validate feat's commits, not staging's.
      // `exclude` scopes the trailer gates to commits this push actually
      // introduces to the trunk lineage (merge-forward range fix, 2026-08-07).
      return {
        base: r.remoteSha,
        commits: null,
        head: r.localSha,
        exclude: resolveDefaultBase(),
        source: 'stdin',
        scopeSafe,
      };
    }
    // New branch (Z40) or an unknown remote sha → the commits this push adds.
    const newCommits = commitsNotOnRemotes(r.localSha);
    const oldest = newCommits[newCommits.length - 1];
    const base =
      oldest && upstreamExists(`${oldest}^`) ? `${oldest}^` : EMPTY_TREE;
    // `commits` is explicit here; `head` still set to local_sha so the §6/§8
    // changed-file diffs (which derive from `base..head`) follow the pushed ref.
    return {
      base,
      commits: newCommits,
      head: r.localSha,
      exclude: null,
      source: 'stdin-new-branch',
      scopeSafe: scopeSafe && r.remoteSha === Z40,
    };
  }

  // No env, no stdin (a manual `node pre-push.ts` run): derive the consumer's REAL
  // default branch instead of hard-coding origin/staging (GH #568) — announce via
  // source:'default', never silently skip. Endpoint is HEAD (no pushed ref to follow).
  const def = resolveDefaultBase();
  if (def) {
    return {
      base: def,
      commits: null,
      head: 'HEAD',
      exclude: null,
      source: 'default',
      scopeSafe,
    };
  }
  return {
    base: null,
    commits: null,
    head: 'HEAD',
    exclude: null,
    source: 'unresolved',
    scopeSafe,
  };
}

/** Emit a visible (non-silent) warning that a section is being skipped. */
function warnSkip(label: string, why: string): void {
  process.stdout.write(
    `⚠ pre-push ${label}: could not determine a base ref (${why}) — skipping this check.\n` +
      '  Not a silent pass: set PREPUSH_UPSTREAM_REF, or push so git supplies the base on stdin.\n',
  );
}

/**
 * The commits a section must check, or null (already warned) when the base is
 * unresolvable / missing. New-branch pushes carry an explicit commit list; every
 * other case derives `<base>..HEAD`.
 */
function commitsToCheck(rb: ResolvedBase, label: string): string[] | null {
  if (rb.commits !== null) return rb.commits;
  if (rb.base === null) {
    warnSkip(label, 'no PREPUSH_UPSTREAM_REF, no git stdin, no default branch');
    return null;
  }
  if (!upstreamExists(rb.base)) {
    warnSkip(label, `base ref '${rb.base}' not found`);
    return null;
  }
  return getCommits(rb.base, rb.head, rb.exclude ?? undefined);
}

/** Re-emit a captured result's output to the operator. */
// A not-armed check is said once per push: the armed-probe names it first, and the check's own
// section, going through scripts/run-armed.sh, would name it again (P6 run 3, N8).
const saidNotArmed = new Set<string>();
function onceNotArmed(out: string): string {
  return out
    .split(/(?<=\n)/)
    .filter((l) => {
      if (!l.startsWith('· not armed: ')) return true;
      const key = l.trimEnd();
      if (saidNotArmed.has(key)) return false;
      saidNotArmed.add(key);
      return true;
    })
    .join('');
}

function emit(r: CheckResult): void {
  if (r.stdout) process.stdout.write(onceNotArmed(r.stdout));
  if (r.stderr) process.stderr.write(r.stderr);
}

/** Print message (+ optional captured output) and abort the push. */
function die(msg: string, r?: CheckResult): never {
  process.stderr.write(`${msg}\n`);
  if (r) emit(r);
  process.exit(1);
}

function workflowYmlFiles(): string[] {
  const dir = resolve(REPO_ROOT, '.github/workflows');
  if (!existsSync(dir)) return [];
  return readdirSync(dir)
    .filter((f) => f.endsWith('.yml'))
    .map((f) => `.github/workflows/${f}`);
}

/**
 * Git-tracked executable shell scripts — the second population of the
 * unpinned-tool-install gate (ci-tool-pinning.md §2, scope widening
 * 2026-07-10). Tracked-only (`git ls-files`) so vendored/ignored scripts never
 * gate a push; the population predicate lives in checks/unpinned-tool-install.ts
 * (unit-tested paired-negative — `setup.d/companions.manifest` is data, not a
 * script, and is excluded by construction).
 */
function shellScriptFiles(): string[] {
  // -z: NUL-delimited, unquoted — non-ASCII paths would otherwise arrive
  // quoted+escaped and break the extension match (cold-review m2).
  const r = run('git', ['ls-files', '-z']);
  if (r.exitCode !== 0) return [];
  return r.stdout
    .split('\0')
    .filter((l) => l.length > 0 && isShellScriptPopulationFile(l));
}

/**
 * A required external binary check: missing → install hint + fail.
 * `failHint` (optional) is appended to the abort output when the tool ran but
 * reported problems (exitCode !== 0) — used to hand the operator a concrete
 * remediation path. Callers that omit it keep the original behaviour verbatim.
 * TOOL ABSENCE IS ALWAYS FAIL-CLOSED (ledger B-2, 2026-09-06). The #923 follow-up
 * once carried a second `'warn-skip'` policy here, for the consumer layout: a missing
 * OPTIONAL workflow-security scanner had to DEGRADE loudly rather than DoS a
 * consumer's push. The S3 owner-split made that policy unreachable — the only two
 * callers (actionlint, zizmor-live) are `owner: 'maintainer'`, so they are never
 * composed on a consumer layout at all (SECTIONS below), and the framework layout
 * only ever selected `'die'`. The dead parameter + branch are removed rather than
 * left as a comment promising behaviour the code cannot produce
 * (`.claude/rules/attention-is-not-a-mechanism.md` §2 `#warning-nobody-reads`).
 * The consumer-degrade guarantee itself is UNCHANGED and now rests on ONE mechanism:
 * owner composition. A future `owner: 'both'`/`'consumer'` section that needs an
 * optional binary must degrade in its own body (the `⚠ DEGRADED:` idiom used by
 * §8 lychee and generatedRuleMaterialSection), not by re-adding a policy flag.
 */
function requireTool(
  cmd: string,
  args: readonly string[],
  installHint: string,
  failHint?: string,
): void {
  const r = run(cmd, args);
  if (r.notFound) {
    die(`❌ ${cmd} not found in PATH.\n${installHint}`);
  }
  if (r.exitCode !== 0) {
    if (failHint) {
      // Emit the tool's findings first, then the remediation hint, then abort.
      emit(r);
      die(`\n${failHint}`);
    }
    die(`❌ ${cmd} reported problems:`, r);
  }
  emit(r);
}

/**
 * Is a warn-only downgrade EXPLICITLY opted into?
 *
 * Ledger D-3. The trailer gates used to read `(process.env[X] ?? 'false') !== 'false'`,
 * which downgrades the gate for ANY value that is not the literal string `false` —
 * `0`, `no`, `off`, and (the realistic one) the empty string a workflow `env:` block
 * produces when it maps a repo variable that does not exist. An operator writing
 * `PA_SUBSTANCE_WARN_ONLY=0` to KEEP enforcement silently disabled it instead.
 *
 * The documented contract in every message these gates print is `=true`, so the parse
 * now matches the contract: only an affirmative value opts in, everything else —
 * including an empty or malformed one — keeps the ENFORCING default. Unset ⇒ enforcing.
 * Deliberately fail-closed: an unrecognised value must never be the lenient branch.
 */
function envWarnOnly(name: string): boolean {
  const raw = (process.env[name] ?? '').trim().toLowerCase();
  return raw === 'true' || raw === '1' || raw === 'yes' || raw === 'on';
}

/**
 * §7 Prior-art trailer check. Extracted so it can run in isolation (PREPUSH_ONLY)
 * — the anti-tautology end-to-end test exercises only this section and must not
 * depend on the other sections' tools/deps.
 */
/** Path (repo-relative) of the Prior-art SSOT register, read per-commit below. */
const SSOT_REL = 'docs/meta-factory/prior-art-evaluations.md';

/**
 * The SSOT register's entry id-set **as it existed in `sha`'s tree**, for the C1
 * broken-citation arm. Reads `git show <sha>:<SSOT_REL>` (via the GitProvider) so
 * a citation is checked against the same commit it lives in — not the working
 * tree of whatever branch is checked out, which may be dirty or a different
 * branch entirely (the 2026-06-17 incident: a commit citing #124 was flagged
 * broken because the working-tree SSOT had #124 removed). SSOT absent/unreadable
 * at that commit → undefined → existence check is a graceful no-op for it.
 */
function ssotIdsAt(sha: string): ReadonlySet<number> | undefined {
  const content = realGit.fileContent(sha, SSOT_REL);
  return content === null ? undefined : loadSsotIds(content);
}

/** C2 arm: the register's id → title map as of one commit's own tree. */
function ssotTitlesAt(sha: string): ReadonlyMap<number, string> | undefined {
  const content = realGit.fileContent(sha, SSOT_REL);
  return content === null ? undefined : loadSsotRowTitles(content);
}

/**
 * C2 arm: the register as the tree being pushed sees it. Read from the working
 * tree rather than a commit: the push is about to publish this content, and a
 * renumber staged-but-not-yet-committed is the same defect one commit earlier.
 */
function ssotContentAtTip(): string | undefined {
  const abs = resolve(REPO_ROOT, SSOT_REL);
  if (!existsSync(abs)) return undefined;
  try {
    return readFileSync(abs, 'utf8');
  } catch {
    return undefined;
  }
}

function priorArtSection(rb: ResolvedBase): void {
  const commits = commitsToCheck(rb, '§7');
  if (commits === null) return;
  // Enforcing by default since 2026-07-25 (handoff item 4): the wave-8 retro
  // promised BOTH substance arms auto-flip at the 2026-06-10 calibration close,
  // but only the S17 arm (s17Section below) flipped — the asymmetry produced a
  // live doc error (fixed in #1144). The server-side pr-body gate stays the
  // backstop; this restores the earlier local channel per the
  // earliest-reachable-channel invariant. PA_SUBSTANCE_WARN_ONLY=true is the
  // explicit local opt-in downgrade, mirroring S17_SUBSTANCE_WARN_ONLY.
  const substanceWarnOnly = envWarnOnly('PA_SUBSTANCE_WARN_ONLY');
  const tip = ssotContentAtTip();
  const report = runPriorArtCheck(commits, realGit, undefined, ssotIdsAt, {
    atCommit: ssotTitlesAt,
    atTip: tip === undefined ? undefined : loadSsotRowTitles(tip),
    tipMoves: tip === undefined ? undefined : loadSsotRowMoves(tip),
  });

  if (report.failures.length > 0) {
    process.stdout.write(
      '\n❌ Prior-art trailer missing or invalid on capability commit(s):\n',
    );
    for (const f of report.failures) {
      process.stdout.write(`  ${f.sha}  reason: ${f.reason}; ${f.message}\n`);
    }
    process.stdout.write(
      '\nFix: amend the commit body to include a `Prior-art:` line per CONTRIBUTING.md.\n' +
        'Examples:\n' +
        '  Prior-art: prior-art-evaluations.md#1 (Autogrep, verdict DEFER — different domain).\n' +
        '  Prior-art: skipped — refactor only, no new capability\n\n' +
        'Rules: ≥20 chars after "Prior-art:" (or after "skipped — "); placeholder\n' +
        'rationales (TODO / later / n/a / tbd / fixme / placeholder) are rejected.\n' +
        'A positive line must also name a resolvable referent — an SSOT row\n' +
        '(prior-art-evaluations.md#N), an artefact path (setup.d/lib.sh:418), or an\n' +
        'issue/PR reference (#1271). See CLAUDE.md §`Prior-art:` trailer syntax.\n\n',
    );
    process.exit(1);
  }

  if (report.brokenCitations.length > 0) {
    process.stdout.write(
      '\n❌ Prior-art trailer cites a non-existent SSOT entry (C1 existence check):\n',
    );
    for (const f of report.brokenCitations) {
      process.stdout.write(`  ${f.sha}  reason: ${f.reason}; ${f.message}\n`);
    }
    process.stdout.write(
      '\nFix: cite an entry that exists in docs/meta-factory/prior-art-evaluations.md,\n' +
        'or add the entry to the SSOT in the same commit (per CLAUDE.md build-vs-reuse).\n' +
        'Verify: grep -nE "^\\| *<N> *\\|" docs/meta-factory/prior-art-evaluations.md\n\n',
    );
    process.exit(1);
  }

  if (report.renumberedCitations.length > 0) {
    process.stdout.write(
      '\n\u274c Prior-art trailer cites an id that was RENUMBERED under it (C2):\n',
    );
    for (const f of report.renumberedCitations) {
      process.stdout.write(`  ${f.sha}  reason: ${f.reason}; ${f.message}\n`);
    }
    process.stdout.write(
      '\nThis is the concurrent-lane collision: two branches appended a row with the\n' +
        'same id, the one that landed on the base kept the number, and yours was\n' +
        'renumbered — leaving an already-pushed trailer pointing at someone else\u2019s row.\n' +
        'Fix, in order of preference:\n' +
        '  1. amend the commit body to cite the new id (only while unpushed);\n' +
        '  2. if history is already published, carry the correction in the SQUASH\n' +
        '     message and merge the PR yourself \u2014 an auto-merge writes its own body;\n' +
        '  3. if the row title was reworded deliberately and nothing moved, mark the\n' +
        '     row: <!-- prior-art:renamed <why, >= 20 chars> -->\n' +
        '  4. if the commit cannot be amended and the prior art only moved to a new id\n' +
        '     (a join of lanes), mark its new row: <!-- prior-art:was <old id> in <sha> -->\n' +
        '     — accepted only for that commit, and only when the titles still match.\n' +
        'Verify: grep -nE "^\\| *<N> *\\|" docs/meta-factory/prior-art-evaluations.md\n\n',
    );
    process.exit(1);
  }

  if (report.substanceFailures.length > 0) {
    if (substanceWarnOnly) {
      process.stdout.write(
        '\n⚠ Prior-art: escape-hatch on capability commit (substance arm, Wave 8.4):\n',
      );
      for (const f of report.substanceFailures) {
        process.stdout.write(`  ${f.sha}  reason: ${f.reason}; ${f.message}\n`);
      }
      process.stdout.write(
        '\nWarn-only via explicit PA_SUBSTANCE_WARN_ONLY=true (enforcing is the default since 2026-07-25).\n' +
          'Fix: replace `Prior-art: skipped — …` with `Prior-art: prior-art-evaluations.md#N (verdict X — rationale)`.\n\n',
      );
    } else {
      process.stdout.write(
        '\n❌ Prior-art: escape-hatch on capability commit:\n',
      );
      for (const f of report.substanceFailures) {
        process.stdout.write(`  ${f.sha}  reason: ${f.reason}; ${f.message}\n`);
      }
      process.stdout.write(
        '\nA capability commit must cite the SSOT, not take the escape hatch:\n' +
          '  Prior-art: prior-art-evaluations.md#N (verdict X — rationale)\n' +
          'Enforcing by default since 2026-07-25; PA_SUBSTANCE_WARN_ONLY=true downgrades locally.\n\n',
      );
      process.exit(1);
    }
  }
}

/**
 * Docs-card trailer check (D30 D-Q16, getff-ai-site S0q): every range commit
 * touching docs/site markdown prose carries the writer's self-filled criteria
 * card (`Docs-card: C1 PASS, … C13 N/A`) or the escape. Enforcing from birth —
 * the CI arm (`PREPUSH_ONLY=docs-card` over the PR range) is what makes this
 * reach aif container seats, which never run the repo's git hooks. Deliberately
 * its own section, never routed through prior-art.ts (whose path gates exclude
 * everything outside packages/). One registry entry + one CI step re-enter
 * THIS logic — never a second grammar (dual-implementation-discipline.md §8).
 */
function docsCardSection(rb: ResolvedBase): void {
  const commits = commitsToCheck(rb, 'Docs-card');
  if (commits === null) return;
  const report = runDocsCardCheck(commits, realGit);

  if (report.failures.length > 0) {
    process.stdout.write(
      '\n❌ Docs-card trailer missing or invalid on docs/site prose commit(s):\n',
    );
    for (const f of report.failures) {
      process.stdout.write(`  ${f.sha}  reason: ${f.reason}; ${f.message}\n`);
    }
    process.stdout.write(
      '\nFix: add a `Docs-card:` trailer listing every criterion —\n' +
        '  Docs-card: C1 PASS, C2 PASS, … C13 N/A   (values: PASS | FAIL | N/A)\n' +
        'or escape with a reason:\n' +
        '  Docs-card: skipped — <why, at least 20 chars>\n' +
        'If the commit cannot be amended (it sits under merges), a later commit in the same range may\n' +
        'carry it for that commit: Docs-card-for: <sha> <card or skip> — a skip only when its prose diff\n' +
        'changes digits or deferral markers alone, one claim per commit.\n' +
        "The card is the writer's self-filled criteria card\n" +
        '(.claude/skills/docs-author/references/criteria-card.md, D30 D-Q16).\n\n',
    );
    process.exit(1);
  }
  // Green is NOT silent here, unlike the pre-CI siblings: the CI arm must be
  // distinguishable from a no-op step by its output alone (T-S0Q-B — a green
  // arm that prints nothing over a prose-less range is unobservable).
  process.stdout.write(
    `✓ Docs-card: ${report.checked} commit(s) checked, ` +
      `${report.proseCommits} docs/site prose commit(s), 0 failures\n`,
  );
}

/**
 * §1.7 discipline-trailer check. TS-native since Wave 10.3 (ported from the
 * deleted legacy-trailer-checks.sh s17_* functions). Both arms enforce
 * (blocking) by default since 2026-05-21 (flipped early per maintainer
 * directive; was warn-only during the D1 calibration window). Set
 * S17_WARN_ONLY=true / S17_SUBSTANCE_WARN_ONLY=true for a local opt-in downgrade.
 */
function s17Section(rb: ResolvedBase): void {
  const commits = commitsToCheck(rb, '§1.7');
  if (commits === null) return;
  const warnOnly = envWarnOnly('S17_WARN_ONLY');
  const substanceWarnOnly = envWarnOnly('S17_SUBSTANCE_WARN_ONLY');
  const report = runS17Check(commits, realGit);

  if (report.failures.length > 0) {
    if (warnOnly) {
      process.stdout.write(
        '\n⚠ §1.7 trailer missing or invalid on rule-introducing commit(s):\n',
      );
      for (const f of report.failures)
        process.stdout.write(`  ${f.sha}  ${f.message}\n`);
      process.stdout.write(
        '\nLocal downgrade active (S17_WARN_ONLY=true); the default is enforcing.\n' +
          'Fix: add `§1.7: forward-check applied — …; backward-check sweep — …` to commit body.\n\n',
      );
    } else {
      process.stdout.write(
        '\n❌ §1.7 trailer missing or invalid on rule-introducing commit(s):\n',
      );
      for (const f of report.failures)
        process.stdout.write(`  ${f.sha}  ${f.message}\n`);
      process.stdout.write(
        '\nFix: add `§1.7: forward-check applied — …; backward-check sweep — …` to commit body.\n' +
          'Bootstrap exemption: `§1.7 Bootstrap: <reason>` (≥20 chars rationale).\n\n',
      );
      process.exit(1);
    }
  }

  if (report.substanceFailures.length > 0) {
    if (substanceWarnOnly) {
      process.stdout.write(
        '\n⚠ §1.7 trailer lacks file:line citation on rule-introducing commit(s) (substance arm — Wave 8.3):\n',
      );
      for (const f of report.substanceFailures)
        process.stdout.write(`  ${f.sha}  ${f.message}\n`);
      process.stdout.write(
        '\nLocal downgrade active (S17_SUBSTANCE_WARN_ONLY=true); the default is enforcing.\n' +
          'Fix: include ≥1 file:line citation, e.g. `packages/core/principles/02.test.ts:82`.\n\n',
      );
    } else {
      process.stdout.write(
        '\n❌ §1.7 trailer lacks file:line citation on rule-introducing commit(s) (substance arm — Wave 8.3):\n',
      );
      for (const f of report.substanceFailures)
        process.stdout.write(`  ${f.sha}  ${f.message}\n`);
      process.stdout.write(
        '\nFix: include ≥1 file:line citation, e.g. `packages/core/principles/02.test.ts:82`.\n' +
          'Bootstrap exemption: `§1.7 Bootstrap: <reason>` (≥20 chars rationale).\n\n',
      );
      process.exit(1);
    }
  }
}

/**
 * Guard-liveness section: change-scoped ESLint roundtrip gate.
 * For each ESLint manifest rule changed in this push, proves that every
 * negative-test.input entry trips the rule and examples.good stays clean.
 * Lives beside §7 (prior-art) and §1.7 (s17) in the base-scoped gate family.
 */
async function guardLivenessSection(rb: ResolvedBase): Promise<void> {
  if (rb.base === null) {
    warnSkip(
      'guard-liveness',
      'no resolvable base for change-scoped liveness diff',
    );
    return;
  }
  // Lazy-load the gate: keeps PREPUSH_ONLY=prior-art / =s17 seams and the CI
  // principles job (packages/core-only install) free of the ESLint stack. A
  // resolution failure here is a loud die, never a silent pass — the gate only
  // loads on the path where it must actually run.
  let gate: typeof import('./checks/guard-liveness.ts');
  try {
    gate = await import('./checks/guard-liveness.ts');
  } catch (err) {
    die(
      '❌ guard-liveness: failed to load the ESLint stack — the gate requires a\n' +
        '   root-level workspace install (run `npm install` at the repo root).\n' +
        `   ${(err as Error).message}`,
    );
  }
  const report = gate.runGuardLivenessGate(rb.base);

  for (const s of report.skipped) {
    process.stdout.write(`ℹ guard-liveness: SKIP ${s}\n`);
  }
  for (const id of report.noData) {
    process.stdout.write(
      `⚠ guard-liveness: ${id} has no negative-test data — add negative-test.input to enable liveness check\n`,
    );
  }

  if (report.failures.length === 0) {
    if (report.passed.length > 0) {
      process.stdout.write(
        `✅ guard-liveness: ${report.passed.length} ESLint rule(s) passed liveness check\n`,
      );
    }
    return;
  }

  process.stdout.write(
    '\n❌ Guard-liveness: ESLint rule negative-test failures on changed rules:\n',
  );
  for (const f of report.failures) {
    process.stdout.write(`  ${f.ruleId}:\n`);
    for (const msg of f.failures) {
      process.stdout.write(`    - ${msg}\n`);
    }
  }
  process.stdout.write(
    '\nFix: ensure each negative-test.input entry actually triggers the ESLint rule,\n' +
      'and that examples.good produces no violation.\n' +
      'See packages/core/manifest/rules-manifest.json — the negative-test block.\n\n',
  );
  process.exit(1);
}

/**
 * Cmd/script liveness section: change-scoped command/script guard-liveness gate
 * (Wave guard-liveness v1.5; consumer-shipped since trigger build S3). For each
 * command/script rule changed in this push — read from the manifest the CALLER
 * names by layout — runs the rule's check against its violating fixture
 * (branching on the per-rule liveness mode) and asserts the guard catches its
 * own violation. The population is reported as a NUMBER (E18 F1 condition 1):
 * every run prints one counted `ℹ` line; an empty run is a counted 0, never a
 * green check, and `✅` prints only when ≥1 rule actually passed. SKIP/EXEMPT
 * statuses emit visible lines — never a silent pass.
 */
function cmdScriptLivenessSection(
  rb: ResolvedBase,
  manifestRel: string,
  layout: 'framework' | 'consumer',
): void {
  if (rb.base === null) {
    warnSkip(
      'cmd-script-liveness',
      'no resolvable base for change-scoped liveness diff',
    );
    return;
  }
  // Statically imported (owner `both` since trigger build S3 — inlined into the
  // consumer bundle, so there is no lazy-load die path left to guard).
  const report = runCmdScriptLivenessGate(rb.base, { repoRoot: REPO_ROOT, manifestRel, layout });

  if (report.fatal) {
    process.stdout.write(`❌ cmd-script-liveness: ${report.fatal}\n`);
    process.exit(1);
  }

  process.stdout.write(
    report.population === 0
      ? 'ℹ cmd-script-liveness: command/script checks: 0 — nothing to check yet\n'
      : `ℹ cmd-script-liveness: command/script checks: ${report.population} in ${report.manifestRel}, ${report.changedCount} changed in this push\n`,
  );

  for (const s of report.skipped) {
    process.stdout.write(`ℹ cmd-script-liveness: SKIP ${s}\n`);
  }
  for (const e of report.exempt) {
    process.stdout.write(`ℹ cmd-script-liveness: EXEMPT ${e}\n`);
  }
  for (const nd of report.noData) {
    process.stdout.write(`⚠ cmd-script-liveness: ${nd}\n`);
  }

  if (report.failures.length === 0) {
    if (report.passed.length > 0) {
      process.stdout.write(
        `✅ cmd-script-liveness: ${report.passed.length} command/script rule(s) passed liveness check\n`,
      );
    }
    return;
  }

  process.stdout.write(
    '\n❌ Cmd/script-liveness: rule check failed to catch its violation on changed rules:\n',
  );
  for (const f of report.failures) {
    process.stdout.write(`  ${f.ruleId} [${f.mode ?? 'unknown'}]:\n`);
    for (const msg of f.failures) process.stdout.write(`    - ${msg}\n`);
  }
  process.stdout.write(
    "\nFix: ensure each fixture.setup-script creates the rule's REAL violating state\n" +
      `so the check exits non-zero. See ${report.manifestRel} (fixture block).\n\n`,
  );
  process.exit(1);
}

/**
 * Unpinned bare-run tool install gate (.claude/rules/ci-tool-pinning.md §1 Rule A).
 * Scans every .github/workflows/*.yml — plus, on the FRAMEWORK repo only,
 * every git-tracked shell script (`*.sh`, `setup`) — for bare pip/npm-global
 * install commands that lack an explicit version pin.
 *
 * This slice is NOT covered by zizmor's `adhoc-packages` audit (which targets
 * npm/gem/pip via setup-python action inputs only — SSOT #153b, 2026-06-22),
 * and zizmor never sees shell scripts outside workflows at all (the retired
 * setup.sh's bare `npm install -g ai-factory`, PR #946, motivated the shell
 * slice). Deterministic regex scan; zero API calls (no-paid-llm-in-ci.md compliant).
 *
 * S3 push-channel contract — TWO populations with DIFFERENT owners (ci-tool-pinning.md §2):
 *   • WORKFLOW population (`.github/workflows/*.yml`, pop 1) — "Scanned on every push,
 *     framework and consumer repos alike, via `workflowYmlFiles()`". This section is
 *     therefore `owner: 'both'` in the registry: a consumer's own workflows ARE gated
 *     for un-pinned bare `run: pip install` / `npm install -g` (with the §3 escape
 *     hatch `# ci-tool-pin: allow`). This is NARROW and DISTINCT from the zizmor
 *     `unpinned-uses` @v6 check (S1 finding F-push) — zizmor/actionlint stay
 *     `owner: maintainer` so a consumer's first push is never blocked on pre-existing
 *     `@v6` action refs; Rule A only fires on an un-pinned bare *tool install*, which
 *     is far rarer and carries an escape hatch. Bundling this pop-1 scan into the
 *     zizmor F-push exclusion was the over-reach corrected in the S3 rework round.
 *   • SHELL-SCRIPT population (`*.sh`, `setup`, pop 2) — framework-repo-only (SSOT-register
 *     presence, same detector as the #923 tool-absence split): "A consumer's own scripts
 *     are NOT gated". `ctx.isFrameworkRepo` — the ONE signal main() derives, never a
 *     re-derivation of its own (ledger S-5) — scopes THIS population alone (`: []` on a
 *     consumer), leaving the workflow population unconditional.
 */
function unpinnedToolInstallSection(ctx: SectionCtx): void {
  if (
    recordGoverned(
      ctx,
      'scripts/check-ci-pins.sh',
      '❌ unpinned tool install check failed',
    )
  )
    return;
  const population = [
    ...workflowYmlFiles(),
    ...(ctx.isFrameworkRepo ? shellScriptFiles() : []),
  ];
  if (population.length === 0) return;

  const allFindings: Array<{
    file: string;
    line: number;
    text: string;
    hint: string;
  }> = [];

  for (const relPath of population) {
    const absPath = resolve(REPO_ROOT, relPath);
    if (!existsSync(absPath)) continue;
    const content = readFileSync(absPath, 'utf8');
    const findings = checkUnpinnedToolInstalls(content, relPath);
    allFindings.push(...findings);
  }

  if (allFindings.length === 0) return;

  process.stdout.write(
    '\n❌ Unpinned bare-run tool install(s) found in .github/workflows/ ' +
      'or repo shell scripts (.claude/rules/ci-tool-pinning.md §1 Rule A):\n',
  );
  for (const f of allFindings) {
    process.stdout.write(`  ${f.file}:${f.line}: ${f.text}\n`);
    process.stdout.write(`    ${f.hint}\n`);
  }
  process.stdout.write(
    '\nFix: add a version pin to each flagged install, e.g.:\n' +
      '  pip install pyyaml  →  pip install pyyaml==6.0.2\n' +
      '  npm install -g tool  →  npm install -g tool@1.2.3\n' +
      'Escape hatch (genuinely un-pinnable): append  # ci-tool-pin: allow <reason>\n\n',
  );
  process.exit(1);
}

// ════════════════════════════════════════════════════════════════════════════
// Section registry — owner-tagged composition (launch-preannounce-track S3)
// ════════════════════════════════════════════════════════════════════════════
// REPLACES the #923/#943 per-section `existsSync` consumer-skip band-aid. Each
// pre-push section now carries a declarative OWNER tag; `activeSections()` composes
// the section list for the current layout. This is the load-bearing leak-prevention
// mechanism — a `maintainer`-only section is NEVER composed on a consumer layout, so
// it cannot leak onto a consumer's push by a forgotten guard. Two enforcement nets:
//   • principle test 32 fails at CI if any section is untagged / mistagged;
//   • `composeSections()` fails CLOSED (throws) on an absent/invalid owner at runtime
//     — an untagged section aborts every push loudly rather than silently leaking.
//
// The per-section `existsSync` checks that REMAIN inside the section bodies are now
// ONLY within-layout runtime-presence guards (a maintainer file legitimately absent
// mid-migration, or a fixture with a partial layout), NOT the consumer/maintainer
// DETECTION mechanism. Detection is the single `isFrameworkRepo` signal (SSOT-register
// presence), derived once in main() to pick the owner-classes to compose and threaded to
// every section as `ctx.isFrameworkRepo` — the two sections that still need the layout
// signal INSIDE their body (§8 lychee's shipped-markdown narrowing, the ci-tool-pinning
// shell-script population) read it from ctx, never from their own existsSync (ledger S-5:
// this docstring's "consumed once" claim was false for both of them until 2026-09-06).
//
// Owner semantics:
//   • 'consumer'   — runs on a consumer layout only (e.g. rule-glob liveness §3c,
//                    lint-staged resolution §3d — scripts shipped to a consumer's
//                    scripts/, absent in the maintainer repo).
//   • 'maintainer' — runs on the framework repo only (SSOT-register present): the
//                    authoring conventions + meta-tests + render/drift gates, PLUS the
//                    workflow-SECURITY/SYNTAX scanners (actionlint, zizmor live-scan).
//                    Those are maintainer-only by the S3 push-channel CONTRACT (F-push
//                    adjudication, launch-preannounce-track S3 §3): scanning a consumer's
//                    OWN pre-existing workflows for zizmor `unpinned-uses` hard-blocked
//                    their first `git push` on pre-existing `@v6` action refs (S1 finding
//                    F-push, R3 ky) — the adoption-hostile DoS this umbrella exists to
//                    kill. Workflow-security linting of a consumer's OWN workflows is out
//                    of the framework's scope — neither this hook nor any shipped CI
//                    template runs it; a consumer adds it to their own CI if they want it.
//                    NOTE: the ci-tool-pinning unpinned-install gate is NOT in this bucket
//                    — it is `owner: 'both'` (see below). Bundling it here in the first S3
//                    draft over-reached the F-push scope (a rework-round finding): F-push
//                    was the zizmor `unpinned-uses` surface only, and ci-tool-pinning.md §2
//                    explicitly keeps its WORKFLOW population on consumers.
//   • 'both'       — runs on either layout:
//                    (1) lychee link-check on *changed* Markdown (diff-scoped to this push;
//                        degrades if lychee absent) — gates broken links in files THIS push
//                        touches, not pre-existing repo content;
//                    (2) the ci-tool-pinning unpinned-install gate's WORKFLOW population
//                        (`.github/workflows/*.yml`, ci-tool-pinning.md §2 pop 1 —
//                        "scanned on every push, framework and consumer repos alike").
//                        A consumer's own workflows ARE gated for un-pinned bare
//                        `run: pip install` / `npm install -g` (narrow, §3 escape hatch
//                        `# ci-tool-pin: allow`), DISTINCT from the @v6 zizmor check above.
//                        The gate's SHELL-SCRIPT population (pop 2) stays framework-only,
//                        scoped by the within-body isFrameworkRepo guard, not the owner tag.
export type SectionOwner = 'consumer' | 'maintainer' | 'both';
export const VALID_OWNERS: readonly SectionOwner[] = [
  'consumer',
  'maintainer',
  'both',
];

/** Layout-derived context threaded to every section. */
export interface SectionCtx {
  /** The diff base resolved once, up front (consumes git's pre-push stdin). */
  rb: ResolvedBase;
  /** SSOT-register presence — the single consumer/maintainer layout signal. */
  isFrameworkRepo: boolean;
}

export interface PrePushSection {
  /** Stable, unique id — surfaces in principle-test diagnostics + the stage report. */
  id: string;
  /** Owner classification — drives layout composition (see semantics above). */
  owner: SectionOwner;
  /** The check to run; may be sync or async. */
  run: (ctx: SectionCtx) => void | Promise<void>;
}

// HONEST brownfield fix hint (#637): `zizmor --fix=all` auto-fixes ONLY artipacked +
// template-injection. It does NOT fix unpinned-uses — that needs SHA-pinning (verified
// live: after `zizmor --fix=all`, unpinned-uses findings remain and the exit code stays
// non-zero). Saying "just run --fix" would mislead the consumer, so the hint spells out
// the split. Shared by the live-workflow scan (both) and the shipped-template scan (maint).
const ZIZMOR_FIX_HINT =
  '   Fix: `zizmor --fix=all <file>` auto-fixes artipacked + template-injection.\n' +
  '        unpinned-uses is NOT auto-fixable — SHA-pin each action (e.g. via `pinact` or Dependabot).\n' +
  '   Audit docs: https://docs.zizmor.sh/audits/';

// ── 1. actionlint (maintainer) ───────────────────────────────────────────────
// Workflow-syntax lint. Maintainer-only by the S3 push-channel contract (F-push
// adjudication): actionlint is a workflow-SYNTAX audit over the consumer's ENTIRE
// pre-existing workflow set — consumer repo content the framework never authored,
// not framework enforcement-integrity. Scoped OUT on a consumer (see the
// Owner-semantics block above). NB: distinct from the ci-tool-pinning Rule A gate,
// which stays owner:'both' on its workflow population. On the maintainer layout it
// stays fail-closed (owner: 'maintainer' is the whole tool-absence axis — see requireTool).
function actionlintSection(): void {
  const workflows = workflowYmlFiles();
  if (workflows.length > 0) {
    requireTool(
      'actionlint',
      workflows,
      '   Install: brew install actionlint   (macOS)\n' +
        '         or: go install github.com/rhysd/actionlint/cmd/actionlint@latest',
    );
  }
}

// ── 2. zizmor — live workflow scan (maintainer) ──────────────────────────────
// Workflow supply-chain audit (unpinned-uses, artipacked, template-injection).
// Maintainer-only by the S3 push-channel contract (F-push adjudication): scanning a
// CONSUMER's own pre-existing workflows for `unpinned-uses` hard-blocked their FIRST
// `git push` on pre-existing `@v6` action refs (S1 finding F-push) — the adoption-
// hostile DoS this umbrella exists to kill (nearly every real workflow uses `@vN` tag
// refs). This supply-chain audit is consumer repo content, not framework enforcement-
// integrity → scoped OUT on a consumer. NB: this is DISTINCT from the ci-tool-pinning
// Rule A unpinned-*install* gate — that stays owner:'both' (ci-tool-pinning.md §2 keeps
// its workflow population on consumers). Workflow-security linting of a consumer's OWN
// workflows is out of the framework's scope — neither this hook nor any shipped CI
// template runs it; a consumer adds it to their own CI if they want it.
// On the maintainer layout the scan stays full-repo fail-closed (owner: 'maintainer'
// keeps it off a consumer entirely); the `workflows.length > 0` guard still no-ops a
// framework checkout that somehow has no workflows.
function zizmorLiveSection(): void {
  const workflows = workflowYmlFiles();
  if (workflows.length > 0) {
    requireTool(
      'zizmor',
      ['--format', 'plain', '.github/workflows/'],
      '   Install: pip install zizmor',
      ZIZMOR_FIX_HINT,
    );
  }
}

// ── 2b. zizmor — shipped CI-template scan (maintainer) ───────────────────────
// Regression guard (#637): scan the SHIPPED CI templates so they can't silently
// drift past the gate. The templates EXIST in the maintainer repo and are ABSENT on
// a consumer (who receives the rendered .github/workflows/ci.yml, not templates/) —
// owner=maintainer composes it on the framework layout only. `onMissing` stays 'die':
// a maintainer whose zizmor is missing must fix-first, never DEGRADE past a template.
function zizmorTemplatesSection(): void {
  // The population is DISCOVERED, never restated. Both this twin and the CI one
  // (`Run zizmor` in .github/workflows/audit-self.yml) used to carry the same
  // hand-written seven-path array, and a hand-maintained mirror of an
  // automatically-growing population drifts: past cargo/python/react-spa/
  // react-native for 4+ months (last touched in #130; presets landed in
  // #661/#662/#996/#1080), and then past packages/core/templates/go/
  // github-actions-ci.yml — shipped to every go consumer by setup.d/47-go.sh and
  // scanned by NEITHER twin (ledger A8-4). Nothing enforced parity because the
  // only detection layer was someone noticing
  // (.claude/rules/attention-is-not-a-mechanism.md §1 `#warning-nobody-reads`).
  //
  // Every git-tracked `*github-actions*.yml` OUTSIDE .github/workflows/ is a
  // shipped CI template by construction, so a new preset enters the scan the
  // moment it is committed — no second place to remember.
  const templates = trackedShippedWorkflowTemplates();
  // An honest empty set is legal HERE and only here: `owner: maintainer` keys off
  // the SSOT register (isFrameworkRepo), which a synthetic framework-flagged tree
  // can carry while shipping no templates at all — the owner-split fixtures in
  // pre-push.consumer-layout.test.ts are exactly that. So this channel cannot tell
  // «the repo has none» from «discovery lost them», and a floor asserted here would
  // be a floor asserted against the wrong population.
  //
  // The floor therefore lives where the population is knowable: the `Run zizmor`
  // step in .github/workflows/audit-self.yml errors when discovery matches nothing,
  // on the real repo, every run. What IS knowable here is a discovery that could
  // not even be ASKED — `git ls-files` failing — which the old hand list could not
  // detect at all because it never asked git anything.
  if (templates === null) {
    die(
      '❌ zizmor shipped-template scan: `git ls-files` failed, so the shipped-template\n' +
        '   population could not be determined. The scan would silently cover nothing.\n' +
        '   Fix the repository state; do not skip the gate.',
    );
  }
  if (templates.length > 0) {
    requireTool(
      'zizmor',
      ['--format', 'plain', ...templates],
      '   Install: pip install zizmor',
      ZIZMOR_FIX_HINT,
    );
  }
}

/**
 * Git-tracked shipped CI templates: every `*github-actions*.yml` outside
 * `.github/workflows/` (which zizmor scans as a directory in its own right).
 * Tracked-only, mirroring `shellScriptFiles()` — an untracked scratch copy must
 * never gate a push. Sorted so the scanned set is deterministic across platforms.
 *
 * Returns `null` — distinct from `[]` — when git itself could not answer, so the
 * caller can tell «this repo ships no templates» from «the question failed».
 */
function trackedShippedWorkflowTemplates(): string[] | null {
  const r = run('git', ['ls-files', '-z', '--', '*github-actions*.yml']);
  if (r.exitCode !== 0) return null;
  return r.stdout
    .split('\0')
    .filter((l) => l.length > 0 && !l.startsWith('.github/'))
    .filter((l) => existsSync(resolve(REPO_ROOT, l)))
    .sort();
}

// ── 3. Self-test pipeline: audit-ai-docs (maintainer) ────────────────────────
// audit-ai-docs.test.ts (Wave 10.4): run via vitest (replaces audit-ai-docs.test.sh).
// The existsSync remains a within-layout presence guard (the fixture may plant it back).
//
// Then the auditor itself, LIVE on this repo, in both implementations. The test file
// proves the probes on fixtures; only a live run fails when the repo drifts — a new file
// restating the goal left unenrolled (D5), a goal-bearing doc losing the phrase (D3).
// Until 2026-09-28 nothing ran it here, and its first live run found D3 + D5 failures
// that had sat unread since #1228 / #1420. Both twins run because each is a shipped
// artefact the other's tests do not execute (dual-implementation-discipline.md).
function auditAiDocsSection(): void {
  if (
    existsSync(
      resolve(REPO_ROOT, 'packages/core/audit-self/audit-ai-docs.test.ts'),
    )
  ) {
    const r = run('npx', [
      'vitest',
      'run',
      '--reporter=default',
      'packages/core/audit-self/audit-ai-docs.test.ts',
    ]);
    if (r.notFound)
      die('❌ npx not found — install Node.js to run audit-ai-docs tests');
    if (r.exitCode !== 0) die('❌ audit-ai-docs.test.ts failed:', r);
    emit(r);
  }
  if (
    existsSync(resolve(REPO_ROOT, 'packages/core/audit-self/audit-ai-docs.sh'))
  ) {
    const live: ReadonlyArray<readonly [string, string, readonly string[]]> = [
      [
        'audit-ai-docs.sh',
        'bash',
        ['packages/core/audit-self/audit-ai-docs.sh'],
      ],
      [
        'audit-ai-docs.ts',
        'npx',
        ['tsx', 'packages/core/audit-self/audit-ai-docs.ts'],
      ],
    ];
    // Like the vitest arm above, this audits the WORKING TREE, not the pushed ref: an
    // untracked, not-ignored file carrying the goal phrase (a merge's `*.orig`) blocks the
    // push and is named in the output — ignore it or delete it. CI runs the same audit on
    // the clean checkout of the pushed commit.
    for (const [label, cmd, args] of live) {
      const r = run(cmd, args);
      if (r.notFound) die(`❌ ${cmd} not found — cannot run ${label} live`);
      if (r.exitCode !== 0) die(`❌ ${label} FAILED on this repo:`, r);
      // Quiet on success: the standing WARNs (R4 skipped, D4) are printed by every run
      // and are not gates; the summary line is the evidence the live arm ran.
      const summary =
        r.stdout.split('\n').find((l) => l.startsWith('Audit complete:')) ??
        '(no summary line)';
      process.stdout.write(`✓ ${label} live: ${summary}\n`);
    }
  }
}

// ── 3b. Skill drift check (maintainer, D-AuditC-5 channel 2) ─────────────────
// scripts/check-skill-drift.sh exists in the maintainer repo (NOT in install.sh's
// consumer copy-list), so owner=maintainer; the existsSync is the presence guard.
function skillDriftSection(): void {
  if (existsSync(resolve(REPO_ROOT, 'scripts/check-skill-drift.sh'))) {
    const r = run('bash', ['scripts/check-skill-drift.sh']);
    if (r.exitCode !== 0) die('❌ skill drift check failed', r);
    emit(r);
  }
}

// ── 3b-bis. The project's record (consumer, P2 C2) ───────────────────────────
// getff's install records which of its checks it ran green (`armed`) and which not (`not-armed`,
// with the reason) in the aif:project-checks block of .ai-factory/tool-decisions.md, and ships
// scripts/run-armed.sh to read it. Consumer gates go through that script, so a check red on the
// project's existing code at install never blocks a push; this probe runs each not-armed check
// without blocking and arms the ones that now exit 0 — from the next push on they block. The flip
// goes to a per-clone sidecar in the git dir (no dirty tree); the shipped pre-commit folds it into
// the record and stages it, so it rides the next commit. run-armed.sh bounds each probed command
// (GETFF_PROBE_TIMEOUT_S, 120 s); the whole probe is bounded here as well, and running over the
// bound is said and never blocks the push — only an unreadable record (exit 2) does.
// A project installed before the record has no run-armed.sh: its gates run as they always did.
const RUN_ARMED = 'scripts/run-armed.sh';
// PREPUSH_ARMED_PROBE_TIMEOUT_MS overrides the 600 s; anything but a positive integer keeps it.
function armedProbeTimeoutMs(env: NodeJS.ProcessEnv = process.env): number {
  const raw = env['PREPUSH_ARMED_PROBE_TIMEOUT_MS']?.trim() ?? '';
  return /^[1-9]\d*$/.test(raw) ? Number(raw) : 600_000;
}

// The generated-rule mutation section's own budget (N6). The runner starts one probe process per rule
// (about a second each) and may install getff's generator toolchain first, bounded by npm's fetch
// retries; 300 s holds both with room. PREPUSH_MUTATION_TIMEOUT_MS overrides it; anything but a
// positive integer keeps it.
function mutationBudgetMs(env: NodeJS.ProcessEnv = process.env): number {
  const raw = env['PREPUSH_MUTATION_TIMEOUT_MS']?.trim() ?? '';
  return /^[1-9]\d*$/.test(raw) ? Number(raw) : 300_000;
}

/** Run a consumer gate script through the project's record when the project has one. */
function consumerGate(script: string): CheckResult {
  return existsSync(resolve(REPO_ROOT, RUN_ARMED))
    ? run('bash', [RUN_ARMED, 'bash', script])
    : run('bash', [script]);
}

/**
 * A section that reads the project's OWN files (its workflows, its Markdown) goes through the
 * record like a consumer gate: on a consumer layout with run-armed.sh and <script>, run <script>
 * through it and return true — «not armed» is printed, and only an armed red blocks. <script>
 * re-enters this hook with GETFF_SECTION_DIRECT=1 to run the section's own body, so that call, the
 * framework repo and a project installed before the record return false and run the body as before.
 * Measured before this (P2, advisor, the P6 blocker class): a project's own `npm install -g cowsay`
 * workflow, and one broken link in its own docs on a first push to a new remote, each turned a push
 * that was green before the install red.
 */
function recordGoverned(
  ctx: SectionCtx,
  script: string,
  failMsg: string,
): boolean {
  if (ctx.isFrameworkRepo || process.env['GETFF_SECTION_DIRECT'] === '1')
    return false;
  if (
    !existsSync(resolve(REPO_ROOT, RUN_ARMED)) ||
    !existsSync(resolve(REPO_ROOT, script))
  )
    return false;
  const r = consumerGate(script);
  if (r.exitCode !== 0) die(failMsg, r);
  emit(r);
  return true;
}

function armedProbeSection(): void {
  if (!existsSync(resolve(REPO_ROOT, RUN_ARMED))) return;
  const timeoutMs = armedProbeTimeoutMs();
  const r = runCheck('bash', [RUN_ARMED, '--probe'], { cwd: REPO_ROOT, timeoutMs });
  if (r.timedOut) {
    process.stdout.write(
      `· armed-probe: skipped — over ${timeoutMs / 1000} s; the not-armed checks stay as they are (not blocking)\n`,
    );
    return;
  }
  // Exit 2 = no readable record: every channel that reads it is blind — block, loudly.
  if (r.exitCode !== 0)
    die('❌ the project-checks record could not be read', r);
  emit(r);
}

// ── 3c. Rule-glob liveness (consumer, universalization-fix-s2) ───────────────
// Shipped consumer gate (install.sh → scripts/check-rule-globs.sh): FAILS if an
// ACTIVE custom ESLint rule's globs match zero source files (silently-inert rule —
// the worst failure for a "no check → no rule" framework). The script lives at
// scripts/ only in a CONSUMER repo (in the maintainer repo it is at
// packages/core/audit-self/), hence owner=consumer.
function ruleGlobsSection(): void {
  if (existsSync(resolve(REPO_ROOT, 'scripts/check-rule-globs.sh'))) {
    const r = consumerGate('scripts/check-rule-globs.sh');
    if (r.exitCode !== 0) die('❌ rule-glob liveness check failed', r);
    emit(r);
  }
}

// ── 3c-bis. worktree node_modules provisioning (maintainer, incident 2026-07-23) ──────
// Self-healing preflight. A worktree created outside `claude -w` — the desktop app, an agent
// container, a hand-run `git worktree add` — never runs .claude/hooks/worktree-setup.sh, so it
// starts with no node_modules symlinks. Two concrete consequences downstream in THIS very hook:
// packages/core/node_modules then resolves to the wrong layer and `build-synth-bundle.sh --check`
// false-fails with "synth-bundle drift" (incident 2026-07-02); and the principles section below
// runs vitest, which materialises node_modules/.vite — after which the path exists and NO channel
// can ever provision the worktree again (32 of 125 worktrees were already in that state).
//
// It therefore runs FIRST (position 0 in ALL_SECTIONS — composeSections() is order-preserving)
// so the symlinks land BEFORE vitest can plant the cache that would freeze them out.
//
// Heals rather than blocks: the write is a gitignored symlink — or, when the worktree's lock
// diverges from the primary's installed tree, a real install into the worktree's own
// node_modules — and the shared helper refuses any path holding a real install. Blocks ONLY
// when healing is impossible (the primary has no node_modules, or the real install failed),
// and then the helper names the exact remediation. Per the operator
// directive — worktree symlink provisioning is a blocking check of the setup hook, not a manual
// habit — and .claude/rules/attention-is-not-a-mechanism.md §1 (a gate, not a warning nobody reads).
function worktreeProvisioningSection(): void {
  const helper = resolve(REPO_ROOT, 'scripts/worktree-node-modules.sh');
  // A worktree's .git is a FILE; the primary's is a directory. No git call needed.
  if (!existsSync(helper) || !statSync(resolve(REPO_ROOT, '.git')).isFile())
    return;

  // --check exit 3 = this worktree's lock diverges from the primary's INSTALLED tree, so a link
  // would serve the wrong dependencies (incident 2026-09-30: TS2307 on `oxlint/plugins-dev`
  // reading as a code red). --apply then performs a real install, never through a symlink.
  const checked = run('bash', [helper, '--check', REPO_ROOT]);
  if (checked.exitCode === 0) return;

  // A lock-diverged worktree gets a real install (minutes of network on a cold cache), which
  // the 120 s default cap of run() would cut off mid-install.
  const applied = runCheck('bash', [helper, '--apply', REPO_ROOT], {
    cwd: REPO_ROOT,
    timeoutMs: 15 * 60_000,
  });
  if (applied.exitCode !== 0) {
    die(
      '❌ this worktree cannot be provisioned automatically — the helper output below names the cause\n' +
        '   and the exact commands (typically: `npm install` in the primary checkout, or the real-install\n' +
        '   commands for a lock-diverged worktree).',
      applied,
    );
  }
  process.stdout.write(
    checked.exitCode === 3
      ? '✓ worktree node_modules installed for real (its lock diverges from the primary checkout)\n'
      : '✓ worktree node_modules provisioned (symlinks were missing — healed before the test sections)\n',
  );
}

// ── 3c-ter. worktree hooks path (maintainer, incident 2026-09-30, #1983) ─────────────────
// The desktop app pins every worktree's core.hooksPath to `<primary>/.husky`, so git ran the
// primary checkout's hook files — 457 commits stale — and a pre-commit check never fired in a
// worktree. The `.husky/*` self-delegate block is the durable fix; this section covers a
// foreign copy that predates it. It lives here because pre-push.ts is the one hook code path
// that always runs from THIS worktree. Heals (a per-worktree config write no other checkout
// reads) rather than blocks; blocks only when the write is impossible. Logic and paired
// negatives: checks/hooks-path.ts + its test.
function hooksPathSection(): void {
  const r = ensureOwnHooks(REPO_ROOT);
  if (r.status === 'failed') {
    die(
      `❌ git runs this worktree's hooks from ${r.dir}, whose ${r.stale.join(', ')} are not this\n` +
        '   worktree\'s and do not delegate to it — their checks silently skipped your commits.\n' +
        `   Repair failed: ${r.detail}\n` +
        '   Fix: `git config extensions.worktreeConfig true && git config --worktree core.hooksPath .husky`',
    );
  }
  if (r.status === 'unknown') {
    process.stdout.write(
      '⊝ hooks-path: git could not name the hooks dir (git < 2.31?) — foreign-hook check not run\n',
    );
  }
  if (r.status === 'healed') {
    process.stdout.write(
      `✓ core.hooksPath repointed to this worktree's .husky (was ${r.dir}; stale: ${r.stale.join(', ')}).\n` +
        '  Commits made before this push were checked by those foreign hooks — re-check them if in doubt.\n',
    );
  }
}

// ── 3d. lint-staged binary resolution (consumer, universalization-fix-s2) ────
// Shipped consumer gate (install.sh → scripts/check-lintstaged-resolves.sh): FAILS
// if a lint-staged command's binary cannot resolve in the consumer's layout (e.g. a
// pnpm monorepo where the per-package eslint is not on the root .bin) before the
// first blocked commit. Consumer-only script → owner=consumer.
function lintStagedResolvesSection(): void {
  if (existsSync(resolve(REPO_ROOT, 'scripts/check-lintstaged-resolves.sh'))) {
    const r = consumerGate('scripts/check-lintstaged-resolves.sh');
    if (r.exitCode !== 0) die('❌ lint-staged resolution check failed', r);
    emit(r);
  }
}

/**
 * Rule-test sidecar SHAPE validation — the S2 loader contract, in-process.
 *
 * Returns `null` when the file at `path` is valid rule-test material, or the first
 * violation reason otherwise. Mirrors `validateRuleTestsSidecar`
 * (packages/core/synthesizer/rule-tests-sidecar.ts) — that module is NOT shipped to
 * consumers, so the contract is re-implemented here rather than imported.
 *
 * Parse-only was insufficient: a `badd` typo or an empty `bad[]` is valid JSON but
 * yields zero samples, and the firing runner would then end green. This RED's the arm
 * even when the runner is bypassed (and needs no lane tool, since it is pure JS).
 *
 * Ledger S-1: this used to be the same ~20 lines embedded in a template string and run
 * per sidecar via `node -e`. In that form it was invisible to tsc, eslint, prettier and
 * vitest — an `Array.isarray` typo would have shipped to consumers and surfaced only as
 * a runtime crash on their push — and it spawned one extra node process per sidecar.
 * As a typed function it is checked by the same toolchain as the rest of this hook, and
 * the error strings (asserted by pre-push.consumer-layout.test.ts) are unchanged.
 */
function validateSidecarShape(path: string): string | null {
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(path, 'utf8'));
  } catch (e) {
    return `not valid JSON — ${(e as Error).message}`;
  }
  if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed))
    return 'top level must be an object keyed by ruleId';
  for (const [id, entry] of Object.entries(parsed as Record<string, unknown>)) {
    if (typeof entry !== 'object' || entry === null || Array.isArray(entry))
      return `entry "${id}" must be an object { bad: string[], good: string[] }`;
    const sample = entry as Record<string, unknown>;
    for (const k of Object.keys(sample))
      if (k !== 'bad' && k !== 'good')
        return `entry "${id}" has an unexpected key "${k}" (only "bad" and "good" are allowed)`;
    for (const f of ['bad', 'good'] as const) {
      if (!(f in sample)) return `entry "${id}" is missing "${f}"`;
      const v = sample[f];
      if (!Array.isArray(v))
        return `entry "${id}" field "${f}" must be an array of code samples`;
      if (v.length === 0)
        return `entry "${id}" field "${f}" must be a non-empty array (${
          f === 'bad'
            ? 'no violating sample = nothing fires'
            : 'no clean counter-sample = over-firing unproven'
        })`;
      for (const x of v)
        if (typeof x !== 'string' || x.length === 0)
          return `entry "${id}" field "${f}" each sample must be a non-empty string`;
    }
  }
  return null;
}

// ── 3d2. Generated rule-material firing (consumer, rule-tests-surface S5) ─────
// Standing consumer channel for the hash-exempt rule-test material a repair touches (spec §2):
// without it a skipped/theatred /rule-tests run leaves broken material failing at NO channel
// (`#hope-as-gate`, attention-is-not-a-mechanism.md §1). Three guarded arms, all owner:consumer —
// the runners live at scripts/ in a consumer repo (framework source packages/core/synthesizer/):
//   (a) npm mutation — if the generated-rules manifest exists, run the delivered mutation runner.
//       run-generated-rule-mutation.sh die()s exit 2 when the manifest or tsx/eslint are
//       unresolvable; the arm PRE-CHECKS tsx and converts any exit-2 into a LOUD SKIP
//       (never a push-blocking die, never a silent pass — D-S5-guards).
//   (b) astgrep/ruff firing — for each backend whose S2 sidecar (.ai-factory/rule-tests/<b>.json)
//       exists AND whose lane tool is present, fire the samples in single-rule isolation via the
//       delivered firing runner. Tool absent → LOUD DEGRADE skip; runner exit 1 (broken material)
//       → die (RED). The section does the tool-presence gating (requireTool warn-skip idiom).
//   (c) cargo — OPT-IN only (GETFF_PREPUSH_CARGO_FIRE=1; `cargo clippy` compiles on every push);
//       default OFF → loud one-line skip. Recorded home for the toggle: agents/rule-test-author.md.
function generatedRuleMaterialSection(): void {
  // scripts/<name> in a consumer, packages/core/synthesizer/<name> in the framework repo.
  const resolveRunner = (name: string): string | null => {
    const consumer = resolve(REPO_ROOT, `scripts/${name}`);
    if (existsSync(consumer)) return consumer;
    const framework = resolve(REPO_ROOT, `packages/core/synthesizer/${name}`);
    return existsSync(framework) ? framework : null;
  };
  // Mirror the mutation script's own tsx resolution (repo-local node_modules/.bin) so the pre-check
  // matches what would make the script die() exit 2 — deterministic, no spawn. (ESLint is not checked:
  // the script provisions getff's generator toolchain itself when the project has none.)
  const binResolvable = (bin: string): boolean =>
    existsSync(resolve(REPO_ROOT, `node_modules/.bin/${bin}`)) ||
    existsSync(resolve(REPO_ROOT, `packages/core/node_modules/.bin/${bin}`));
  // Lane tool present? (astgrep: ast-grep|sg; ruff: ruff|uvx; cargo: cargo) — mirrors the runner.
  const toolPresent = (backend: string): boolean => {
    if (backend === 'astgrep')
      return (
        !run('ast-grep', ['--version']).notFound ||
        !run('sg', ['--version']).notFound
      );
    if (backend === 'ruff')
      return (
        !run('ruff', ['--version']).notFound ||
        !run('uvx', ['--version']).notFound
      );
    return !run('cargo', ['--version']).notFound;
  };

  // ── (a) npm mutation lane ──
  const manifest = resolve(
    REPO_ROOT,
    '.ai-factory/synthesizer-output/rules-manifest-additions.json',
  );
  if (existsSync(manifest)) {
    const runner = resolveRunner('run-generated-rule-mutation.sh');
    if (!runner) {
      process.stdout.write(
        '⚠ DEGRADED: generated-rules manifest present but run-generated-rule-mutation.sh not delivered — mutation check SKIPPED (a skipped check is NOT green).\n',
      );
    } else if (!binResolvable('tsx')) {
      // ESLint is not required from the project: the runner uses getff's rule-generator toolchain when the
      // project has no ESLint + typescript-eslint (an oxlint project), installing it in node_modules/.cache.
      process.stdout.write(
        '⚠ DEGRADED: tsx not resolvable — generated-rule mutation check SKIPPED (run npm install; a skipped check is NOT green).\n',
      );
    } else {
      // P6 run 2 N1 (2026-09-30): the consumer's copy goes through the project's record like every other
      // check getff adds (consumerGate → scripts/run-armed.sh): the install runs it once on the material it
      // generated and arms it only if it exits 0, so a check red or unable to run at install never blocks a
      // push — once the project-checks record lists `bash scripts/run-generated-rule-mutation.sh` (the record's
      // arm pass reads GEN_MUT_RC, exported by 80-rule-bootstrap.sh). A command the record does not list is
      // run by run-armed.sh, so before that entry exists a red check still blocks. The script finds the
      // manifest from its git toplevel. The framework's own copy runs as before.
      // P6 run 3 N6: the section has its own budget (mutationBudgetMs). run-armed skips a not-armed check at
      // once, so a consumer run that reaches it is a check that ran: over the budget is a red, not a skip.
      const consumer = runner === resolve(REPO_ROOT, 'scripts/run-generated-rule-mutation.sh');
      const timeoutMs = mutationBudgetMs();
      const r = consumer
        ? existsSync(resolve(REPO_ROOT, RUN_ARMED))
          ? runCheck('bash', [RUN_ARMED, 'bash', 'scripts/run-generated-rule-mutation.sh'], { cwd: REPO_ROOT, timeoutMs })
          : runCheck('bash', ['scripts/run-generated-rule-mutation.sh'], { cwd: REPO_ROOT, timeoutMs })
        : runCheck('bash', [runner, manifest], { cwd: REPO_ROOT, timeoutMs });
      if (consumer && r.timedOut) {
        die(
          `❌ generated-rule mutation check ran over its budget (${timeoutMs / 1000} s) — NOT green. ` +
            'Set PREPUSH_MUTATION_TIMEOUT_MS higher if the machine is slow; a check that did not finish did not pass',
          r,
        );
      } else if (r.notFound || r.timedOut || r.exitCode === 127) {
        // ENV failure (bash/runner missing or hung), NOT broken material → loud skip, never die.
        process.stdout.write(
          `⚠ DEGRADED: generated-rule mutation runner did not execute (${r.timedOut ? 'timed out' : 'not runnable'}) — SKIPPED (a skipped check is NOT green).\n`,
        );
      } else if (r.exitCode === 2) {
        // An unresolvable precondition → loud skip, never block the push. Exit 2 comes from the runner (its
        // inputs or toolchain) or, on a consumer, from run-armed.sh itself (no readable record); the line
        // names the exit only, and the check's own stderr, which names the cause, follows it.
        process.stdout.write(
          '⚠ DEGRADED: generated-rule mutation check exited 2 (it could not run; the reason follows) — SKIPPED (a skipped check is NOT green).\n',
        );
        emit(r);
      } else if (r.exitCode !== 0) {
        die(
          '❌ generated-rule mutation check failed — npm negative-test material is selector-blind',
          r,
        );
      } else {
        emit(r);
      }
    }
  }

  // ── (b/c) sidecar firing lanes ──
  const firingRunner = resolveRunner('run-rule-tests-firing.sh');
  for (const backend of ['astgrep', 'ruff', 'cargo']) {
    const sidecar = resolve(
      REPO_ROOT,
      `.ai-factory/rule-tests/${backend}.json`,
    );
    if (!existsSync(sidecar)) continue;
    // BLOCKER fix: a malformed OR mis-shaped sidecar is BROKEN MATERIAL, not an absence — it must
    // RED regardless of whether the lane tool is installed (the runner would otherwise coerce a
    // typo'd/empty field to zero samples and end green). Runs in-process — no lane tool, and
    // (since ledger S-1) no spawned node either.
    const shapeError = validateSidecarShape(sidecar);
    if (shapeError !== null) {
      die(
        `❌ ${backend} rule-test sidecar is not valid rule-test material — broken material (.ai-factory/rule-tests/${backend}.json)\n   ${shapeError}`,
      );
    }
    if (
      backend === 'cargo' &&
      process.env['GETFF_PREPUSH_CARGO_FIRE'] !== '1'
    ) {
      process.stdout.write(
        // Unified wording with the runner (run-rule-tests-firing.sh) so drift breaks a test.
        '⚠ cargo firing arm is opt-in (compile cost) — set GETFF_PREPUSH_CARGO_FIRE=1 to enable; a skipped check is NOT green.\n',
      );
      continue;
    }
    if (!firingRunner) {
      process.stdout.write(
        `⚠ DEGRADED: ${backend} sidecar present but run-rule-tests-firing.sh not delivered — firing SKIPPED (a skipped check is NOT green).\n`,
      );
      continue;
    }
    if (!toolPresent(backend)) {
      // Tool-absence loud skip (requireTool warn-skip idiom family) — never a die, never silent.
      process.stdout.write(
        `⚠ DEGRADED: ${backend} lane tool not found — rule-test firing SKIPPED (a skipped check is NOT green).\n`,
      );
      continue;
    }
    const r = run('bash', [firingRunner, REPO_ROOT, backend]);
    if (r.notFound || r.timedOut || r.exitCode === 127) {
      // ENV failure (bash/runner missing or hung), NOT broken material → loud skip, never die.
      process.stdout.write(
        `⚠ DEGRADED: ${backend} firing runner did not execute (${r.timedOut ? 'timed out' : 'not runnable'}) — SKIPPED (a skipped check is NOT green).\n`,
      );
      continue;
    }
    if (r.exitCode !== 0) {
      die(
        `❌ ${backend} rule-test firing failed — broken sidecar material (a bad[] sample did not fire, or a good[] sample over-fired)`,
        r,
      );
    }
    emit(r);
  }
}

// ── 3e. Kickoff portability (maintainer, D5) ─────────────────────────────────
// In-flight kickoffs must be git-tracked (SSOT #116). The script lives at
// packages/core/audit-self/ only in the maintainer repo → owner=maintainer.
function kickoffPortabilitySection(): void {
  if (
    existsSync(
      resolve(
        REPO_ROOT,
        'packages/core/audit-self/check-kickoff-portability.sh',
      ),
    )
  ) {
    const r = run('bash', [
      'packages/core/audit-self/check-kickoff-portability.sh',
    ]);
    if (r.exitCode !== 0) die('❌ kickoff-portability check failed', r);
    emit(r);
  }
}

// ── 3f. Synth-bundle drift + functional smoke test (maintainer, #755) ────────
// synth-and-wire.ts is precompiled into a zero-runtime-dep .mjs (esbuild); the
// committed bundle must stay in sync with the .ts source. scripts/build-synth-bundle.sh
// exists in the maintainer repo only → owner=maintainer.
// exit 2 = esbuild absent (NODE_ENV=production skips devDeps) → skip, not fail.
// exit 1 = real drift → fail.
function synthBundleSection(): void {
  if (existsSync(resolve(REPO_ROOT, 'scripts/build-synth-bundle.sh'))) {
    const r = run('bash', ['scripts/build-synth-bundle.sh', '--check']);
    if (r.exitCode === 2) {
      process.stderr.write(
        '⚠️  synth-bundle drift gate skipped — esbuild not installed' +
          ' (run: NODE_ENV=development npm install --include=dev)\n',
      );
    } else if (r.exitCode !== 0) {
      die(
        '❌ synth-bundle drift detected — run: bash scripts/build-synth-bundle.sh',
        r,
      );
    } else {
      emit(r);
      // Functional smoke test: run the bundle zero-dep to prove it synthesizes real
      // rules (not just that bytes match a rebuilt-but-still-broken source).
      // AIF_SYNTH_PKG_ROOT overrides the four import.meta.url anchors that break
      // when esbuild collapses all modules into a single file (#755 anchor fix).
      const bundlePath = resolve(
        REPO_ROOT,
        'packages/core/install/synth-and-wire.bundle.mjs',
      );
      if (existsSync(bundlePath)) {
        const smoke = runCheck(
          'node',
          [
            bundlePath,
            '--stack',
            'react-next',
            '--path',
            '/tmp/no-eslint-config-smoke.mjs',
            '--dry-run',
          ],
          {
            cwd: REPO_ROOT,
            env: {
              ...process.env,
              AIF_SYNTH_PKG_ROOT: resolve(REPO_ROOT, 'packages/core'),
            },
          },
        );
        if (smoke.exitCode !== 0) {
          die(
            '❌ synth-bundle smoke test failed — bundle crashed (anchor break or runtime error)',
            smoke,
          );
        }
        if (smoke.stdout.includes('emitted no rules')) {
          die(
            '❌ synth-bundle smoke test: synthesis emitted no rules — anchor break still present',
            smoke,
          );
        }
        emit(smoke);
      }
    }
  }
}

// ── 3f'. Runtime-bundle drift (maintainer, 2026-09-28) ───────────────────────
// This hook and the rule generator ship to consumers as prebuilt zero-dependency .mjs bundles
// (scripts/build-runtime-bundles.mjs) that plain `node` runs; each committed bundle must stay in
// sync with its .ts source — a push that edits this file without rebuilding would ship the
// previous hook. The builder exists in the maintainer repo only → owner=maintainer.
// exit 2 = esbuild absent → skip, not fail (the synthBundleSection contract above).
function runtimeBundlesSection(): void {
  if (!existsSync(resolve(REPO_ROOT, 'scripts/build-runtime-bundles.mjs')))
    return;
  const r = run('node', ['scripts/build-runtime-bundles.mjs', '--check']);
  if (r.exitCode === 2) {
    process.stderr.write(
      '⚠️  runtime-bundle drift gate skipped — esbuild not installed' +
        ' (run: NODE_ENV=development npm install --include=dev)\n',
    );
  } else if (r.exitCode !== 0) {
    die(
      '❌ runtime-bundle drift detected — run: node scripts/build-runtime-bundles.mjs',
      r,
    );
  } else {
    emit(r);
  }
}

// ── 3g. Shipped-rule compiled-artifact drift + orphan gate (maintainer, #752/#990) ──
// Committed eslint-rule .mjs/.d.ts must match a fresh recompile of their .ts
// sources, and every artifact must still HAVE a source (orphan walk — deleting
// a rule source must not leave its compiled output shipping silently). Owner =
// maintainer: the build script + rule .ts sources live in the framework repo only
// (consumers receive compiled .mjs per #752); the existsSync guard stays as
// belt-and-suspenders on top of owner routing. exit 2 = tsc absent → skip, not fail.
//
// CHANGE-SCOPED since 2026-09-06 (ledger F-1). `--check` recompiles every rule source
// with a COLD tsc — six spawns, measured 4.07 s wall / 8.0 s CPU — and it ran on every
// framework push, docs-only ones included. The gate can only go RED when this push
// touches an eslint-rule source, its compiled artifact, or the build script itself, so
// that is exactly when it now runs. The predicate matches ANY `*/eslint-rules/*` path
// (not a hard-coded copy of the script's RULE_DIRS list), so a rule directory added to
// a future preset is covered without editing this hook.
//
// Deletions are IN scope (`--diff-filter` includes D): deleting a rule source is the
// exact input the orphan walk exists to catch. An unresolvable base ⇒ the push cannot
// be scoped ⇒ the gate runs in full — narrowing must never be the silent branch.
function shippedRuleDriftSection(ctx: SectionCtx): void {
  if (!existsSync(resolve(REPO_ROOT, 'scripts/build-shipped-eslint-rules.sh')))
    return;
  if (ctx.rb.base !== null) {
    const touched = getChangedFiles(ctx.rb.base, 'ACMRD', ctx.rb.head).some(
      (f) =>
        f.includes('/eslint-rules/') ||
        f === 'scripts/build-shipped-eslint-rules.sh',
    );
    if (!touched) return;
  }
  const r = run('bash', ['scripts/build-shipped-eslint-rules.sh', '--check']);
  if (r.exitCode === 2) {
    process.stderr.write(
      '⚠️  shipped-rule drift gate skipped — tsc not installed (run: npm install at repo root)\n',
    );
  } else if (r.exitCode !== 0) {
    die(
      '❌ shipped-rule drift/orphan detected — run: bash scripts/build-shipped-eslint-rules.sh (and delete orphaned .mjs/.d.ts)',
      r,
    );
  } else {
    emit(r);
  }
}

// ── 3h. Generated-payload drift (maintainer, OBS8) ───────────────────────────
// Two committed generated artefacts had no gate before CI, and both went red on
// real PRs in the #1851/#1852/#1853 sequence:
//
//   packages/getff/MANIFEST.sha256          (scripts/build-getff-dist.sh)
//   tests/install-sh/baselines/**.fingerprint (tests/install-sh/snapshot.sh)
//
// The CI cells that catch them are a full re-assembly and a full install matrix —
// minutes, and on #1853 a red shard C plus a merge-forward. Both defects are
// detectable from hashes alone, at O(changed files), with no re-assembly and no
// install, which is what this section does.
//
// Arm A — manifest membership + hash, for CHANGED payload paths only. A modified
// payload file's manifest row must carry sha256 of what is on disk; an added one
// must have a row; a deleted one must not. That is the complete statement of
// `--check` restricted to this push's diff, and it is the only part of `--check`
// this push can have broken.
//
// Arm B — baseline staleness by PRE-IMAGE hash, with a path-aware stale
// verdict. The installer copies most payload files verbatim, so the bytes a
// fingerprint recorded are the bytes the repo held at the base commit. A push
// demands re-capture only where it replaced bytes the baselines still describe:
// the changed path's OWN row records the pre-image and its resolved bytes moved
// on, or NO recorded home still carries the pre-image. Membership stays by hash
// — source path and consumer destination differ (`templates/…` →
// `.ai-factory/…`) — but flat membership alone flagged two dead-end classes on
// the agents-canonical branch (measured 2026-10-06): byte-identical re-homes
// (61 paths — the old path became a link to the identical canonical file) and
// compatibility entries left at re-homed paths (10 more — frontmatter + pointer
// stub while the canonical row keeps the old bytes). In both, every recorded
// home still carries the recorded bytes, so re-capture rewrites the same
// fingerprint and the flag could never clear. Files the installer TRANSFORMS
// still never match and remain the CI snapshot cell's gate — a deterministic
// channel, not attention (.claude/rules/attention-is-not-a-mechanism.md §1).
//
// Fingerprints are read at HEAD: a push that also re-captures them has already
// removed the old hash, so re-blessing needs no escape token.
//
// Owner = maintainer by both routing and an existsSync guard: neither artefact is
// in install.sh's consumer copy-list. An unresolvable base means the push cannot be
// scoped, so arm A falls back to the full `--check` and arm B — which has no
// pre-image to hash — cedes to the CI cell.
type PayloadChange = { status: 'A' | 'M' | 'D'; path: string };

function payloadChanges(base: string, head: string): PayloadChange[] {
  const out = runCheck('git', [
    'diff',
    '--name-status',
    `${base}..${head}`,
  ]).stdout;
  const entries: PayloadChange[] = [];
  for (const line of out.split('\n')) {
    if (!line.trim()) continue;
    const cols = line.split('\t');
    const code = cols[0] ?? '';
    // A rename is a delete of the old path and an add of the new one — both are
    // manifest-relevant, and collapsing them to one entry would miss the orphan.
    if (code.startsWith('R') || code.startsWith('C')) {
      if (cols[1]) entries.push({ status: 'D', path: cols[1] });
      if (cols[2]) entries.push({ status: 'A', path: cols[2] });
    } else if (cols[1]) {
      const status = code.startsWith('D')
        ? 'D'
        : code.startsWith('A')
          ? 'A'
          : 'M';
      entries.push({ status, path: cols[1] });
    }
  }
  return entries;
}

/** sha256 of raw bytes — never of a decoded string, so a payload file that is not
 *  valid UTF-8 hashes the same here as it does in the two generators. */
function sha256Bytes(buf: Buffer): string {
  return createHash('sha256').update(buf).digest('hex');
}

function payloadDriftSection(ctx: SectionCtx): void {
  const manifestPath = resolve(REPO_ROOT, 'packages/getff/MANIFEST.sha256');
  const baselineDir = resolve(REPO_ROOT, 'tests/install-sh/baselines');
  const lister = resolve(REPO_ROOT, 'scripts/build-getff-dist.sh');
  const hasManifest = existsSync(manifestPath) && existsSync(lister);
  const hasBaselines = existsSync(baselineDir);
  if (!hasManifest && !hasBaselines) return;

  if (ctx.rb.base === null) {
    if (hasManifest) {
      const r = run('bash', ['scripts/build-getff-dist.sh', '--check']);
      if (r.exitCode !== 0)
        die(
          '❌ getff-dist payload drift — run: bash scripts/build-getff-dist.sh',
          r,
        );
      emit(r);
    }
    return;
  }

  const changes = payloadChanges(ctx.rb.base, ctx.rb.head);
  const problems: string[] = [];

  // ── arm A ──
  let judged = 0;
  if (hasManifest) {
    const listed = run('bash', [
      'scripts/build-getff-dist.sh',
      '--list-payload',
    ]);
    const roots = listed.stdout
      .split('\n')
      .map((s) => s.trim())
      .filter(Boolean);
    const inPayload = (p: string): boolean =>
      roots.some((root) => p === root || p.startsWith(`${root}/`));
    const manifest = new Map<string, string>();
    for (const line of readFileSync(manifestPath, 'utf8').split('\n')) {
      const m = /^([0-9a-f]{64})\s\s?(.+)$/.exec(line.trim());
      if (m?.[1] && m[2]) manifest.set(m[2], m[1]);
    }
    for (const { status, path } of changes) {
      if (!inPayload(path)) continue;
      judged += 1;
      const recorded = manifest.get(path);
      if (status === 'D') {
        if (recorded !== undefined)
          problems.push(`  ${path} — deleted, still listed in MANIFEST.sha256`);
        continue;
      }
      if (recorded === undefined) {
        problems.push(`  ${path} — shipped, missing from MANIFEST.sha256`);
        continue;
      }
      const abs = resolve(REPO_ROOT, path);
      if (!existsSync(abs)) continue; // deleted in the worktree after the commit
      if (sha256Bytes(readFileSync(abs)) !== recorded)
        problems.push(
          `  ${path} — content differs from its MANIFEST.sha256 row`,
        );
    }
    if (problems.length)
      die(
        '❌ getff-dist payload drift — packages/getff/MANIFEST.sha256 does not describe this push:\n' +
          problems.join('\n') +
          '\n       Re-run: bash scripts/build-getff-dist.sh',
      );
  }

  // ── arm B ──
  let fingerprints = 0;
  if (hasBaselines) {
    const recordedHomes = new Map<string, string[]>();
    const walk = (dir: string): void => {
      for (const name of readdirSync(dir)) {
        const abs = `${dir}/${name}`;
        if (statSync(abs).isDirectory()) {
          walk(abs);
          continue;
        }
        if (!name.endsWith('.fingerprint')) continue;
        fingerprints += 1;
        for (const line of readFileSync(abs, 'utf8').split('\n')) {
          const m = /^([0-9a-f]{64})\s+(.+)$/.exec(line.trim());
          if (m?.[1] && m[2]) {
            const homes = recordedHomes.get(m[1]);
            if (homes) homes.push(m[2]);
            else recordedHomes.set(m[1], [m[2]]);
          }
        }
      }
    };
    walk(baselineDir);

    const hashAt = (p: string): string | undefined => {
      try {
        return sha256Bytes(readFileSync(resolve(REPO_ROOT, p)));
      } catch {
        return undefined; // absent/unreadable in the worktree
      }
    };
    // The installer's source mapping can deliver a slug from a sibling variant
    // directory (procedure_source's owner step: tool-bootstrapping installs from
    // .agents/procedures/tool-bootstrapping-consumer/), so the bytes a row
    // describes may live in-repo at a path OTHER than the recorded consumer
    // destination. The freshness exemption is tied to the TRACKED delivery
    // witness, not arbitrary retained bytes: a MANIFEST.sha256 row must record
    // the hash AND the assembled file at that row's path must still carry it.
    // A row alone (stale manifest) or bytes alone (unrelated/untracked leftover
    // under packages/getff) witness nothing — hashing the whole payload tree
    // let exactly those leftovers suppress a genuine stale verdict (2026-10-06
    // review F2, prepush-baseline-staleness cases F/G/H). Built lazily: only a
    // foreign-row candidate that failed the homes probe pays the parse.
    let manifestByHash: Map<string, string[]> | undefined;
    const payloadCarries = (hash: string): boolean => {
      if (!manifestByHash) {
        manifestByHash = new Map();
        let lines: string[];
        try {
          lines = readFileSync(manifestPath, 'utf8').split('\n');
        } catch {
          lines = []; // no assembled-manifest witness in this checkout
        }
        for (const line of lines) {
          const m = /^([0-9a-f]{64})\s\s?(.+)$/.exec(line.trim());
          if (!m?.[1] || !m[2]) continue;
          const recorded = manifestByHash.get(m[1]);
          const abs = resolve(REPO_ROOT, m[2]);
          if (recorded) recorded.push(abs);
          else manifestByHash.set(m[1], [abs]);
        }
      }
      const rows = manifestByHash.get(hash);
      if (!rows) return false;
      return rows.some((abs) => {
        try {
          return sha256Bytes(readFileSync(abs)) === hash;
        } catch {
          return false; // absent/unreadable — a row alone is not a witness
        }
      });
    };
    const stale: string[] = [];
    for (const { status, path } of changes) {
      if (status === 'A') continue; // no pre-image to have been installed
      const show = spawnSync('git', ['show', `${ctx.rb.base}:${path}`], {
        maxBuffer: 64 * 1024 * 1024,
      });
      if (show.status !== 0 || !show.stdout) continue;
      const preHash = sha256Bytes(show.stdout);
      const homes = recordedHomes.get(preHash);
      if (!homes) continue;
      // Stale only where re-capture would REWRITE a row. Own row records the
      // pre-image: stale iff this path's resolved bytes moved on. Hash lives
      // only under OTHER rows (re-home / compatibility-entry / consumer-split
      // class): stale iff no recorded home AND no delivery-payload file still
      // carries the bytes — conservative for the transformed-delivery class,
      // whose output exists only at install time.
      if (homes.includes(path)) {
        if (hashAt(path) === preHash) continue; // row still accurate
      } else if (
        homes.some((p) => hashAt(p) === preHash) ||
        payloadCarries(preHash)
      ) {
        continue; // the bytes live on in the delivery — install output unchanged
      }
      stale.push(`  ${path}`);
    }
    if (stale.length)
      die(
        '❌ stale install baselines — these changed files are still recorded in\n' +
          '   tests/install-sh/baselines by the bytes this push replaced:\n' +
          stale.join('\n') +
          '\n       Re-run: SNAPSHOT_MODE=capture bash tests/install-sh/snapshot.sh',
      );
  }

  process.stdout.write(
    `✓ payload drift: ${judged} changed payload file(s) match MANIFEST.sha256;` +
      ` ${fingerprints} install fingerprint(s) current\n`,
  );
}

// ── 4. Manifest render drift (maintainer) ────────────────────────────────────
// packages/core/render/ is maintainer-only (not in install.sh's consumer copy-list).
function manifestRenderSection(): void {
  if (existsSync(resolve(REPO_ROOT, 'packages/core/render/render-rules.ts'))) {
    const r = run('npx', [
      'tsx',
      'packages/core/render/render-rules.ts',
      '--check',
    ]);
    if (r.notFound) {
      die(
        '❌ npx not found. Install Node.js to enable manifest render drift check.',
      );
    }
    if (r.exitCode !== 0) die('❌ manifest render drift detected:', r);
    emit(r);
  }
}

// ── 4b. Rule-index render drift (maintainer, CTX Stage 1) ────────────────────
// .claude/rules/00-rule-index.md + the AGENTS.md `rule-index` fenced region must
// stay in sync with each rule's own header metadata. scripts/render-rule-index.mjs
// exists in the maintainer repo only → owner=maintainer.
function ruleIndexRenderSection(): void {
  if (existsSync(resolve(REPO_ROOT, 'scripts/render-rule-index.mjs'))) {
    const r = run('npx', ['tsx', 'scripts/render-rule-index.mjs', '--check']);
    if (r.notFound) {
      die(
        '❌ npx/tsx not found. Install Node.js + tsx to enable rule-index drift check.',
      );
    }
    if (r.exitCode !== 0) die('❌ rule-index drift detected:', r);
    emit(r);
  }
}

// ── 4c. Reference render drift (maintainer, getff-ai-site S0a / D29) ─────────
// docs/site/reference/*.json + the fenced family tables derive from the source
// populations (setup.d/, skills/, agents/, hooks, plugin/, templates, manifests).
// scripts/render-reference.mjs exists in the maintainer repo only → owner=maintainer.
function referenceRenderSection(): void {
  if (existsSync(resolve(REPO_ROOT, 'scripts/render-reference.mjs'))) {
    const r = run('npx', ['tsx', 'scripts/render-reference.mjs', '--check']);
    if (r.notFound) {
      die(
        '❌ npx/tsx not found. Install Node.js + tsx to enable reference drift check.',
      );
    }
    if (r.exitCode !== 0) die('❌ reference render drift detected:', r);
    emit(r);
  }
}

// ── 4d. Face-facts render drift (maintainer, getff-ai-site S0a / D42) ────────
// docs/site/face-facts.json derives from maturity.json + the §7 fact families
// (setup/install.sh/README flag lists, first-steps SSOT, the D29 family JSON,
// the live demo RenderOutcomes). scripts/render-face-facts.mjs exists in the
// maintainer repo only → owner=maintainer.
function faceFactsRenderSection(): void {
  if (existsSync(resolve(REPO_ROOT, 'scripts/render-face-facts.mjs'))) {
    const r = run('npx', ['tsx', 'scripts/render-face-facts.mjs', '--check']);
    if (r.notFound) {
      die(
        '❌ npx/tsx not found. Install Node.js + tsx to enable face-facts drift check.',
      );
    }
    if (r.exitCode !== 0) die('❌ face-facts render drift detected:', r);
    emit(r);
  }
}

// ── 4e. Docs refresh gate (maintainer, getff-ai-site S1 / R13) ───────────────
// D26 refresh-at-merge: over this push's range, `changed files ∩ cited paths` per
// docs/site page frontmatter must leave every affected page refreshed in-range or
// carrying `docs-refresh: deferred — <reason ≥20 chars>`. scripts/check-docs-refresh.mjs
// exists in the maintainer repo only → owner=maintainer. The range comes from the SAME
// base-resolution machinery every commit-scoped section uses (rb.base..rb.head) — the
// script takes it as an explicit argument so the CI caller (audit-self.yml docs-refresh,
// fetch-depth: 0) can hand it its own disjoint base..HEAD range and the drift falsifier
// can compare verdicts on the SAME range. A page without cited paths cannot be affected;
// `kind:` is never consulted (ref-gen.md:201 — that gate belongs to the reference
// generator). Plain-node ESM, zero deps — no tsx/npx resolution needed.
function docsRefreshSection(c: SectionCtx): void {
  if (existsSync(resolve(REPO_ROOT, 'scripts/check-docs-refresh.mjs'))) {
    if (c.rb.base === null) {
      warnSkip(
        'docs-refresh',
        'no PREPUSH_UPSTREAM_REF, no git stdin, no default branch',
      );
      return;
    }
    if (c.rb.head === Z40) {
      // `git push origin --delete <b>`: local_sha is all-zero, there is no head to gate —
      // the script would exit 2 on the bad object and die() would block the deletion.
      warnSkip('docs-refresh', 'branch deletion push — no head commit to gate');
      return;
    }
    // Gate what the branch introduces over the trunk, not the raw push range: a
    // merge-forward commit (git-conflict-merge-forward.md §2) pulls the trunk's own
    // changes into `rb.base..rb.head` (the new-branch base is the oldest new commit's
    // parent, an old trunk commit), and every page citing one of them would read as
    // unrefreshed. merge-base(trunk, head) is the range the CI caller and the sweep
    // evaluate; fall back to the push range only when no trunk resolves.
    const trunk = resolveDefaultBase();
    const mb = trunk ? run('git', ['merge-base', trunk, c.rb.head]) : null;
    const base =
      mb && mb.exitCode === 0 && mb.stdout.trim()
        ? mb.stdout.trim()
        : c.rb.base;
    const r = run('node', [
      'scripts/check-docs-refresh.mjs',
      `${base}..${c.rb.head}`,
    ]);
    if (r.notFound) {
      die(
        '❌ node not found. Install Node.js to enable the docs refresh gate.',
      );
    }
    if (r.exitCode === 2) {
      // Usage/git-fatal: a crashed gate must never read as clean.
      die('❌ docs refresh gate could not run:', r);
    }
    if (r.exitCode !== 0) die('❌ docs refresh gate failed:', r);
    emit(r);
  }
}

// ── 5. Principles meta-tests (maintainer, Phase 2) ───────────────────────────
// Sections 5–5d shell out to `npm --prefix packages/core run test:*`, needing
// packages/core/package.json + the meta-test suites — all maintainer-only.

/**
 * `path:line` citation drift — the WHOLE live-authority corpus, with the expensive arm
 * scoped to what this push could have broken.
 *
 * The corpus itself is `--corpus`, defined once inside the checker (LIVE_AUTHORITY_MD in
 * scripts/check-line-citations.mjs). It lived here until 2026-09-14; the CI backstop
 * below made it a two-consumer list, and keeping a copy in this file would have been the
 * `#sync-by-copy-paste` shape .claude/rules/dual-implementation-discipline.md §8 names —
 * a seventh directory added to one copy and not the other is a silent coverage hole, in
 * a section whose whole subject is silent coverage holes.
 *
 * A `path:NN` citation is a checkable claim about where an authority lives, and
 * until 2026-09-13 nothing checked it: lychee (§8) gates link EXISTENCE and cannot
 * see a line that still exists but now says something else. Census that day: 32 of
 * 87 resolvable citations across `.claude/rules/`, `.claude/skills/`, `agents/` and
 * `CLAUDE.md` had drifted, and cold review seats had already raised the class twice
 * (PR #1290, PR #1376) without it sticking — the `#warning-nobody-reads` shape of
 * .claude/rules/attention-is-not-a-mechanism.md §2. SSOT #274.
 *
 * pre-push and not earlier for the BLAME arm: it compares the cited line against
 * what it said in the commit that last touched the citing sentence, so an
 * uncommitted edit has no baseline and edit-time cannot reach it at all. The
 * BLANK-LANDING arm has no such dependency, and since 2026-09-14 it also runs at
 * ITS earliest channel: `.husky/pre-commit` invokes the same checker with
 * `--blank-only --in-corpus` over the staged paths, so the corpus the checker defines
 * is the one scope both channels use, and a citation wrong at birth is normally refused
 * at the commit that writes it.
 *
 * «Normally», not «always», and this section runs BOTH arms because of what the word
 * covers — five measured gaps in the earlier channel, not a belt-and-braces habit:
 * husky is absent for aif-container commits; `git commit --no-verify` skips the file;
 * `core.hooksPath` can resolve to a DIFFERENT checkout of that hook than the branch
 * being committed, so the running body may predate this block entirely (measured
 * 2026-09-14 in a `.claude/worktrees/` tree, where it was an absolute path into the
 * main clone and every section ran at that clone's version, this one included); the
 * hook short-circuits on an empty `--diff-filter=ACM` list, so a rename-ONLY commit
 * reaches none of its sections even though a moved doc can break a relative citation;
 * and the checker reads the working tree, not the index, so a defect staged and then
 * fixed on disk without staging survives the commit.
 *
 * The first four arrive here under ACMR over the push range. The fifth does NOT:
 * this section reads the working tree too, so the same unstaged fix hides the defect
 * at both channels, and it surfaces only when someone next touches that file from a
 * clean checkout. Declared, not papered over — the same treatment the checker's own
 * header gives its birth-wrong-on-a-non-blank-line residue. There is one scope
 * definition, not two: until 2026-09-22 the hook kept a hand copy of it that a parity arm
 * in `scripts/check-line-citations.test.sh` diffed, and that arm now pins that the copy
 * stays gone.
 *
 * Since 2026-09-22 the corpus also takes code comments (the checker's CODE_EXT_RE
 * population): the first sweep found 403 stale citations there, none of which any
 * channel had read.
 *
 * SCOPE (changed 2026-09-14). This section used to pass only the push's changed
 * corpus Markdown, and that had a structural hole the header above never justified:
 * a citation goes stale when the CITED file moves, and the cited file is almost never
 * among the changed Markdown — the citing document usually is not in the push at all.
 * Three PRs merged on 2026-09-14 repaired staleness this gate could not see (#1755;
 * #1761 + #1762; #1764), each found by a manual full-corpus run. #1764's two sites went
 * stale because #1763 moved an install block inside `setup.d/10-skills.sh` while
 * touching no corpus Markdown whatsoever, so no changed-Markdown scoping could ever
 * have reached it.
 *
 * The fix inverts the scoping instead of widening it. The whole corpus is passed every
 * push, and `--affected-by=<path>` names what the push changed; the checker then runs
 * the `git blame` arm only for a citation whose citing file OR cited target is among
 * them. Measured 2026-09-14 on the 103-file corpus: the unscoped sweep is 6.4s (119
 * resolvable citations, ~53ms of `git blame` + `git show` each), parse + resolve +
 * blank-landing is 0.12s, and over the last 60 first-parent commits 72% touch no cited
 * file at all (mean 1.33 affected citations, max 15 → ~0.9s worst case observed). Both
 * 2026-09-14 causing commits are caught: the probe flags 5 citations on #1763 and 3 on
 * #1755, naming exactly the sites #1764 and #1761 later repaired.
 *
 * What this still cannot reach is named rather than papered over: a push that bypasses
 * the hook, two branches where one moves a target while the other adds the citation,
 * and a branch base behind staging. Those are the CI backstop's — `citation-fullsweep`
 * in audit-self.yml runs the same script UNSCOPED over the same corpus on every PR,
 * every push to staging/main and every merge group. The split mirrors guard-liveness
 * v1 vs `guard-liveness-fullsweep.yml`: change-scoped at the earliest reachable
 * channel, full sweep as the last resort
 * (.claude/rules/rule-enforcement-channel-selection.md §3).
 *
 * `owner: 'maintainer'`: the checker is not in the install manifest, so on a
 * consumer layout this section would be an unconditional no-op. Declaring 'both'
 * would claim coverage that does not exist (`#hope-as-gate`,
 * .claude/rules/attention-is-not-a-mechanism.md §2).
 */
function lineCitationsSection(ctx: SectionCtx): void {
  const { rb } = ctx;
  if (rb.base === null) {
    warnSkip('§9', 'no resolvable base for the path:line citation check');
    return;
  }
  if (!existsSync(resolve(REPO_ROOT, 'scripts/check-line-citations.mjs')))
    return;
  // Every changed path, not just Markdown: `setup.d/10-skills.sh` is the shape that
  // motivated the rewrite, and restricting the affected set to Markdown would rebuild
  // the hole one level down.
  const changed = getChangedFiles(rb.base, 'ACMR', rb.head);
  if (changed.length === 0) return;
  const timeoutMs = lineCitationsTimeoutMs();
  const r = runCheck(
    'node',
    [
      'scripts/check-line-citations.mjs',
      '--check',
      '--corpus',
      ...changed.map((f) => `--affected-by=${f}`),
    ],
    { cwd: REPO_ROOT, timeoutMs },
  );
  if (r.notFound) return; // no node — the other node-dependent sections already die loudly
  // Checked before exitCode: a timeout synthesises exit 124, and routing it to the
  // «stale» message sent the operator hunting for citations that did not exist
  // (2026-09-28, load average ~108). Still fail-closed — an unfinished check is not green.
  if (r.timedOut) {
    die(
      // runCheck also reports an outside SIGTERM as timedOut, hence «or was terminated».
      `❌ path:line citation checker did not finish within ${timeoutMs / 1000} s ` +
        '(timed out or was terminated) — no citation was found stale.\n' +
        '   Usually machine load (the checker is ~1.5 s of CPU; the rest is waiting on\n' +
        '   git blame/show per affected citation). Retry when load drops, or raise\n' +
        '   PREPUSH_LINE_CITATIONS_TIMEOUT_MS (milliseconds) for this push.',
    );
  }
  if (r.exitCode !== 0) die('❌ stale `path:line` citation(s):', r);
  emit(r);
}

/**
 * Wall-clock cap for the citation checker. 600 s, not runCheck's 120 s default: the
 * checker's work is ~1.5 s of CPU and its wall time is scheduler wait on per-citation
 * git subprocesses — measured 12.4 s / 14.6 s at load average ~63, over 120 s twice at
 * ~108 (2026-09-28). A 120 s cap turned load into a blocked push without adding any
 * protection a longer cap lacks; the cap exists to stop a hang, and 600 s matches
 * HEAVY_RUNNER_TIMEOUT_MS. PREPUSH_LINE_CITATIONS_TIMEOUT_MS overrides it; anything
 * that is not a positive integer falls back to the default, so a typo can never
 * disable the cap.
 */
const LINE_CITATIONS_TIMEOUT_MS = 600_000;

export function lineCitationsTimeoutMs(
  env: NodeJS.ProcessEnv = process.env,
): number {
  const raw = env['PREPUSH_LINE_CITATIONS_TIMEOUT_MS']?.trim() ?? '';
  if (!/^[1-9]\d*$/.test(raw)) return LINE_CITATIONS_TIMEOUT_MS;
  return Number(raw);
}

// ── Heavy suite runner (opt-in, machine-local) ─────────────────────────────────
// The four vitest suite sections below (principles / ir / backends / composition)
// are the hook's heaviest work: principles-meta alone measured 35.8 s of ~70 s summed
// hook on a loaded Mac (2026-09-28), and under load average 40-158 principle 31's
// glob-parity test hit vitest's 5 s timeout on 4 consecutive pushes while taking
// 1.8 s alone. PREPUSH_HEAVY_RUNNER names an executable that takes a command line
// and runs it — e.g. an operator's remote runner that executes it on another host
// against a mirror of this repo and exits with the command's real code.
//
// Unset or empty → the suites run exactly as before, so consumers and CI never
// see a difference. Set → `<runner> npm run <script>` from packages/core: argv
// carries no absolute path, because a runner that re-roots the cwd onto a mirror
// cannot translate one (`--prefix /Users/...` does not exist on the other host).
// The runner owns its own opt-outs (the operator's runner honours PC_LOCAL=1);
// the hook only routes. Timeout widened to 10 min: a first run on a fresh mirror
// includes a dependency install (measured 56 s) on top of the suite.
const HEAVY_RUNNER_TIMEOUT_MS = 600_000;

export function canonicalTimeoutMs(
  env: NodeJS.ProcessEnv = process.env,
): number {
  const raw = env['PREPUSH_CANONICAL_TIMEOUT_MS']?.trim() ?? '';
  return /^[1-9]\d*$/.test(raw) ? Number(raw) : DEFAULT_TIMEOUT_MS;
}

function runCoreSuite(script: string, timeoutMs?: number): CheckResult {
  const runner = process.env['PREPUSH_HEAVY_RUNNER']?.trim();
  if (!runner) {
    if (timeoutMs === undefined)
      return run('npm', ['--prefix', CORE, 'run', script]);
    return runCheck('npm', ['--prefix', CORE, 'run', script], {
      cwd: REPO_ROOT,
      env: scrubbedHookEnv(),
      timeoutMs,
    });
  }
  // Same scrubbed boundary as run(): the runner is a child like any other, and a
  // runner that re-roots onto a mirror still runs fixture git there — an inherited
  // GIT_DIR from the invoking worktree would re-target those into THIS checkout
  // (D2081-S01). The object-directory vars the heavy-runner contract relies on are
  // NOT in the scrub table (see HOOK_LEAKED_DISCOVERY_VARS above).
  const r = runCheck(runner, ['npm', 'run', script], {
    cwd: CORE,
    timeoutMs: HEAVY_RUNNER_TIMEOUT_MS,
    env: scrubbedHookEnv(),
  });
  // notFound covers ENOENT only; a runner that exists but is not executable
  // fails the spawn with EACCES, which would otherwise read as failing tests.
  if (r.notFound || /^spawnSync .* E[A-Z]+$/m.test(r.stderr)) {
    die(
      `❌ PREPUSH_HEAVY_RUNNER='${runner}' could not be started ` +
        `(${r.stderr.trim()}).\n` +
        '   Fix the path, or unset PREPUSH_HEAVY_RUNNER to run the suite here.',
    );
  }
  if (r.timedOut) {
    die(
      `❌ PREPUSH_HEAVY_RUNNER='${runner}' did not finish \`npm run ${script}\` ` +
        `within ${HEAVY_RUNNER_TIMEOUT_MS / 60_000} min.\n` +
        '   Unset PREPUSH_HEAVY_RUNNER to run the suite here.',
    );
  }
  return r;
}

// ── 5b-bis. Canonical agents source contract (maintainer, agents-canonical R8) ──
// The .agents canonical architecture keeps ONE authored owner per
// procedure/role/skill and ships compatibility entries that must load the owner
// in full. scripts/canonical-agents-map.json is the migration SSOT; the three
// Node suites under scripts/ are its executable contract (source joins, native
// entries, Codex contributor surface). They shipped with NO automatic caller —
// acceptance finding F4 (review report 2026-10-06): the F1 duplicate-body drift
// sat red in the suite while every wired gate stayed green. Wired here (the
// earliest reachable automatic channel on a maintainer push) and as an
// audit-self.yml step (the recorded CI backstop for hook-skipping pushes).
//
// Absent map (a consumer checkout, or a shallow copy) → skip, never fail: the
// existsSync guard askFileSchemaSection/bash32Section use. owner=maintainer
// already scopes the section to the framework repo; the guard additionally
// covers framework layouts that predate the migration.
function canonicalSourceSection(): void {
  if (!existsSync(resolve(REPO_ROOT, 'scripts/canonical-agents-map.json')))
    return;
  const timeoutMs = canonicalTimeoutMs();
  const r = runCoreSuite('test:canonical', timeoutMs);
  if (r.notFound) {
    die(
      '❌ npm/npx not found. Install Node.js to enable canonical source tests.',
    );
  }
  if (r.timedOut) {
    die(
      `❌ canonical source-contract tests did not finish within ${timeoutMs / 1000} s ` +
        '(timed out or was terminated) — NOT green. ' +
        'Set PREPUSH_CANONICAL_TIMEOUT_MS higher if the machine is slow; a check that did not finish did not pass',
      r,
    );
  }
  if (r.exitCode !== 0)
    die('❌ canonical source-contract tests failed — fix before push', r);
  emit(r);
}

function principlesMetaSection(): void {
  if (existsSync(resolve(CORE, 'package.json'))) {
    const r = runCoreSuite('test:principles');
    if (r.notFound) {
      die(
        '❌ npm/npx not found. Install Node.js to enable principles meta-tests.',
      );
    }
    if (r.exitCode !== 0)
      die('❌ principles meta-tests failed — fix before push', r);
    emit(r);
  }
}

// ── 5c. Always-on context budget (maintainer, arch-v2 S-E P3a) ───────────────
// Standing drift-guard: gate the always-on resident set on size. Shells out to
// scripts/check-alwayson-budget.sh, which calls scripts/measure-always-on.sh and
// fails if the byte total exceeds AIF_ALWAYSON_CEILING (default 54000, derived
// 2026-08-06 from the post-P3b baseline 48,671 B × 1.10 → 54,000 B). See the gate
// header for the per-environment labelled derivations and the declared-coverage
// sentence (the gate sees the repo-authored set only — 48,671 B at HEAD; its SHARE of
// session-start is UNMEASURED — channel absent since S-G moved the numerator away from
// every denominator in hand, withdrawing the old "29-39%" per arch-v2 S-L PR #1263; a
// substantial majority remains harness-resident, addressed by P14 in S-H).
//
// Maintainer-only because the ceiling is framework-derived and the gated set is
// the framework's CLAUDE.md + .claude/rules/*.md (a consumer layout has its own
// CLAUDE.md, not gated here).
//
// Escape hatch (§3, per ci-tool-pinning.md §3 precedent): AIF_ALWAYSON_BUDGET_ALLOW
// env with rationale ≥20 chars downgrades RED to WARN. Rationale length gates the
// escape so a bare "TODO" cannot skip the gate. The escape is checked INSIDE the
// gate script — here we only propagate its exit code.
function alwaysonBudgetSection(): void {
  const r = run('bash', ['scripts/check-alwayson-budget.sh']);
  if (r.notFound) {
    die(
      '❌ bash not found to run scripts/check-alwayson-budget.sh ' +
        '(arch-v2 S-E P3a always-on budget gate).',
    );
  }
  if (r.exitCode !== 0) {
    die(
      '❌ always-on budget gate RED — fix the resident set, OR escape with\n' +
        "   AIF_ALWAYSON_BUDGET_ALLOW='<rationale ≥20 chars>'\n" +
        '   (rationale must name why this push is exempt).',
      r,
    );
  }
  emit(r);
}

// ── 5a-bis. Ask-file schema validity (maintainer, advisor-pattern §8 item 6) ──
// Validates every ask file in the coordination mailbox against the spec §2 schema and
// runs the §5.3 L3(c) answered⇒decisions-entry cross-check.
//
// The check logic — and the mailbox path literal — live in scripts/check-ask-files.sh,
// OUTSIDE packages/, which is what session-bus v2 §9 executable claim 1 requires (no bus
// verb grammar, no mailbox path segment under packages/). This entry is a delegation: it
// carries no bus literal and no bus logic, so the claim stays honest.
//
// Absent script (a consumer checkout, or a shallow copy) → skip, never fail: the same
// existsSync guard kickoffPortabilitySection and synthBundleSection use. Absent mailbox is
// handled INSIDE the script (exit 0) — the advisor seat is not live yet, and "not live" must
// never block a push.
function askFileSchemaSection(): void {
  if (!existsSync(resolve(REPO_ROOT, 'scripts/check-ask-files.sh'))) return;
  const r = run('bash', ['scripts/check-ask-files.sh']);
  if (r.notFound) {
    die(
      '❌ bash not found to run scripts/check-ask-files.sh (ask-file schema gate).',
    );
  }
  if (r.exitCode !== 0) {
    die(
      '❌ ask-file schema gate RED — fix the ask file(s) named above.\n' +
        '   Schema reference: the header of scripts/check-ask-files.sh.',
      r,
    );
  }
  emit(r);
}

// ── 5a-ter. bash-3.2 / BSD portability of the installer (maintainer) ─────────
// install.sh and every setup.d/*.sh it sources run on a consumer's Mac under /bin/bash 3.2 with
// BSD sed and awk; CI runners are bash 5 + GNU, so a bash-4 construct (declare -A, mapfile, an
// empty "${A[@]}" under set -u) or a BSD-userland trap (sed BRE `\|`, multi-line `awk -v`) ships
// green and aborts the install on the host. The scan and its escape live in
// scripts/check-bash32.sh (its header); this entry propagates the exit code. The audit-self.yml
// `bash32` job is the backstop for pushes that skip the hook.
//
// Absent script (a consumer checkout) → skip, never fail: the existsSync guard askFileSchemaSection
// uses.
function bash32Section(): void {
  if (!existsSync(resolve(REPO_ROOT, 'scripts/check-bash32.sh'))) return;
  const r = run('bash', ['scripts/check-bash32.sh']);
  if (r.notFound) {
    die(
      '❌ bash not found to run scripts/check-bash32.sh (bash-3.2 portability gate).',
    );
  }
  if (r.exitCode !== 0) {
    die(
      '❌ bash-3.2 portability gate RED — install.sh / setup.d/** use a shape that aborts on\n' +
        '   macOS /bin/bash 3.2 or BSD sed/awk (findings above). Fix it, or escape one line with\n' +
        "   '# bash32-safe: <rationale >= 20 chars>' (header of scripts/check-bash32.sh).",
      r,
    );
  }
  emit(r);
}

// ── 5b. IR grammar-gate tests (maintainer, MT S1) ────────────────────────────
function irMetaSection(): void {
  if (existsSync(resolve(CORE, 'package.json'))) {
    const r = runCoreSuite('test:ir');
    if (r.notFound) {
      die('❌ npm/npx not found. Install Node.js to enable IR meta-tests.');
    }
    if (r.exitCode !== 0)
      die('❌ IR grammar-gate tests failed — fix before push', r);
    emit(r);
  }
}

// ── 5c. Backend tests (maintainer, MT S2) ────────────────────────────────────
function backendsMetaSection(): void {
  if (existsSync(resolve(CORE, 'package.json'))) {
    const r = runCoreSuite('test:backends');
    if (r.notFound) {
      die(
        '❌ npm/npx not found. Install Node.js to enable backend meta-tests.',
      );
    }
    if (r.exitCode !== 0) die('❌ backend tests failed — fix before push', r);
    emit(r);
  }
}

// ── 5d. Composition tests (maintainer, MT S4) ────────────────────────────────
function compositionMetaSection(): void {
  if (existsSync(resolve(CORE, 'package.json'))) {
    const r = runCoreSuite('test:composition');
    if (r.notFound) {
      die(
        '❌ npm/npx not found. Install Node.js to enable composition meta-tests.',
      );
    }
    if (r.exitCode !== 0)
      die('❌ composition tests failed — fix before push', r);
    emit(r);
  }
}

// ── 6. Spec discipline (maintainer, Phase 1.C) — dormant defensive guard ─────
// .claude/orchestrator-prompts/ is gitignored; this fires only if such a file is
// force-added past gitignore AND the batch-spec validator is present (maintainer-only).
function specDisciplineSection(ctx: SectionCtx): void {
  const { rb } = ctx;
  if (rb.base !== null) {
    const specFiles = getChangedFiles(rb.base, 'ACM', rb.head).filter((f) =>
      /^\.claude\/orchestrator-prompts\/.*\.md$/.test(f),
    );
    if (
      specFiles.length > 0 &&
      existsSync(
        resolve(
          REPO_ROOT,
          'packages/core/spec-validation/validate-batch-spec.ts',
        ),
      )
    ) {
      process.stdout.write(
        'Validating force-added orchestrator-prompts in this push...\n',
      );
      const r = run('npx', [
        'tsx',
        'packages/core/spec-validation/validate-batch-spec.ts',
        ...specFiles,
      ]);
      if (r.exitCode !== 0)
        die('❌ spec-validate findings — fix before push', r);
      emit(r);
    }
  } else {
    warnSkip('§6', 'no resolvable base for the spec-discipline diff');
  }
}

// ── guard-liveness (maintainer) ──────────────────────────────────────────────
// Change-scoped ESLint liveness gate over packages/core/manifest/rules-manifest.json
// (maintainer-only). The manifest-presence guard also keeps the ESLint-stack import
// off any consumer path entirely (#921 blocker 8).
async function guardLivenessEntry(ctx: SectionCtx): Promise<void> {
  if (
    existsSync(resolve(REPO_ROOT, 'packages/core/manifest/rules-manifest.json'))
  ) {
    await guardLivenessSection(ctx.rb);
  }
}

// ── cmd-script-liveness (both — consumer-shipped, trigger build S3) ──────────
// The manifest is named HERE by layout (one detection axis: ctx.isFrameworkRepo,
// threaded to every section — sections never re-derive it), never probed twice.
const FRAMEWORK_MANIFEST_REL = 'packages/core/manifest/rules-manifest.json';
const CONSUMER_MANIFEST_REL = '.ai-factory/synthesizer-output/rules-manifest-additions.json';

async function cmdScriptLivenessEntry(ctx: SectionCtx): Promise<void> {
  const layout = ctx.isFrameworkRepo ? 'framework' : 'consumer';
  const manifestRel = layout === 'framework' ? FRAMEWORK_MANIFEST_REL : CONSUMER_MANIFEST_REL;
  if (!existsSync(resolve(REPO_ROOT, manifestRel))) {
    // E18 F1 condition 1: an absent manifest is a counted 0, never silence and
    // never a green check. This exact line is also the OWNER proof — it can only
    // print if the section composes on this layout at all.
    process.stdout.write(
      `ℹ cmd-script-liveness: command/script checks: 0 — nothing to check yet (no rules manifest at ${manifestRel})\n`,
    );
    return;
  }
  await cmdScriptLivenessSection(ctx.rb, manifestRel, layout);
}

// ── 8. lychee offline link check on changed *.md (both) ──────────────────────
//
// S2 §2 Part 1 (getff-honest-signals, 2026-07-25): on a CONSUMER layout the walk is
// narrowed to CONSUMER-authored changed *.md — framework-shipped markdown is excluded
// so a consumer's first push is not blocked by shipped content carrying framework-
// internal refs that resolve inside this repo but dangle on a consumer checkout. The
// narrowing fires ONLY on consumer layouts; on the framework repo the same paths are
// authoring locations whose refs resolve against framework files (we want lychee to
// cover them there). §3 NEGATIVE arm (pre-push.consumer-layout.test.ts) guards that
// the gate is still live on consumer-owned .md; §3 POSITIVE arm guards the narrowing
// actually excludes shipped content.
//
// SSOT for the shipped surface (predicate reuse, BFR):
//   (1) scripts/format-shipped.sh:71-90 — PATHSPECS = framework-SOURCE shipped paths
//       (the files install.sh copies into consumer projects).
//   (4) tests/install-sh/refresh-covers-full-delivery.test.sh:168-171 — derives the
//       consumer-DESTINATION shipped set from the setup.d delivery calls (copy_safe et al.).
// SHIPPED_MD_DESTINATIONS below is predicate (1)'s PATHSPECS translated to
// consumer-destination paths — derived from, and gated against, the snapshot fingerprint
// corpus (predicate (4)'s question answered by a real install rather than a shell scan).
//
// Both halves of this classifier are now drift-GATED, and neither is a bare subtree:
// SHIPPED_MD_DESTINATIONS + SHIPPED_MD_PREFIXES below, and SHIPPED_SKILL_SLUGS further
// down. A stale list degrades safely in the consumer-blocking direction this stage exists
// to fix (an un-listed shipped file is treated as consumer-authored, so lychee still walks
// it and a dangling framework ref can still block a consumer push) — it never silently
// disables the gate — but "degrades safely" is not a mechanism
// (.claude/rules/attention-is-not-a-mechanism.md §1), which is why the gate exists.

/**
 * The EXACT consumer-destination paths of the framework's non-skill, non-agent shipped
 * markdown (ledger A4-8, second half).
 *
 * These rows used to be hand-maintained author attention — the code said so, and nothing
 * failed when they drifted. Measured on the live tree 2026-09-06, both failure directions
 * were already realized:
 *
 *   (a) UNDER-coverage — `.ai-factory/AI-USAGE-GUIDE.md` (30-templates.sh:61) and
 *       `.ai-factory/tier-home.md` (30-templates.sh:126) had no row at all, so on a
 *       consumer they classified as consumer-AUTHORED. The moment either grows a relative
 *       ref to a framework path, lychee walks it on a consumer tree, the ref dangles there
 *       (no docs/ on that checkout) and OUR shipped content blocks THEIR push — the
 *       getff-honest-signals defect the S2 Part 1 narrowing exists to kill.
 *   (b) OVER-coverage — `.ai-factory/RULES.` and `.ai-factory/ARCHITECTURE.` were BARE
 *       prefixes standing in for stack variants, so a consumer's own
 *       `.ai-factory/RULES.internal.md` matched and was silently dropped from the walk.
 *       That is precisely the `.claude/skills/` swallowing defect PR #1630 fixed one
 *       surface over. Exact paths, not prefixes: the installer delivers exactly four
 *       ARCHITECTURE.* and four RULES.* names, and every other name is the consumer's.
 *
 * SSOT: the snapshot fingerprint corpus, tests/install-sh/baselines/** — the sha256
 * manifest of a REAL install into a scratch fixture, one per stack x greenfield/brownfield.
 * A derivation check in pre-push.test.ts compares this list against it in BOTH directions:
 * a delivered *.md with no row fails, and a row no install produces fails too. The corpus
 * is the destination SSOT that cannot go verb-stale — it holds no delivery verbs at all,
 * only the tree the installer produced (#1624 replaced a `cp -r` with
 * _copy_tree_with_transform and a verb-shaped regex over setup.d went stale within hours).
 *
 * `AGENTS.md` and the whole `.ai-factory/*` set are ALSO recorded in
 * .ai-factory/refresh-baseline.json on a real install — verified by installing ts-server
 * into a scratch fixture 2026-09-06: 95 keys, every one of these paths present except
 * AGENTS.md (merge_fenced is outside the baseline mechanism by design, setup.d/lib.sh:345-347).
 * So on a consumer WITH a readable manifest this list is redundant. It is kept for the
 * arm that has no manifest — no jq, or an unwritable .ai-factory/ — where dropping it
 * would move shipped content back into the walk, i.e. exactly the wrong direction.
 */
export const SHIPPED_MD_DESTINATIONS: readonly string[] = [
  'AGENTS.md', // 30-templates.sh:112 / 45-python.sh:1792 (install_agents_md)
  '.ai-factory/AI-USAGE-GUIDE.md',
  '.ai-factory/ARCHITECTURE.md',
  '.ai-factory/ARCHITECTURE.python.md', // 45-python.sh:1801 (ledger A2-10)
  '.ai-factory/ARCHITECTURE.react-native.md',
  '.ai-factory/ARCHITECTURE.react-next.md',
  '.ai-factory/ARCHITECTURE.react-spa.md',
  '.ai-factory/ARCHITECTURE.ts-server.md',
  '.ai-factory/DESCRIPTION.md',
  '.ai-factory/DESCRIPTION.template.md',
  '.ai-factory/RULES.md',
  '.ai-factory/RULES.react-native.md',
  '.ai-factory/RULES.react-next.md',
  '.ai-factory/RULES.react-spa.md',
  '.ai-factory/rules/integration-rules.md',
  '.ai-factory/tier-home.md',
  '.ai-factory/tool-decisions.md',
  '.agents/session-bootstrap.md', // the canonical starter (10-skills.sh / install.sh --refresh); the native .claude path is a bind link to it
  '.claude/session-bootstrap.md', // the native bind-link destination of the row above
  'docs/site-quality/calibration.md', // portable-bindings.sh:268 — the docs-quality calibration page delivered to the consumer root
];

/**
 * The one shipped markdown namespace an exact enumeration cannot cover: skill-context
 * overrides are delivered as `.ai-factory/skill-context/$_sc/SKILL.md` for every entry of
 * SHIPPED_DOCS (20-agents.sh:77, via install_skill_context), and WHICH entries land is
 * profile-gated — a factory consumer also gets aif-orchestrator-discipline (20-agents.sh:73-75).
 * No consumer-authored FILE lives under it, but each file is co-owned with AI Factory's
 * /aif-evolve: the rules it adds outside getff's fenced block are excluded along with the file.
 *
 * Same gate as SHIPPED_MD_DESTINATIONS: pre-push.test.ts requires every row here to prefix
 * at least one delivered *.md in the fingerprint corpus, and to stay scoped below a
 * top-level directory — a bare `.claude/skills/` was the #1630 defect, and a bare
 * `.ai-factory/` would swallow the consumer's own .ai-factory/orchestrator-prompts/
 * backlog (30-templates.sh:17).
 */
export const SHIPPED_MD_PREFIXES: readonly string[] = [
  '.ai-factory/skill-context/',
  // agents-canonical canonical namespaces (2026-10-05 migration): the common tree the
  // installer delivers and binds native entries against. Everything under them is
  // framework-authored; a consumer's own content lives outside .agents/.
  '.agents/procedures/',
  '.agents/roles/',
  '.agents/skills/',
  // Native compat mirrors (canonical-completion binding): the installer delivers
  // .zcode/{agents,skills} as alias trees against the common .agents/ sources; a
  // consumer's own zcode content lives in config files, not markdown.
  '.zcode/agents/',
  '.zcode/skills/',
];

/**
 * The skill directories the installer delivers, by slug (ledger A4-8).
 *
 * The list this replaces held the BARE prefix `.claude/skills/`, i.e. the whole subtree.
 * But 10-skills.sh delivers NAMED directories only (getff + tool-bootstrapping, then the
 * GETFF_SKILLS_{CORE,ENV,FACTORY} tiers), so on a consumer every skill THEY authored —
 * `.claude/skills/deploy/SKILL.md` and friends — matched the prefix and was silently
 * dropped from the §8 walk, with the "excluded N framework-shipped *.md" notice printed
 * over it. A dangling relative link in a consumer's own skill shipped unchecked, which is
 * the exact opposite of the "consumer-authored only" narrowing this section announces.
 * `.claude/agents/` had the same shape and is handled by the baseline lookup below.
 *
 * Per-slug prefixes are exact: a consumer slug that is NOT in this list is walked.
 * Delivering a skill under `<slug>.override.md` marks it consumer-OWNED, and that path
 * does not match `<slug>/` — correctly walked as consumer content.
 *
 * SSOT: setup.d/lib.sh:63-65 (GETFF_SKILLS_CORE/_ENV/_FACTORY) + the two dirs
 * 10-skills.sh:12-50 copies by name. Kept honest by a derivation check in
 * pre-push.test.ts, which parses those shell sources — adding a skill to a tier without
 * adding it here (or vice versa) fails that test, so this half is a GATE, not attention.
 */
export const SHIPPED_SKILL_SLUGS: readonly string[] = [
  'ai-doc',
  'aif-doctor',
  'arch',
  'claude-glm-executor-handoff',
  'dispatcher',
  'getff',
  'harvest',
  'intent',
  'night-mode',
  'orchestrator',
  'pipeline',
  'reviewer',
  'rule-research',
  'rule-tests',
  'story',
  'template-audit',
  'tool-bootstrapping',
];

/**
 * The consumer-local record of what the installer actually delivered:
 * `.ai-factory/refresh-baseline.json`, a `{ "<consumer-relative dst>": "<sha256>" }` map
 * written by refresh_baseline_flush (setup.d/lib.sh:892-950) for every copy_safe /
 * refresh_safe delivery — which is how `.claude/agents/*.md` reaches a consumer.
 *
 * Returns null when the manifest is absent or unreadable/not an object. The installer
 * itself is fail-open here (no jq ⇒ no manifest), so null is an expected state, not an
 * error — the caller falls back to the pre-A4-8 blanket treatment for `.claude/agents/`,
 * which errs toward NOT blocking a consumer's push on our own shipped content.
 */
function refreshBaselinePaths(): ReadonlySet<string> | null {
  const manifest = resolve(REPO_ROOT, '.ai-factory/refresh-baseline.json');
  if (!existsSync(manifest)) return null;
  try {
    const parsed: unknown = JSON.parse(readFileSync(manifest, 'utf8'));
    if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed))
      return null;
    return new Set(Object.keys(parsed as Record<string, unknown>));
  } catch {
    return null;
  }
}

/**
 * Is `p` (a consumer-relative path) framework-shipped markdown?
 *
 * `baseline` is {@link refreshBaselinePaths}'s result — the delivery record. When it is
 * null the `.claude/agents/` subtree is treated as shipped wholesale (the pre-A4-8
 * behaviour) rather than walked: a consumer whose installer could not write the manifest
 * must not start failing pushes on OUR agents' framework-internal refs.
 *
 * Exported for pre-push.test.ts (classification arms + the SHIPPED_SKILL_SLUGS drift check).
 */
export function isFrameworkShippedMarkdown(
  p: string,
  baseline: ReadonlySet<string> | null,
): boolean {
  if (SHIPPED_MD_DESTINATIONS.includes(p)) return true;
  if (SHIPPED_MD_PREFIXES.some((x) => p.startsWith(x))) return true;
  if (
    SHIPPED_SKILL_SLUGS.some(
      (slug) =>
        p.startsWith(`.claude/skills/${slug}/`) ||
        p.startsWith(`.zcode/skills/${slug}/`),
    )
  )
    return true;
  // Native twins are MATERIALIZED real files since the consumer-delivery repair (never
  // links), so the consumer lychee walk reads the skill body AT the native path too — the
  // slug arm above must classify both harness spellings. The bootstrap native twin is a
  // single exact row, same as its canonical `.agents/session-bootstrap.md` sibling.
  if (p === '.claude/session-bootstrap.md') return true;
  if (baseline !== null) return baseline.has(p);
  return p.startsWith('.claude/agents/') || p.startsWith('.zcode/agents/');
}

// plugin/agents/*.md are BYTE-IDENTICAL copies of agents/*.md — principle 24(d)
// (24-plugin-manifest-integrity.test.ts) compares bytes, and
// scripts/generate-plugin-twins.sh:237-239 states the agent arm is a bare `cp`:
// "No header, no marker, no transform".
//
// The twin sits ONE DIRECTORY DEEPER than its source, so a `](../x)` link that
// resolves from `agents/` resolves to `plugin/x` from `plugin/agents/` — a path that
// does not exist — and byte-identity forbids rewriting the depth in the copy. Checking
// the twin here therefore re-checks the SOURCE's link text at the wrong depth: this
// section resolves against the repo tree, where `plugin/.claude/rules/…` is simply
// absent, so the finding it produces names a file the copy is forbidden to fix.
//
// COVERAGE IS NOT LOST, and the replacement is a mechanism rather than attention
// (attention-is-not-a-mechanism.md §1): (a) the source `agents/*.md` is walked by this
// same section; (b) a twin can never legitimately carry content its source does not —
// principle 24(d) goes RED on any divergence, and the generator REFUSES to write a twin
// that matches neither the source nor that source at HEAD
// (generate-plugin-twins.sh:260-281). So the twin's link text is always some source's
// link text, checked at the source path.
//
// (c) — added 2026-09-06 (#1597 ledger L-3), because (a)+(b) covered only the link's
// TEXT, never its shipped MEANING. plugin/ is its own distribution channel and is not
// ref-transformed (setup.d/20-agents.sh rewrites the agents/ copies it writes, never
// plugin/), so a `](../…)` link that is legitimate at the source ships broken to a
// marketplace consumer — and it did, unnoticed, from PR #1578 until L-3 found it by
// hand. Principle 24(h)
// (packages/core/principles/24-plugin-manifest-integrity.test.ts) now owns that
// question: every twin link must resolve INSIDE plugin/agents/, judged unconditionally
// rather than only for files changed in a push range, which is the coverage this
// section could not have supplied even without the exclusion.
//
// Applies on BOTH layouts, unlike the S2 Part 1 narrowing below: the depth mismatch is
// structural, not consumer-specific (a consumer has no plugin/agents/ at all, so this is
// inert there).
//
// Measured 2026-09-02 (PR #1574): converting `agents/compliance-verifier.md`'s bare
// factory paths to the relative-link form the installer rewrites made THIS section go RED
// on plugin/agents/compliance-verifier.md with three
// `plugin/.claude/rules/phase-research-coverage.md | File not found` errors, while the
// source file was clean. That is why none of the three twinned agents carried a single
// `](../…)` link while every non-twinned agent did — an invariant this exclusion then
// removed, so the same three links went in and stayed broken until L-3. Principle 24(h)
// restores it as a gate rather than as a side effect of a link checker.
//
// Rejected alternative: root-relative links `](/…)`. This section DOES pass `--root-dir`
// (below), so lychee would resolve them at both depths — but `transform_internal_refs`
// (setup.d/lib.sh:191-207) only matches `](../…)`, so a root-relative ref would ship
// VERBATIM into consumer projects and dangle there. It fixes the gate and keeps the
// defect.
const PLUGIN_AGENT_TWIN_PREFIX = 'plugin/agents/';

// This exact native failure is retained verbatim for check-final-report's adverse test.
// Its links name the historical scratch installation, not current project documents.
const RETAINED_NATIVE_LINK_FIXTURE =
  'tests/skills/pipeline-final-report/retained-r3.md';
const RETAINED_NATIVE_LINK_SHA256 =
  'a5e5bc1282f35a291a8c59ef8fdff8819749a5edbe9c99916a49ad78745764f7';

/** Exempt only the unchanged recorded input in the framework authoring checkout. */
export function isRetainedNativeLinkFixture(
  file: string,
  contents: string | Uint8Array,
  isFrameworkRepo: boolean,
): boolean {
  return (
    isFrameworkRepo &&
    file === RETAINED_NATIVE_LINK_FIXTURE &&
    createHash('sha256').update(contents).digest('hex') ===
      RETAINED_NATIVE_LINK_SHA256
  );
}

function lycheeSection(ctx: SectionCtx): void {
  // Without lychee the body below says so and skips, as before; the record arms the check only
  // where lychee runs (scripts/check-doc-links.sh exits 3 without it).
  if (
    !run('lychee', ['--version']).notFound &&
    recordGoverned(
      ctx,
      'scripts/check-doc-links.sh',
      "❌ lychee found broken links in this project's Markdown — fix before push",
    )
  )
    return;
  const { rb } = ctx;
  if (rb.base !== null) {
    let changedMd = getChangedFiles(rb.base, 'ACMR', rb.head).filter((f) =>
      f.endsWith('.md'),
    );
    // Plugin agent twins: byte-identical copies one directory deeper than their
    // agents/ source, so every relative link in them resolves to a non-existent
    // plugin/… path. Excluded on BOTH layouts — see PLUGIN_AGENT_TWIN_PREFIX above for
    // why this loses no coverage.
    {
      const before = changedMd.length;
      changedMd = changedMd.filter(
        (f) => !f.startsWith(PLUGIN_AGENT_TWIN_PREFIX),
      );
      const excluded = before - changedMd.length;
      if (excluded > 0) {
        process.stdout.write(
          `  · §8 lychee: excluded ${excluded} plugin/agents twin(s) — byte-identical copies, link-checked at their agents/ source\n`,
        );
      }
    }
    // Native agent twins (.claude/agents/<role>.md): byte-identical materialized copies of
    // the canonical .agents/roles/<role>.md — same structural class as the plugin twin
    // above. A `](../procedures/…)` or `](resources/…)` link that resolves from
    // .agents/roles/ resolves from the native twin to a .claude/… path that exists only
    // in a consumer install (the native bind target), never in the framework checkout,
    // so a finding here names a file the byte-identical copy is forbidden to fix.
    // Excluded ONLY while byte-identical to its canonical — checked per file at gate
    // time, not trusted — so a diverged twin keeps no exclusion and is walked, and the
    // exact canonical sources are added to this gate population even when unchanged.
    // Unreadable inputs stay checked and keep their real failure.
    {
      const before = changedMd.length;
      const canonicalSources = new Set<string>();
      changedMd = changedMd.filter((f) => {
        if (!f.startsWith('.claude/agents/') || !f.endsWith('.md')) return true;
        const canonical = `.agents/roles/${f.slice('.claude/agents/'.length)}`;
        try {
          if (
            existsSync(resolve(REPO_ROOT, canonical)) &&
            readFileSync(resolve(REPO_ROOT, f)).equals(
              readFileSync(resolve(REPO_ROOT, canonical)),
            )
          ) {
            canonicalSources.add(canonical);
            return false;
          }
          return true;
        } catch {
          return true;
        }
      });
      const excluded = before - changedMd.length;
      changedMd = [...new Set([...changedMd, ...canonicalSources])];
      if (excluded > 0) {
        process.stdout.write(
          `  · §8 lychee: excluded ${excluded} byte-identical .claude/agents twin(s) — exact canonical .agents/roles/ source(s) included in this link check\n`,
        );
      }
    }
    // A path alone cannot exempt edited/live documents or a consumer-owned file.
    // Unreadable inputs stay in the checker population and preserve its real failure.
    {
      const before = changedMd.length;
      changedMd = changedMd.filter((file) => {
        if (!ctx.isFrameworkRepo || file !== RETAINED_NATIVE_LINK_FIXTURE)
          return true;
        try {
          return !isRetainedNativeLinkFixture(
            file,
            readFileSync(resolve(REPO_ROOT, file)),
            true,
          );
        } catch {
          return true;
        }
      });
      if (changedMd.length < before) {
        process.stdout.write(
          '  · §8 lychee: excluded unchanged retained native fixture (exact path + SHA256); live and consumer-authored inputs remain checked\n',
        );
      }
    }
    // History: the orchestrator-prompts corpus was briefly excluded on legacy
    // touches (2026-08-21 host-verify retrofit, A/M split) with a re-entry
    // trigger; the trigger FIRED the same day (PR: legacy lint+link repair —
    // 340 offline errors repaired to zero across 3670 checked links) and the filter
    // was dropped. The whole corpus is link-checked again.
    //
    // S2 §2 Part 1: on a consumer layout, exclude framework-shipped markdown so a
    // consumer's push is not blocked by shipped content's framework-internal refs
    // (which resolve here but dangle in a consumer checkout). Scoped to consumer
    // layouts via isFrameworkRepo — on the framework repo these same paths are
    // authoring locations whose refs resolve against framework files (lychee covers
    // them there). Closes the getff-honest-signals defect class: a consumer whose
    // own changed markdown is clean still got blocked by our shipped content.
    if (!ctx.isFrameworkRepo) {
      // The exclusion set is the DELIVERY record (.ai-factory/refresh-baseline.json)
      // plus the shipped skill slugs — never a whole `.claude/skills/` or
      // `.claude/agents/` subtree, which used to swallow every consumer-AUTHORED skill
      // and agent (ledger A4-8). Read once per push, not per file.
      const baseline = refreshBaselinePaths();
      const before = changedMd.length;
      changedMd = changedMd.filter(
        (f) => !isFrameworkShippedMarkdown(f, baseline),
      );
      const excluded = before - changedMd.length;
      if (excluded > 0) {
        process.stdout.write(
          `  · §8 lychee: excluded ${excluded} framework-shipped *.md (S2 Part 1 narrowing; consumer-authored only)\n`,
        );
      }
      if (baseline === null && before > 0) {
        // Loud, because the fallback is the BROAD one: without the delivery record the
        // whole `.claude/agents/` subtree is treated as shipped, so a consumer-authored
        // agent there is not link-checked. Re-running the installer writes the manifest.
        process.stdout.write(
          '  · §8 lychee: .ai-factory/refresh-baseline.json absent or unreadable — .claude/agents/*.md excluded wholesale (re-run the installer to record the delivery set and get consumer-authored agents checked)\n',
        );
      }
    }
    if (changedMd.length > 0) {
      // --root-dir: root-relative links (leading /) resolve against the repo
      // root instead of erroring out unresolved (the class surfaced by the
      // legacy corpus repair; without it lychee cannot even form a URL for
      // such links, so exclude patterns cannot see them either).
      const r = run('lychee', [
        '--offline',
        '--no-progress',
        '--root-dir',
        REPO_ROOT,
        ...changedMd,
      ]);
      if (r.notFound) {
        process.stdout.write(
          '⚠ lychee not found in PATH — offline link check skipped.\n',
        );
        process.stdout.write(
          '  Install: cargo install lychee   OR   brew install lychee\n',
        );
      } else {
        emit(r);
        if (r.exitCode !== 0) {
          die(
            '❌ lychee found broken links in changed Markdown files — fix before push',
            r,
          );
        }
      }
    }
  } else {
    warnSkip('§8', 'no resolvable base for the changed-Markdown link check');
  }
}

// ── 4b'. Invariants-line render drift (maintainer, 2026-09-28) ───────────────
// The session digest's INVARIANTS_LINE (.claude/hooks/inject-session-bootstrap.sh,
// injected into every prompt and subagent start) is a rendering of README.md «What
// must not break (invariants)». A hand copy drifted once (four invariants vs README's
// five); scripts/render-invariants.mjs exists in the maintainer repo only →
// owner=maintainer. Plain node: the renderer imports node: builtins only.
function invariantsRenderSection(): void {
  if (existsSync(resolve(REPO_ROOT, 'scripts/render-invariants.mjs'))) {
    const r = run('node', ['scripts/render-invariants.mjs', '--check']);
    if (r.notFound) {
      die(
        '❌ node not found. Install Node.js to enable the invariants-line drift check.',
      );
    }
    // Exit 1 = the rendered line differs (re-run --write); anything else = README or the
    // hook's markers could not be parsed, which --write would not fix.
    if (r.exitCode === 1) die('❌ invariants-line drift detected:', r);
    if (r.exitCode !== 0)
      die(
        '❌ invariants-line render failed (README invariants block or hook markers unparseable):',
        r,
      );
    emit(r);
  }
}

// ── Local harness-config drift (maintainer, T21 sweep 2026-09-29) ────────────
// The zcode shim (.zcode/config.json + the .zcode/skills link) is gitignored, so the CI
// drift gate (harness-config-drift.test.ts, real-tree case) loud-skips its branch on
// every runner — this checkout is the only place the files exist. Runs the renderer's
// own `--check` when `.zcode/` is present here and is a no-op otherwise (CI, fresh
// worktrees). Pre-push, not pre-commit: the defect lives in untracked local state no
// commit stages, so commit time is not earlier in any sense that matters, and this
// registry gives the gate owner composition + a PREPUSH_ONLY test seam. Lazy import per
// the maintainer-gate shape noted at the imports; decision logic in
// checks/harness-config-local.ts.
async function harnessConfigLocalSection(): Promise<void> {
  const { checkLocalHarnessConfig } =
    await import('./checks/harness-config-local.ts');
  const v = checkLocalHarnessConfig(REPO_ROOT, (root, args) =>
    runCheck(process.execPath, args, { cwd: root }),
  );
  if (v.kind === 'skip') {
    if (v.note) process.stdout.write(`ⓘ harness-config-local: ${v.note}\n`);
    return;
  }
  if (v.kind === 'partial') {
    die(
      '❌ .zcode/skills exists but .zcode/config.json does not — a half-rendered zcode shim ' +
        'the renderer would skip entirely.\n' +
        '   Fix: node scripts/render-harness-config.mjs --write',
    );
  }
  if (v.kind === 'error') {
    die(
      '❌ render-harness-config --check could not run (timed out or node not found) — ' +
        'this is not a drift verdict.',
      v.result,
    );
  }
  if (v.kind === 'drift') {
    die(
      '❌ local harness config drifted from .ai-factory/harness-model.json ' +
        '(the renderer lists the files below).\n' +
        '   Fix: node scripts/render-harness-config.mjs --write',
      v.result,
    );
  }
  // One line, not the renderer's full notes: its ⚠ degradation declarations are
  // already surfaced on --write and would repeat on every push from this checkout.
  process.stdout.write(
    '✓ local harness config (.zcode/ shim) matches the model\n',
  );
}

/**
 * The ordered section registry — the SSOT for pre-push composition. Ordering is
 * preserved from the historical inline main() body (§1 actionlint before §2 zizmor;
 * trailer checks after the render/meta gates; lychee + ci-tool-pinning last). On a
 * consumer layout the maintainer entries are simply not composed — their relative
 * order among the surviving consumer/both entries is unchanged.
 */
const SECTIONS: readonly PrePushSection[] = [
  // FIRST by design: must land the symlinks before any section shells out to vitest, which
  // would otherwise plant node_modules/.vite and freeze this worktree out of provisioning
  // permanently (incident 2026-07-23). composeSections() filters, preserving this order.
  {
    id: 'worktree-provisioning',
    owner: 'maintainer',
    run: () => worktreeProvisioningSection(),
  },
  { id: 'hooks-path', owner: 'maintainer', run: () => hooksPathSection() },
  { id: 'actionlint', owner: 'maintainer', run: () => actionlintSection() },
  { id: 'zizmor-live', owner: 'maintainer', run: () => zizmorLiveSection() },
  {
    id: 'zizmor-templates',
    owner: 'maintainer',
    run: () => zizmorTemplatesSection(),
  },
  { id: 'audit-ai-docs', owner: 'maintainer', run: () => auditAiDocsSection() },
  {
    id: 'line-citations',
    owner: 'maintainer',
    run: (c) => lineCitationsSection(c),
  },
  { id: 'skill-drift', owner: 'maintainer', run: () => skillDriftSection() },
  { id: 'armed-probe', owner: 'consumer', run: () => armedProbeSection() },
  { id: 'rule-globs', owner: 'consumer', run: () => ruleGlobsSection() },
  {
    id: 'lint-staged-resolves',
    owner: 'consumer',
    run: () => lintStagedResolvesSection(),
  },
  {
    id: 'generated-rule-material',
    owner: 'consumer',
    run: () => generatedRuleMaterialSection(),
  },
  {
    id: 'kickoff-portability',
    owner: 'maintainer',
    run: () => kickoffPortabilitySection(),
  },
  { id: 'synth-bundle', owner: 'maintainer', run: () => synthBundleSection() },
  {
    id: 'runtime-bundles',
    owner: 'maintainer',
    run: () => runtimeBundlesSection(),
  },
  {
    id: 'shipped-rule-drift',
    owner: 'maintainer',
    run: (c) => shippedRuleDriftSection(c),
  },
  {
    id: 'payload-drift',
    owner: 'maintainer',
    run: (c) => payloadDriftSection(c),
  },
  {
    id: 'manifest-render',
    owner: 'maintainer',
    run: () => manifestRenderSection(),
  },
  {
    id: 'rule-index-render',
    owner: 'maintainer',
    run: () => ruleIndexRenderSection(),
  },
  {
    id: 'invariants-render',
    owner: 'maintainer',
    run: () => invariantsRenderSection(),
  },
  {
    id: 'reference-render',
    owner: 'maintainer',
    run: () => referenceRenderSection(),
  },
  {
    id: 'face-facts-render',
    owner: 'maintainer',
    run: () => faceFactsRenderSection(),
  },
  {
    id: 'harness-config-local',
    owner: 'maintainer',
    run: () => harnessConfigLocalSection(),
  },
  {
    id: 'docs-refresh',
    owner: 'maintainer',
    run: (c) => docsRefreshSection(c),
  },
  {
    id: 'canonical-source',
    owner: 'maintainer',
    run: () => canonicalSourceSection(),
  },
  {
    id: 'principles-meta',
    owner: 'maintainer',
    run: () => principlesMetaSection(),
  },
  { id: 'ir-meta', owner: 'maintainer', run: () => irMetaSection() },
  {
    id: 'backends-meta',
    owner: 'maintainer',
    run: () => backendsMetaSection(),
  },
  {
    id: 'composition-meta',
    owner: 'maintainer',
    run: () => compositionMetaSection(),
  },
  {
    id: 'spec-discipline',
    owner: 'maintainer',
    run: (c) => specDisciplineSection(c),
  },
  { id: 'prior-art', owner: 'maintainer', run: (c) => priorArtSection(c.rb) },
  { id: 's17', owner: 'maintainer', run: (c) => s17Section(c.rb) },
  { id: 'docs-card', owner: 'maintainer', run: (c) => docsCardSection(c.rb) },
  {
    id: 'guard-liveness',
    owner: 'maintainer',
    run: (c) => guardLivenessEntry(c),
  },
  {
    // trigger build S3: owner `both` — the arm ships to consumers. Its module is
    // statically imported (INLINED into the bundle, off build-runtime-bundles.mjs'
    // external list) and reads the manifest the layout names: getff's own manifest
    // here, the synthesizer-output additions on a consumer.
    id: 'cmd-script-liveness',
    owner: 'both',
    run: (c) => cmdScriptLivenessEntry(c),
  },
  { id: 'lychee', owner: 'both', run: (c) => lycheeSection(c) },
  {
    // owner: 'both' — the WORKFLOW population (ci-tool-pinning.md §2 pop 1) is
    // "scanned on every push, framework and consumer repos alike"; the SHELL-SCRIPT
    // population (pop 2) is framework-only, gated inside the section body by
    // ctx.isFrameworkRepo. See the section docstring + owner-semantics block above.
    id: 'unpinned-tool-install',
    owner: 'both',
    run: (c) => unpinnedToolInstallSection(c),
  },
  {
    // arch-v2 S-E P3a: standing drift-guard on the always-on resident set size.
    // maintainer-only — ceiling is framework-derived; consumer layout has its own
    // CLAUDE.md. See alwaysonBudgetSection docstring + scripts/check-alwayson-budget.sh.
    id: 'alwayson-budget',
    owner: 'maintainer',
    run: () => alwaysonBudgetSection(),
  },
  {
    // advisor-pattern §8 item 6: ask-file schema + the answered⇒decisions-entry
    // cross-check. maintainer-only — the mailbox is this repo's coordination store;
    // a consumer layout has no advisor seat and no scripts/ directory to run.
    id: 'ask-file-schema',
    owner: 'maintainer',
    run: () => askFileSchemaSection(),
  },
  {
    // install.sh + setup.d/** run under macOS /bin/bash 3.2 + BSD sed/awk; CI cannot see the
    // class. maintainer-only — the population is this repo's installer source, and a consumer
    // layout has no scripts/check-bash32.sh to run. See bash32Section docstring.
    id: 'bash32',
    owner: 'maintainer',
    run: () => bash32Section(),
  },
];

/**
 * Compose the section list for a layout. FAIL-CLOSED: an entry whose owner is not a
 * valid classification throws — an untagged/mistagged section aborts the push loudly
 * (a leak is worse than a hard stop; the maintainer sees it immediately). Exported so
 * principle test 32 can exercise the throw directly on a crafted registry.
 */
export function composeSections(
  sections: readonly PrePushSection[],
  isFrameworkRepo: boolean,
): PrePushSection[] {
  const wanted: SectionOwner = isFrameworkRepo ? 'maintainer' : 'consumer';
  return sections.filter((s) => {
    if (!s.owner || !VALID_OWNERS.includes(s.owner)) {
      throw new Error(
        `pre-push section '${s.id}' has no valid owner tag (got ${JSON.stringify(
          s.owner,
        )}) — refusing to compose (fail-closed). Tag it consumer|maintainer|both.`,
      );
    }
    return s.owner === 'both' || s.owner === wanted;
  });
}

/** The sections active for the current layout (see {@link composeSections}). */
export function activeSections(isFrameworkRepo: boolean): PrePushSection[] {
  return composeSections(SECTIONS, isFrameworkRepo);
}

/** Exported for principle test 32 (registry completeness + owner validity). */
export { SECTIONS };

async function main(): Promise<void> {
  // Resolve the diff base ONCE, up front — this consumes git's pre-push stdin
  // (which must be read before any other use). All base-scoped sections (§6, §7,
  // §1.7, §8) thread the same ResolvedBase via SectionCtx.
  const rb = resolveBase();

  // Framework-vs-consumer layout signal (SSOT-register presence) — the SINGLE
  // detection axis, derived ONCE here and threaded via ctx.isFrameworkRepo. It drives
  // which owner-classes compose; no section re-derives it (ledger S-5 — lycheeSection
  // and unpinnedToolInstallSection each used to run their own existsSync, so one
  // boolean had three detection points).
  const isFrameworkRepo = existsSync(resolve(REPO_ROOT, SSOT_REL));
  const ctx: SectionCtx = { rb, isFrameworkRepo };

  // Test seam: run a single REGISTERED section in isolation, by its registry id (the
  // §7 anti-tautology end-to-end test sets PREPUSH_ONLY=prior-art so it exercises only
  // the prior-art logic, independent of the other sections' deps/env).
  //
  // Registry-driven since 2026-09-06 (ledger S-6). It used to be eight copy-pasted
  // `if (env === '<id>') { section(); exit(0); }` arms — four of which no test ever
  // set — and an unknown value (a typo like `ask-file-scheme`) fell through to the
  // FULL hook and still exited 0, i.e. a test could believe it had isolated a section
  // while running every maintainer gate. Now: every id in SECTIONS is a seam by
  // construction (no per-section code to forget), and an unmatched value FAILS LOUDLY
  // instead of silently running everything.
  //
  // The seam deliberately looks the section up in SECTIONS, not activeSections(): a
  // test isolating a maintainer section on a consumer-shaped fixture must still be
  // able to run it.
  const only = process.env['PREPUSH_ONLY'];
  if (only !== undefined && only !== '') {
    const section = SECTIONS.find((s) => s.id === only);
    if (!section) {
      die(
        `❌ PREPUSH_ONLY='${only}' matches no pre-push section id.\n` +
          `   Known ids: ${SECTIONS.map((s) => s.id).join(', ')}`,
      );
    }
    await section.run(ctx);
    process.exit(0);
  }

  // Compose ONLY the sections this layout owns, then run them in registry order.
  // A maintainer-only section is never in the consumer composition — it cannot leak.
  const kickoffOnly = isKickoffPublicationPush(ctx);
  if (kickoffOnly)
    process.stdout.write(
      '✓ pre-push: kickoff publication — document/contract checks retained\n',
    );
  for (const section of activeSections(isFrameworkRepo)) {
    await runPushSection(section, ctx, kickoffOnly);
  }

  process.exit(0);
}

/** Preserve raw stdin cardinality: the general parser intentionally tolerates bad lines. */
export function kickoffPushShapeSafe(
  stdin: string,
  hasOverride: boolean,
): boolean {
  const lines = stdin
    .split('\n')
    .map((line) => line.trim())
    .filter(Boolean);
  if (lines.length === 0) return true; // manual/CI invocation still needs a proven tree/range
  if (hasOverride || lines.length !== 1) return false;
  const parts = lines[0].split(/\s+/);
  return (
    parts.length === 4 &&
    /^[a-f0-9]{40}$/.test(parts[1]) &&
    parts[1] !== Z40 &&
    /^[a-f0-9]{40}$/.test(parts[3]) &&
    parts[2].startsWith('refs/') &&
    runCheck('git', ['check-ref-format', parts[2]], {
      env: scrubbedHookEnv(),
      timeoutMs: 10_000,
    }).exitCode === 0
  );
}

/** Reuse the CI classifier over the actual push, only on a clean matching framework tree. */
export function isKickoffPublicationPush(
  ctx: SectionCtx,
  root = REPO_ROOT,
): boolean {
  if (!ctx.isFrameworkRepo || ctx.rb.scopeSafe !== true || !ctx.rb.base)
    return false;
  const git = (...args: string[]) =>
    runCheck('git', args, {
      cwd: root,
      env: scrubbedHookEnv(),
      timeoutMs: 10_000,
    });
  const commit = (ref: string): string | null => {
    const result = git(
      'rev-parse',
      '--verify',
      '--end-of-options',
      `${ref}^{commit}`,
    );
    const sha = result.stdout.trim();
    return result.exitCode === 0 && /^[a-f0-9]{40}$/.test(sha) ? sha : null;
  };
  const base = commit(ctx.rb.base),
    head = commit(ctx.rb.head);
  if (!base || !head || commit('HEAD') !== head) return false;
  if (git('merge-base', '--is-ancestor', base, head).exitCode !== 0)
    return false;
  if (git('diff', '--quiet', head, '--').exitCode !== 0) return false;
  if (git('diff', '--cached', '--quiet', head, '--').exitCode !== 0) return false;
  // A selector/hook edit cannot grant itself a short push, even if it prints a valid token.
  if (
    git(
      'diff',
      '--quiet',
      base,
      head,
      '--',
      'scripts/ci-path-scope.sh',
      'packages/core/hooks/pre-push.ts',
      'packages/core/hooks/pre-push.bundle.mjs',
      '.husky/pre-push',
    ).exitCode !== 0
  )
    return false;
  const result = runCheck(
    'bash',
    ['scripts/ci-path-scope.sh', '--kickoff-range', base, head],
    {
      cwd: root,
      env: scrubbedHookEnv(),
      timeoutMs: 10_000,
    },
  );
  return result.exitCode === 0 && result.stdout.trim() === 'kickoff_only=true';
}

/** Unknown/future sections still run; only these four unrelated suites may be omitted. */
export async function runPushSection(
  section: PrePushSection,
  ctx: SectionCtx,
  kickoffOnly: boolean,
): Promise<void> {
  if (
    kickoffOnly &&
    ctx.isFrameworkRepo &&
    [
      'canonical-source',
      'ir-meta',
      'backends-meta',
      'composition-meta',
    ].includes(section.id)
  ) {
    process.stdout.write(
      `· pre-push ${section.id}: not selected for kickoff-only range\n`,
    );
    return;
  }
  await section.run(ctx);
}

/**
 * Run main() ONLY when this module is the direct CLI entrypoint (the .husky/pre-push
 * dispatcher `exec node --import tsx/esm .../pre-push.ts`), never on import. This lets
 * principle test 32 import the section registry (SECTIONS / activeSections) without
 * executing the hook — the standard Node ESM dual CLI/library idiom (parity with
 * runtime-bridge dispatch.ts, #968). Both paths are canonicalized (worktrees + macOS
 * /tmp reach the file through symlinks).
 */
function isDirectCliInvocation(): boolean {
  const argv1 = process.argv[1];
  if (!argv1) return false;
  try {
    return realpathSync(argv1) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isDirectCliInvocation()) {
  main().catch((err) => {
    process.stderr.write(
      `❌ pre-push hook crashed: ${(err as Error).message}\n`,
    );
    process.exit(1);
  });
}
