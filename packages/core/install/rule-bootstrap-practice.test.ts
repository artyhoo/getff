// rule-bootstrap-cli `--from-practice` arm — ecosystem-wiring W5 (researched-python live path).
//
// The JS live path (FileResearchClient/FileGenerateClient → generate.ts → L4 → install) is
// eslint-only: `engine:'ast-grep'` is parked in the L4 gates ("reserved but not wired —
// deferred per generator-forbid-mvp decision (i)", gate-autofix-clean.ts:121) and install()
// needs Node at install time, which the python lane deliberately does not have. (This sentence
// used to say the lane forbids `.ai-factory/`; since D8/#1169 it ships the agent surface there.)
// The SHIPPED researched-python
// generation contract is the Model A′ lane instead: an `AstgrepResearchedPractice` record →
// `researchedPracticeToNode` bridge → `renderAstgrep` (both pure, proven LG-S1 INC-1/2).
// This arm is the MINIMAL glue making that lane invokable for a CONSUMER: practice JSON →
// rendered rule YAML at `<consumer>/.getff/rules-research/<entryId>.yml`, which the
// python delivery seam (setup.d/45-python.sh) then joins into `.getff/astgrep-rules/`
// on the next install/refresh pass (see backends/astgrep researched-consumer e2e).
//
// Render runs SESSION-SIDE (node available in the research session); the consumer INSTALL
// path stays Node-free — Model A′ §Qa preserved at consumer scope.

import {
  existsSync,
  mkdtempSync,
  mkdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';
import { afterEach, describe, expect, it } from 'vitest';
import { PracticeEntryIdError, PracticeJoinError, runPracticeRender } from './rule-bootstrap-cli.ts';

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(HERE, '../../..');
/** The LG-S1 committed practice record — the realistic researched python convention (yaml.load). */
const PRACTICE_FIXTURE = resolve(
  HERE,
  '../synthesizer/fixtures/live-generation/getff-researched-no-yaml-load.practice.json',
);
/** The LG-S1 committed rendered artifact — render-parity oracle (same pure plan pipeline). */
const RENDERED_FIXTURE = resolve(
  HERE,
  '../synthesizer/fixtures/live-generation/firing/rules/getff-researched-no-yaml-load.yml',
);
const RULE_ID = 'getff-researched-no-yaml-load';

/** Resolve the tsx binary across CI install layouts. Sibling to the same helper in
 *  backends/astgrep/researched-live-path.test.ts: the per-dir CI jobs install packages/core deps
 *  only (`npm ci --prefix packages/core`), so tsx lands in packages/core/node_modules/.bin/tsx
 *  before any repo-root hoist (`npm install`). `npx --no-install tsx` from REPO_ROOT walks up from
 *  the root bin only and can miss the core-local bin (exiting non-zero). Spawn the resolved bin
 *  directly: prefer the core-local bin, fall back to a root hoist, then PATH. Never skips. */
function tsxBin(): string {
  const candidates = [
    join(REPO_ROOT, 'packages/core/node_modules/.bin/tsx'),
    join(REPO_ROOT, 'node_modules/.bin/tsx'),
  ];
  return candidates.find((c) => existsSync(c)) ?? 'tsx';
}

const tmpDirs: string[] = [];
function freshConsumer(): string {
  const dir = mkdtempSync(join(tmpdir(), 'rb-practice-'));
  tmpDirs.push(dir);
  writeFileSync(join(dir, 'pyproject.toml'), '[project]\nname = "scratch"\nversion = "0"\n');
  return dir;
}
afterEach(() => {
  for (const d of tmpDirs.splice(0)) rmSync(d, { recursive: true, force: true });
});

function renderedPathOf(consumer: string): string {
  return join(consumer, '.getff', 'rules-research', `${RULE_ID}.yml`);
}

describe('runPracticeRender — practice JSON → rendered rule YAML on the consumer', () => {
  it('renders the committed yaml.load practice record byte-identical to the committed artifact', () => {
    const consumer = freshConsumer();
    const result = runPracticeRender({
      consumerRoot: consumer,
      fromPractice: PRACTICE_FIXTURE,
      log: () => {},
    });

    expect(result.mode).toBe('practice-render');
    expect(result.rendered.map((r) => r.entryId)).toEqual([RULE_ID]);
    expect(result.researchOnly).toEqual([]);

    const written = renderedPathOf(consumer);
    expect(existsSync(written)).toBe(true);
    // Render parity: the SAME pure plan pipeline (bridge + renderAstgrep) the framework's
    // drift gate locks — the consumer-side render can never diverge from the committed lane.
    expect(readFileSync(written, 'utf8')).toBe(readFileSync(RENDERED_FIXTURE, 'utf8'));
  });

  it('accepts a DIRECTORY of *.practice.json records (the .getff/rules-research home)', () => {
    const consumer = freshConsumer();
    const recDir = join(consumer, '.getff', 'rules-research');
    mkdirSync(recDir, { recursive: true });
    writeFileSync(
      join(recDir, `${RULE_ID}.practice.json`),
      readFileSync(PRACTICE_FIXTURE, 'utf8'),
    );

    const result = runPracticeRender({
      consumerRoot: consumer,
      fromPractice: recDir,
      log: () => {},
    });
    expect(result.rendered.map((r) => r.entryId)).toEqual([RULE_ID]);
    expect(readFileSync(renderedPathOf(consumer), 'utf8')).toBe(
      readFileSync(RENDERED_FIXTURE, 'utf8'),
    );
  });

  it('MAJOR-1 degrade-not-inert: a non-expressible practice → research-only finding, NO file written', () => {
    const consumer = freshConsumer();
    const practice = JSON.parse(readFileSync(PRACTICE_FIXTURE, 'utf8')) as Record<string, unknown>;
    practice['entryId'] = 'getff-researched-mutable-default-arg';
    practice['kind'] = 'def'; // outside EXPRESSIBLE_KINDS — §Qb frozen-IR ceiling
    const rec = join(consumer, 'bad.practice.json');
    writeFileSync(rec, JSON.stringify(practice));

    const logged: string[] = [];
    const result = runPracticeRender({
      consumerRoot: consumer,
      fromPractice: rec,
      log: (m) => logged.push(m),
    });

    expect(result.rendered).toEqual([]);
    expect(result.researchOnly).toHaveLength(1);
    expect(result.researchOnly[0].reason).toBe('not-expressible');
    expect(existsSync(join(consumer, '.getff', 'rules-research'))).toBe(false);
    // The degrade is LOUD, never silent (mirrors withManualDrop).
    expect(logged.join('\n')).toContain('getff-researched-mutable-default-arg');
  });

  it('trust gate: a practice with non-allowlisted provenance → research-only, NO file written', () => {
    const consumer = freshConsumer();
    const practice = JSON.parse(readFileSync(PRACTICE_FIXTURE, 'utf8')) as Record<string, unknown>;
    practice['provenance'] = [
      { url: 'https://evil.example.com/docs', allowlistKey: 'pyyaml', fetchedAt: '2026-07-11T00:00:00.000Z' },
    ];
    const rec = join(consumer, 'spoofed.practice.json');
    writeFileSync(rec, JSON.stringify(practice));

    const result = runPracticeRender({
      consumerRoot: consumer,
      fromPractice: rec,
      log: () => {},
    });
    expect(result.rendered).toEqual([]);
    expect(result.researchOnly).toHaveLength(1);
    expect(result.researchOnly[0].reason).toBe('provenance-rejected');
    expect(existsSync(renderedPathOf(consumer))).toBe(false);
  });

  it('throws on a directory with zero *.practice.json (degrade+guidance handled by the CLI catch)', () => {
    const consumer = freshConsumer();
    const empty = join(consumer, 'nothing-here');
    mkdirSync(empty, { recursive: true });
    expect(() =>
      runPracticeRender({ consumerRoot: consumer, fromPractice: empty, log: () => {} }),
    ).toThrow(/practice/i);
  });
});

// ── SECURITY (W5 rework, MAJOR): entryId is consumer-authored input that becomes a FILENAME. ──────
// Before the fix, `writeFileSync(join(outDir, `${entryId}.yml`))` used the record's entryId verbatim:
// a traversal id (`../..`-segments) wrote OUTSIDE .getff/rules-research (arbitrary file write under
// the consumer root and beyond), and a crafted id could silently clobber existing files. The fix
// refuses any entryId not matching the shipped rule-id slug convention (^[a-z][a-z0-9-]*$ —
// starters `getff-no-eval`…, researched `getff-researched-no-yaml-load`) BEFORE any fs use, plus a
// belt-and-braces resolved-path containment check (ackfilepath/resolvedWithinRoot posture).
// @arm:B2:neg value-guard-containment (the arm's ORIGIN surface per spec §3.2 B2:
// safeRenderedPath in rule-bootstrap-cli.ts — the W5 #1082 unsanitized-entryId
// arbitrary-write traversal, fixed with the safe-slug gate + resolved-path
// containment. Traversal `../../pwned` and separator `evil/nested` ids are
// REFUSED loudly BEFORE any fs use. RED re-observed at jig time via a
// temporarily-inverted `.not.toThrow()` — observed failing with
// "PracticeEntryIdError: unsafe practice entryId \"../../pwned\": not a
// rule-id slug"; inversion reverted.)
describe('entryId filesystem safety — traversal/clobber shapes REFUSED before any fs use', () => {
  function practiceWithId(entryId: string): Record<string, unknown> {
    const practice = JSON.parse(readFileSync(PRACTICE_FIXTURE, 'utf8')) as Record<string, unknown>;
    practice['entryId'] = entryId;
    return practice;
  }

  it('traversal entryId (`../../pwned`) → REFUSED loudly, NOTHING written anywhere', () => {
    const consumer = freshConsumer();
    const rec = join(consumer, 'traversal.practice.json');
    writeFileSync(rec, JSON.stringify(practiceWithId('../../pwned')));

    expect(() =>
      runPracticeRender({ consumerRoot: consumer, fromPractice: rec, log: () => {} }),
    ).toThrow(PracticeEntryIdError);
    // The traversal target (.getff/rules-research/../../pwned.yml = <consumer>/pwned.yml) must
    // NOT exist, and the output dir must not have been created either (refuse BEFORE fs use).
    expect(existsSync(join(consumer, 'pwned.yml'))).toBe(false);
    expect(existsSync(join(consumer, '.getff', 'rules-research'))).toBe(false);
  });

  it('path-separator entryId (`evil/nested`) → REFUSED (error names the entryId contract)', () => {
    const consumer = freshConsumer();
    const rec = join(consumer, 'separator.practice.json');
    writeFileSync(rec, JSON.stringify(practiceWithId('evil/nested')));

    // Asserting the MESSAGE (not just any throw): pre-fix this path died with an incidental
    // fs ENOENT — the refusal must be the deliberate entryId gate, not a filesystem accident.
    expect(() =>
      runPracticeRender({ consumerRoot: consumer, fromPractice: rec, log: () => {} }),
    ).toThrow(/entryId/);
    expect(existsSync(join(consumer, '.getff', 'rules-research'))).toBe(false);
  });

  // @arm:B2:pos value-guard-containment (the safe-slug-format half of the B2
  // Check on this surface: a valid rule-id slug passes the gate unchanged and
  // renders inside .getff/rules-research — the pairing control proving the
  // traversal/separator refusals above are the deliberate gate, not a
  // gate-everything accident)
  it('valid slug entryId passes the gate unchanged (the committed convention renders)', () => {
    const consumer = freshConsumer();
    const result = runPracticeRender({
      consumerRoot: consumer,
      fromPractice: PRACTICE_FIXTURE,
      log: () => {},
    });
    expect(result.rendered.map((r) => r.entryId)).toEqual([RULE_ID]);
    expect(existsSync(renderedPathOf(consumer))).toBe(true);
  });
});

describe('rule-bootstrap-cli --from-practice — real CLI invocation', () => {
  const CLI = join(REPO_ROOT, 'packages/core/install/rule-bootstrap-cli.ts');

  it.each(['ordinary', 'with space'])('renders identical rule and provenance for equivalent roots in %s paths', { timeout: 120_000 }, (name) => {
    const parent = freshConsumer();
    const consumer = join(parent, name);
    mkdirSync(consumer);
    const rule = renderedPathOf(consumer);
    const fragment = join(consumer, '.ai-factory', 'synthesizer-output', 'generation-context', 'python', `${RULE_ID}.json`);
    const invoke = (root: string) => spawnSync(
      tsxBin(), [CLI, '--strict', '--from-practice', PRACTICE_FIXTURE, '--consumer-root', root],
      { cwd: consumer, encoding: 'utf8' },
    );

    const absolute = invoke(consumer);
    expect(absolute.status, absolute.stderr).toBe(0);
    const expectedRule = readFileSync(rule, 'utf8');
    const expectedFragment = readFileSync(fragment, 'utf8');
    expect(expectedRule).toBe(readFileSync(RENDERED_FIXTURE, 'utf8'));
    expect(JSON.parse(expectedFragment).provenance.length).toBeGreaterThan(0);
    rmSync(rule);
    rmSync(fragment);

    const relative = invoke('.');
    expect(relative.status, relative.stderr).toBe(0);
    expect(readFileSync(rule, 'utf8')).toBe(expectedRule);
    expect(readFileSync(fragment, 'utf8')).toBe(expectedFragment);
  });

  it.each(['../../pwned', 'evil/nested', 'absolute'])('refuses unsafe id %s before any output with a relative root', { timeout: 120_000 }, (entryId) => {
    const consumer = freshConsumer();
    const records = join(consumer, 'records');
    mkdirSync(records);
    const practice = JSON.parse(readFileSync(PRACTICE_FIXTURE, 'utf8')) as Record<string, unknown>;
    writeFileSync(join(records, 'a.practice.json'), JSON.stringify(practice));
    writeFileSync(join(records, 'b.practice.json'), JSON.stringify({ ...practice, entryId: entryId === 'absolute' ? join(consumer, 'pwned') : entryId }));
    const result = spawnSync(
      tsxBin(), [CLI, '--strict', '--from-practice', records, '--consumer-root', '.'],
      { cwd: consumer, encoding: 'utf8' },
    );
    expect(result.status).toBe(1);
    expect(result.stderr).toMatch(/unsafe practice entryId/);
    expect(existsSync(join(consumer, '.getff', 'rules-research'))).toBe(false);
    expect(existsSync(join(consumer, '.ai-factory', 'synthesizer-output'))).toBe(false);
    expect(existsSync(join(consumer, 'pwned.yml'))).toBe(false);
  });

  // @arm:B2:pos value-guard-containment (CLI-seam positive control: the committed
  // safe-slug record renders end-to-end through the real entrypoint with exit 0 —
  // pairs the non-zero traversal refusal below)
  it('renders + writes via the real entrypoint (exit 0, JSON summary on stdout)', { timeout: 120_000 }, () => {
    const consumer = freshConsumer();
    const r = spawnSync(
      tsxBin(),
      [CLI, '--consumer-root', consumer, '--from-practice', PRACTICE_FIXTURE],
      { cwd: REPO_ROOT, encoding: 'utf8' },
    );
    expect(r.status).toBe(0);
    const out = JSON.parse(r.stdout) as { mode: string; rendered: { entryId: string }[] };
    expect(out.mode).toBe('practice-render');
    expect(out.rendered.map((x) => x.entryId)).toEqual([RULE_ID]);
    expect(existsSync(renderedPathOf(consumer))).toBe(true);
  });

  // @arm:B2:neg value-guard-containment (CLI seam: the same traversal entryId is
  // a HARD non-zero refusal on the real entrypoint — never the rc=0
  // degrade-with-guidance contract. RED re-observed at jig time via a
  // temporarily-inverted `expect(r.status).toBe(0)` — observed failing with
  // "expected 1 to be +0"; inversion reverted.)
  it('unsafe entryId → CLI exits NON-ZERO even without --strict (security refusal, not a degrade)', { timeout: 120_000 }, () => {
    const consumer = freshConsumer();
    const practice = JSON.parse(readFileSync(PRACTICE_FIXTURE, 'utf8')) as Record<string, unknown>;
    practice['entryId'] = '../../pwned';
    const rec = join(consumer, 'traversal.practice.json');
    writeFileSync(rec, JSON.stringify(practice));

    const r = spawnSync(
      tsxBin(),
      [CLI, '--consumer-root', consumer, '--from-practice', rec],
      { cwd: REPO_ROOT, encoding: 'utf8' },
    );
    // The degrade contract (rc=0, never abort install) does NOT apply to an attack-shaped input:
    // an unsafe entryId is refused with a loud error and a hard non-zero exit.
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/entryId/);
    expect(existsSync(join(consumer, 'pwned.yml'))).toBe(false);
  });

  it('refuses --from-practice combined with --from-research/--from-selection (authoring error)', { timeout: 120_000 }, () => {
    const consumer = freshConsumer();
    const r = spawnSync(
      tsxBin(),
      [
        CLI,
        '--consumer-root', consumer,
        '--from-practice', PRACTICE_FIXTURE,
        '--from-research', PRACTICE_FIXTURE,
        '--strict',
      ],
      { cwd: REPO_ROOT, encoding: 'utf8' },
    );
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/--from-practice/);
    expect(existsSync(renderedPathOf(consumer))).toBe(false);
  });
});

// ── A7-4 (ledger-1597-fixes): the PF-1 join is validated BEFORE the first write. ─────────────
// Pre-fix order: every rendered .yml was written FIRST, THEN the fragment loop's defensive PF-1
// throw fired — a rendered + research-only pair sharing an entryId (invisible to the plan-time
// dup guard, which iterates `rendered` only) left the .yml on disk with NO generation-context
// fragment and was reported as "practice record invalid or unreadable" with rc=0. Post-fix the
// whole plan (entryId gates + PF-1 join) is validated before the first write: a park writes
// NOTHING, prints the PF-1 park reason (real counts + entryId), exits NON-ZERO.
//
// The 0-record join shape (rendered entryId absent from records) is UNREACHABLE through the
// public API: plan.rendered entryIds are sourced FROM the records (research-to-node.ts sets
// node.id = practice.entryId; render-researched-astgrep.ts sets rendered.entryId = node.id), so
// the match count is ≥1 by construction — only the ≥2 shape is reachable, and it is covered
// below. No exported-internal jig was added for the 0-shape; the join gate stays private.
describe('A7-4 — PF-1 join validated before the first write (park writes nothing, exits non-zero)', () => {
  const CLI_A74 = join(REPO_ROOT, 'packages/core/install/rule-bootstrap-cli.ts');

  /** Two records sharing an entryId: one fully expressible, one pattern-less (→ research-only,
   *  `not-expressible`, pattern=absent). The plan-time dup guard sees `rendered` entries only,
   *  so this shape reaches the render loop — exactly the A7-4 hole. */
  function dupEntryIdDir(consumer: string): string {
    const recDir = join(consumer, 'records');
    mkdirSync(recDir, { recursive: true });
    const valid = JSON.parse(readFileSync(PRACTICE_FIXTURE, 'utf8')) as Record<string, unknown>;
    writeFileSync(join(recDir, 'a.practice.json'), JSON.stringify(valid));
    const patternless = { ...valid };
    delete patternless['pattern']; // JSON.stringify drops it → not single-pattern-expressible
    writeFileSync(join(recDir, 'b.practice.json'), JSON.stringify(patternless));
    return recDir;
  }

  it('unit: rendered+research-only pair sharing an entryId → PracticeJoinError, NOTHING written', () => {
    const consumer = freshConsumer();
    const recDir = dupEntryIdDir(consumer);
    expect(() =>
      runPracticeRender({ consumerRoot: consumer, fromPractice: recDir, log: () => {} }),
    ).toThrow(PracticeJoinError);
    // The park leaves the consumer untouched: no rendered .yml, no output dir created
    // (directory creation moved after validation completes).
    expect(existsSync(renderedPathOf(consumer))).toBe(false);
    expect(existsSync(join(consumer, '.getff', 'rules-research'))).toBe(false);
  });

  // @arm:B2:neg-shaped park contract (A7-4): the CLI must NOT report a park as the rc=0
  // "invalid or unreadable" degrade. RED on base: the same fixture wrote the .yml and exited 0.
  it('cli: dup-entryId records → NON-ZERO exit, PF-1 park on stderr, no .yml written', { timeout: 120_000 }, () => {
    const consumer = freshConsumer();
    const recDir = dupEntryIdDir(consumer);
    const r = spawnSync(
      tsxBin(),
      [CLI_A74, '--consumer-root', consumer, '--from-practice', recDir],
      { cwd: REPO_ROOT, encoding: 'utf8' },
    );
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/PF-1 park/);
    expect(r.stderr).toMatch(/found 2/); // the real reason: expected exactly 1, found 2
    expect(existsSync(renderedPathOf(consumer))).toBe(false);
  });

  // The other half of the A7-4 message split: a GENUINELY unreadable record keeps the
  // rc=0 degrade-with-guidance contract — the park path must not have swallowed it.
  it('cli: genuinely unreadable record keeps the rc=0 degrade contract (message unchanged)', { timeout: 120_000 }, () => {
    const consumer = freshConsumer();
    const rec = join(consumer, 'broken.practice.json');
    writeFileSync(rec, '{ not json');
    const r = spawnSync(
      tsxBin(),
      [CLI_A74, '--consumer-root', consumer, '--from-practice', rec],
      { cwd: REPO_ROOT, encoding: 'utf8' },
    );
    expect(r.status).toBe(0);
    expect(r.stderr).toMatch(/invalid or unreadable/);
  });
});

// P2 G6 (one-button, operator log entry 26 point 4): the LIVE arm used to exit 0 on a rejected
// research plan, so setup.d/80-rule-bootstrap.sh (which notes NOT wired only on rc≠0) ended the
// install «✅ complete» with no line naming the rejected plan. A rejected artefact now exits 3;
// --strict keeps exit 1. RED on base: status 0.
describe('live arm — a rejected research plan is a non-zero exit, never a silent pass', () => {
  const CLI = join(REPO_ROOT, 'packages/core/install/rule-bootstrap-cli.ts');
  const rejectedPlan = (consumer: string): string[] => {
    const research = join(consumer, 'research.json');
    const selection = join(consumer, 'selection.json');
    writeFileSync(research, '{}'); // no framework/version/patterns → ResearchPlanError
    writeFileSync(selection, '{}');
    return ['--consumer-root', consumer, '--from-research', research, '--from-selection', selection];
  };

  it('cli: invalid research plan → exit 3 with the rejection reason on stderr', { timeout: 120_000 }, () => {
    const consumer = freshConsumer();
    const r = spawnSync(tsxBin(), [CLI, ...rejectedPlan(consumer)], { cwd: REPO_ROOT, encoding: 'utf8' });
    expect(r.status).toBe(3);
    expect(r.stderr).toMatch(/Invalid ResearchPlan: .*framework/);
  });

  it('cli --strict: the same plan keeps exit 1', { timeout: 120_000 }, () => {
    const consumer = freshConsumer();
    const r = spawnSync(tsxBin(), [CLI, ...rejectedPlan(consumer), '--strict'], {
      cwd: REPO_ROOT,
      encoding: 'utf8',
    });
    expect(r.status).toBe(1);
  });
});
