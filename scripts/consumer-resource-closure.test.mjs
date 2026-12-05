import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, existsSync, readFileSync, readdirSync, writeFileSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { createHash } from 'node:crypto';
const root = resolve(import.meta.dirname, '..');
const { cardBadFlagPrefixOf, npxPoison } = await import('./lib/review-sidecar-card.mjs');
// A real core setup measured 66.49 s on the maintainer Mac (2026-10-18).
// Keep the full installer and all assertions; allow its companion detection to finish.
const INSTALL_TIMEOUT_MS = 120_000;
function assertReviewClosure(dir) {
  const closure = ['package.json', 'src/backend.ts', 'src/cli/aifHttp.ts', 'src/cli/cliEntry.ts',
    'src/cli/ocrTrustedReview.ts', 'src/ocrCoverage.ts', 'src/types.ts'].sort();
  const deliveredTree = [];
  const walk = rel => {
    for (const ent of readdirSync(join(dir, '.agents/tools/runtime-bridge', rel), { withFileTypes: true })) {
      const child = rel ? `${rel}/${ent.name}` : ent.name;
      if (ent.isDirectory()) walk(child); else deliveredTree.push(child);
    }
  };
  walk('');
  assert.deepEqual(deliveredTree.sort(), closure, 'review card must deliver exactly the measured OCR closure');
}

function provideProjectTsx(dir) {
  mkdirSync(join(dir, 'node_modules/.bin'), { recursive: true });
  symlinkSync(join(root, 'node_modules/tsx'), join(dir, 'node_modules/tsx'), 'dir');
  symlinkSync('../tsx/dist/cli.mjs', join(dir, 'node_modules/.bin/tsx'), 'file');
}

test('one core install delivers both interfaces and mandatory read-only role resources', t => {
  const dir = mkdtempSync(join(tmpdir(), 'consumer closure space '));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  mkdirSync(join(dir, '.codex'), { recursive: true });
  const userConfig = '# user-owned\nmodel = "gpt-6.1-sol"\n';
  writeFileSync(join(dir, '.codex/config.toml'), userConfig);
  const install = (...flags) => spawnSync('bash', [join(root, 'setup'), 'generic', '--profile', 'core', ...flags],
    { cwd: dir, encoding: 'utf8', input: '', timeout: INSTALL_TIMEOUT_MS, maxBuffer: 4 * 1024 * 1024 });
  let r = install(); assert.equal(r.status, 0, r.stderr + r.stdout);
  for (const file of ['.claude/agents/docs-form-auditor.md', '.agents/skills/docs-form-auditor/SKILL.md',
    '.codex/hooks.json', '.agents/roles/resources/docs-form-auditor/check-report.mjs',
    '.agents/roles/resources/docs-form-auditor/criteria-card.md',
    'scripts/docs-check.mjs', 'scripts/lib/mermaid-allowlist.mjs', 'docs/site-quality/vale/.vale.ini',
    '.agents/tools/docs/markdownlint-cli2.bundle.mjs',
    '.agents/tools/install/rule-bootstrap-cli.bundle.mjs', '.agents/tools/validator/gate-single-token-diff.ts',
    '.agents/tools/research/research-plan.schema.json', '.agents/tools/research/research-allowlist.schema.json',
    '.agents/tools/research/multi-tenant-hosts.json', '.agents/tools/ir/convention-node.schema.json',
    '.agents/tools/synthesizer/synthesis-plan.schema.json']) assert.ok(existsSync(join(dir, file)), file);
  assert.ok(!existsSync(join(dir, '.agents/procedures/docs-author/SKILL.md')), 'support data does not promote contributor workflow');
  assert.ok(!existsSync(join(dir, '.agents/tools/runtime-bridge/src/cli/park.ts')), 'factory capability stays gated');
  assertReviewClosure(dir);
  // F3 (c2-native-findings-closure-20261103): the ACTUAL shipped card — the one this
  // install delivered — must run from the consumer's OWN cwd; the authoring checkout's
  // module resolution may not stand in for it. The install above declined the offered
  // devDependencies (empty stdin), so the consumer has no node_modules yet: first the
  // card's loader guard must refuse (no npx cache / ancestor fallback — a recording
  // fake-npx PATH proves no npx mediation), and only after tsx is deliberately provided
  // at the project root may the delivered entry load through the card's own loader.
  const deliveredCards = [
    ['delivered role card', readFileSync(join(dir, '.claude/agents/review-sidecar.md'), 'utf8')],
    ['delivered aif-review skill-context', readFileSync(join(dir, '.ai-factory/skill-context/aif-review/SKILL.md'), 'utf8')],
  ];
  const poison = npxPoison();
  for (const [name, card] of deliveredCards) {
    const missing = spawnSync('bash', ['-c', cardBadFlagPrefixOf(card)],
      { cwd: dir, encoding: 'utf8', timeout: 30_000, env: poison.env });
    assert.equal(missing.status, 1,
      `${name}: missing project-local loader must exit 1 (got ${missing.status})\nstderr: ${missing.stderr}\nstdout: ${missing.stdout}`);
    assert.match(missing.stderr, /^producer never executed: no project-local tsx loader at .*node_modules\/\.bin\/tsx /m,
      `${name}: the loader guard must fire from the consumer's own cwd`);
    assert.ok(!((missing.stderr + missing.stdout).includes('[runtime-bridge]')),
      `${name}: the producer must not execute while the loader is absent`);
  }
  assert.ok(!poison.ran(), 'declined dev-deps must not push a delivered card into any npx-mediated loader');
  // Deliberate local tsx (the offered core devDependencies, linked offline from this
  // checkout — Node resolves the symlink's real target, no registry fetch): NOW the
  // delivered entry must load through the card's own loader and reach the producer
  // arg parser with the benign bad flag.
  provideProjectTsx(dir);
  const bad = spawnSync('bash', ['-c', cardBadFlagPrefixOf(deliveredCards[0][1])],
    { cwd: dir, encoding: 'utf8', timeout: 60_000, env: poison.env });
  assert.equal(bad.status, 1,
    `bad invocation of the delivered producer must exit 1 (got ${bad.status})\nstderr: ${bad.stderr}\nstdout: ${bad.stdout}`);
  assert.match(bad.stderr, /producer entry: \.agents\/tools\/runtime-bridge\/src\/cli\/ocrTrustedReview\.ts; loader: project-local tsx \([^)]*node_modules\/\.bin\/tsx\)/,
    'the receipt must name the installed consumer entry + the project-local loader');
  assert.match(bad.stderr, /\[runtime-bridge\] ocrTrustedReview: Unknown option '--definitely-not-an-option'/);
  assert.ok(!poison.ran(), 'the delivered card must run its own project-local loader, never npx');
  assert.equal(readFileSync(join(dir, '.codex/config.toml'), 'utf8'), userConfig);
  const intake = 'scripts/getff-codex-pr-review.mjs';
  for (const card of ['.agents/roles/review-sidecar.md', '.ai-factory/skill-context/aif-review/SKILL.md']) {
    const instructions = readFileSync(join(dir, card), 'utf8');
    const [caller, coldReviewer] = instructions.split('The **cold reviewer** receives only');
    assert.match(caller, /foreground `aif-review` caller runs [^\n]+ before dispatching `review-sidecar`/);
    assert.ok(caller.includes('node ' + intake), card);
    assert.match(coldReviewer, /real diff and neutral remaining scope/);
    assert.match(coldReviewer, /do not fetch hosted evidence/);
    assert.match(caller, /connected GitHub tools/);
    assert.match(caller, /reviews\[\]\.body/);
    assert.match(caller, /reviewedBase: null/);
  }
  assert.deepEqual(readFileSync(join(dir, intake)), readFileSync(join(root, intake)));
  // A consumer without GitHub CLI can still do its ordinary review.
  r = spawnSync(process.execPath, [join(dir, intake)], {
    cwd: dir, encoding: 'utf8', env: { ...process.env, PATH: '' },
  });
  assert.equal(r.status, 0, r.stderr + r.stdout);
  assert.equal(JSON.parse(r.stdout).status, 'unavailable');
  const checker = join(dir, 'scripts/docs-check.mjs');
  r = spawnSync('node', [checker, '--help'], { cwd: dir, encoding: 'utf8' });
  assert.equal(r.error, undefined);
  assert.equal(r.status, 0, r.stderr + r.stdout);
  assert.match(r.stderr, /header comment of scripts\/docs-check\.mjs for the full contract/);
  const lint = join(dir, '.agents/tools/docs/markdownlint-cli2.bundle.mjs');
  const page = join(dir, 'lint fixture with spaces.md');
  writeFileSync(page, '# Good\n\nPlain text.\n');
  const runLint = () => spawnSync('node', [lint, page], { cwd: dir, encoding: 'utf8' });
  r = runLint(); assert.equal(r.status, 0, r.stderr + r.stdout);
  writeFileSync(page, '#Bad\nText\n');
  r = runLint(); assert.equal(r.status, 1, r.stderr + r.stdout);
  assert.match(r.stderr + r.stdout, /MD018|MD041/);
  mkdirSync(join(dir, 'docs/site/guides'), { recursive: true });
  writeFileSync(join(dir, 'docs/site/guides/lint.md'), '#Bad\nText\n');
  const nested = join(dir, 'nested cwd with spaces');
  mkdirSync(nested);
  const runStrict = () => spawnSync('node', [checker, '--strict', '--json', join(dir, 'docs/site/guides/lint.md')],
    { cwd: nested, encoding: 'utf8' });
  r = runStrict(); assert.equal(r.status, 1, r.stderr + r.stdout);
  let findings = JSON.parse(r.stdout);
  assert.equal(findings.populations.pages.length, 1, 'an absolute file alias from nested cwd stays in the bound population');
  assert.ok(findings.errors.some(e => e.rule === 'markdownlint'),
    'the real installed docs gate must execute its delivered linter, even if other checks fail');
  const declared = '{"devDependencies":{"markdownlint-cli2":"0.0.0-fixture"}}\n';
  writeFileSync(join(dir, 'package.json'), declared);
  r = runStrict(); assert.equal(r.status, 1, r.stderr + r.stdout);
  findings = JSON.parse(r.stdout);
  assert.ok(findings.errors.some(e => e.file === '(markdownlint)' && e.rule === 'docs-check.tool-absent'),
    'an unavailable declared project version must not silently fall back to the framework version');
  const projectTool = join(dir, 'node_modules/markdownlint-cli2');
  mkdirSync(join(projectTool, 'dist'), { recursive: true });
  mkdirSync(join(projectTool, 'bin'), { recursive: true });
  writeFileSync(join(projectTool, 'package.json'), JSON.stringify({ name: 'markdownlint-cli2',
    version: '0.0.0-fixture', type: 'module', exports: './dist/index.mjs',
    bin: { 'markdownlint-cli2': './bin/project-owned.mjs' } }));
  writeFileSync(join(projectTool, 'dist/index.mjs'), 'export {};\n');
  writeFileSync(join(projectTool, 'bin/project-owned.mjs'),
    'process.stderr.write("PROJECT_SELECTED_CLI_FIXTURE\\n"); process.exit(17);\n');
  r = runStrict(); assert.equal(r.status, 1, r.stderr + r.stdout);
  findings = JSON.parse(r.stdout);
  assert.ok(findings.errors.some(e => e.message.includes('PROJECT_SELECTED_CLI_FIXTURE')),
    'project bin metadata, including a different layout, wins over the framework fallback');
  for (const bin of ['.', '..', '', './dist']) {
    writeFileSync(join(projectTool, 'package.json'), JSON.stringify({ name: 'markdownlint-cli2',
      version: '0.0.0-fixture', type: 'module', exports: './dist/index.mjs', main: './dist/index.mjs',
      bin: { 'markdownlint-cli2': bin } }));
    r = runStrict(); assert.equal(r.status, 1, r.stderr + r.stdout);
    findings = JSON.parse(r.stdout);
    assert.ok(findings.errors.some(e => e.file === '(markdownlint)' && e.rule === 'docs-check.tool-absent'),
      `invalid project CLI ${JSON.stringify(bin)} must not run the API directory as a clean lint`);
  }
  writeFileSync(join(projectTool, 'package.json'), JSON.stringify({ name: 'markdownlint-cli2',
    version: '0.0.0-fixture', type: 'module', exports: './dist/index.mjs',
    bin: { 'markdownlint-cli2': './bin/project-owned.mjs' } }));
  writeFileSync(join(projectTool, 'dist/package.json'), 'null\n');
  r = runStrict(); assert.equal(r.status, 1, r.stderr + r.stdout);
  findings = JSON.parse(r.stdout);
  assert.ok(findings.errors.some(e => e.file === '(markdownlint)' && e.rule === 'docs-check.tool-absent'),
    'a non-object nearer package manifest preserves the structured failure contract');
  rmSync(join(projectTool, 'dist/package.json'));
  writeFileSync(join(dir, 'package.json'), 'null\n');
  r = runStrict(); assert.equal(r.status, 1, r.stderr + r.stdout);
  findings = JSON.parse(r.stdout);
  assert.ok(findings.errors.some(e => e.file === '(markdownlint)' && e.rule === 'docs-check.tool-absent'),
    'a non-object project manifest preserves the machine-readable strict failure contract');
  writeFileSync(join(dir, 'package.json'), declared);
  const lintConfig = '{"default":false,"MD018":false,"MD041":false}\n';
  writeFileSync(join(dir, '.markdownlint.json'), lintConfig);
  r = runLint(); assert.equal(r.status, 0, r.stderr + r.stdout);
  writeFileSync(checker, '// consumer customization\n');
  writeFileSync(`${checker}.override.md`, '# Consumer-owned docs checker\n');
  r = install('--refresh'); assert.equal(r.status, 0, r.stderr + r.stdout);
  assert.match(r.stdout, /Mode: --refresh \(framework-owned artefacts; consumer files preserved\)/,
    'the documented setup entry must reach the refresh lane, not silently repeat install');
  assert.doesNotMatch(r.stdout, /▶ Companions|▶ Runtime-bridge/,
    'project refresh must not invoke machine companion or runtime setup');
  assert.equal(readFileSync(checker, 'utf8'), '// consumer customization\n');
  assert.equal(readFileSync(join(dir, '.codex/config.toml'), 'utf8'), userConfig);
  assert.equal(readFileSync(join(dir, '.markdownlint.json'), 'utf8'), lintConfig);
  assert.equal(readFileSync(join(dir, 'package.json'), 'utf8'), declared);
});

test('Python, Go and Cargo ship the OCR producer for the installed aif-review card without a sidecar', t => {
  const consumers = mkdtempSync(join(tmpdir(), 'non-npm review closure '));
  t.after(() => rmSync(consumers, { recursive: true, force: true }));
  for (const stack of ['python', 'go', 'cargo']) {
    const dir = join(consumers, stack);
    mkdirSync(dir);
    const install = spawnSync('bash', ['-c', [
      'source "$REPO_ROOT/tests/install-sh/snapshot.sh"',
      'install_into_fixture "$1" "$2" greenfield',
    ].join('\n'), 'install-fixture', dir, stack], {
      cwd: dir, env: { ...process.env, REPO_ROOT: root }, encoding: 'utf8',
      timeout: INSTALL_TIMEOUT_MS, maxBuffer: 4 * 1024 * 1024,
    });
    assert.equal(install.status, 0, install.stderr + install.stdout);
    const card = readFileSync(join(dir, '.ai-factory/skill-context/aif-review/SKILL.md'), 'utf8');
    assert.ok(!existsSync(join(dir, '.agents/roles/review-sidecar.md')), stack);
    assert.ok(!existsSync(join(dir, 'package.json')), stack);
    assertReviewClosure(dir);
    provideProjectTsx(dir);
    const result = spawnSync('bash', ['-c', cardBadFlagPrefixOf(card)], { cwd: dir, encoding: 'utf8', timeout: 30_000 });
    assert.equal(result.status, 1, result.stderr + result.stdout);
    assert.match(result.stderr, /producer entry: \.agents\/tools\/runtime-bridge\/src\/cli\/ocrTrustedReview\.ts/);
    assert.match(result.stderr, /\[runtime-bridge\] ocrTrustedReview: Unknown option '--definitely-not-an-option'/);
  }
});

test('factory advertised runtime paths resolve without requiring a running Docker daemon', t => {
  const dir = mkdtempSync(join(tmpdir(), 'factory closure space '));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const r = spawnSync('bash', [join(root, 'setup'), 'generic', '--profile', 'factory'],
    { cwd: dir, encoding: 'utf8', input: '', timeout: INSTALL_TIMEOUT_MS, maxBuffer: 4 * 1024 * 1024 });
  assert.equal(r.status, 0, r.stderr + r.stdout);
  for (const name of ['questions', 'harvest', 'park', 'answer'])
    assert.ok(existsSync(join(dir, `.agents/tools/runtime-bridge/src/cli/${name}.ts`)), name);
  assert.ok(existsSync(join(dir, '.agents/tools/runtime-bridge/scripts/bridge-health.sh')));
  assert.ok(existsSync(join(dir, 'scripts/check-arch-retell.mjs')));
  assert.ok(existsSync(join(dir, 'scripts/snapshot-for-seat.sh')));
  const harvest = readFileSync(join(dir, '.agents/procedures/harvest/references/publication-and-closure.md'), 'utf8');
  assert.match(harvest, /\.agents\/tools\/runtime-bridge\/src\/cli\/harvest\.ts/);
  const doctor = readFileSync(join(dir, '.agents/procedures/aif-doctor/SKILL.md'), 'utf8');
  assert.doesNotMatch(doctor, /(?:^|[ \n`])packages\/runtime-bridge\/src\//);
});


test('docs role carries a scoped vocabulary reference without replacing the project glossary', t => {
  const dir=mkdtempSync(join(tmpdir(),'consumer glossary provenance space '));
  t.after(()=>rmSync(dir,{recursive:true,force:true}));
  mkdirSync(join(dir,'docs/site'),{recursive:true});
  const owned='# Project glossary\n\n### Product widget\nThe project owner defines this term.\nDo not use (name): gadget — a project-owned synonym.\n';
  const glossary=join(dir,'docs/site/terms.md');writeFileSync(glossary,owned);
  const install=(...flags)=>spawnSync('bash',[join(root,'setup'),'generic','--profile','core',...flags],{cwd:dir,encoding:'utf8',input:'',timeout:INSTALL_TIMEOUT_MS,maxBuffer:4*1024*1024});
  let result=install();assert.equal(result.status,0,result.stdout+result.stderr);
  const reference=join(dir,'.agents/roles/resources/docs-form-auditor/framework-terms.md');
  assert.ok(existsSync(reference),'the selected card glossary reference must be available as scoped supporting data');
  assert.equal(readFileSync(glossary,'utf8'),owned,'a framework reference must not overwrite project vocabulary');
  assert.ok(!existsSync(join(dir,'.agents/procedures/docs-author/SKILL.md')),'supporting vocabulary must not promote a contributor procedure');
  const card=readFileSync(join(dir,'.agents/roles/resources/docs-form-auditor/criteria-card.md'),'utf8');
  assert.match(card,/framework-reference/);assert.match(card,/not.*project.*truth/i);
  assert.equal((card.match(/^\| C(?:[1-9]|1[0-3])\s*\|/gm)??[]).length,13,'binding envelope keeps every supplied card criterion');
  const checker=join(dir,'scripts/render-terms-style.mjs');assert.ok(existsSync(checker),'live glossary style drift must remain inspectable through the existing renderer');
  const checked=spawnSync('node',[checker,'--check'],{cwd:dir,encoding:'utf8'});
  assert.equal(checked.status,1,checked.stderr+checked.stdout); // Actual project vocabulary differs; never regenerate it during this audit.
  assert.equal(readFileSync(glossary,'utf8'),owned);
  const prepared=spawnSync('node',[checker,'--write'],{cwd:dir,encoding:'utf8'});
  assert.equal(prepared.status,0,prepared.stderr+prepared.stdout);
  const names=join(dir,'docs/site-quality/vale/styles/getff/Names.yml');
  const ownedNames=readFileSync(names,'utf8');
  writeFileSync(join(dir,'docs/site-quality/vale/styles/getff/Names.yml.override.md'),'# Project-owned naming style\n');
  const custom='# Consumer-owned reference note\n';writeFileSync(reference,custom);writeFileSync(reference.replace(/\.md$/,'.override.md'),'# Consumer-owned reference\n');
  result=install('--refresh');assert.equal(result.status,0,result.stdout+result.stderr);
  assert.equal(readFileSync(reference,'utf8'),custom);assert.equal(readFileSync(glossary,'utf8'),owned);
  assert.equal(readFileSync(names,'utf8'),ownedNames,'marked project naming style remains active after refresh');
});

test('consumer ESLint excludes only recorded delivered portable tools and still rejects user code', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'owned tool lint with spaces '));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const delivered = [
    '.agents/tools/docs/markdownlint-cli2.bundle.mjs',
    '.agents/tools/install/rule-bootstrap-cli.bundle.mjs',
    '.agents/tools/validator/gate-single-token-diff.ts',
    '.agents/procedures/pipeline/helpers/overview.mjs',
    '.agents/roles/resources/rule-researcher/preflight.mjs',
    '.claude/skills/pipeline/helpers/overview.mjs',
    '.zcode/skills/pipeline/helpers/overview.mjs',
    'scripts/check-arch-retell.mjs',
    'scripts/docs-check.mjs',
    'scripts/getff-codex-pr-review.mjs',
    'scripts/render-terms-style.mjs',
  ];
  const userPaths = ['.agents/tools/custom.mjs', '.agents/procedures/pipeline/helpers/custom.mjs', '.agents/roles/resources/rule-researcher/custom.mjs', 'scripts/custom.mjs', 'src/violation.mjs'];
  // Known collector paths exercise both its explicit list and shared registry.
  const modified = ['scripts/docs-check.mjs', 'scripts/getff-codex-pr-review.mjs'];
  const overridden = '.agents/tools/validator/gate-single-token-diff.ts';
  const skipped = '.zcode/skills/pipeline/helpers/overview.mjs';
  const protectedPaths = [...modified, overridden, skipped];
  // This positive path is outside the explicit list: disabling the registry must fail.
  const registryOnly = '.agents/roles/resources/ownership-fixture/intact.mjs';
  const attempted = [...delivered, registryOnly];
  const intact = attempted.filter(path => !protectedPaths.includes(path));
  for (const path of [...attempted, ...userPaths]) {
    mkdirSync(join(dir, path, '..'), { recursive: true });
    writeFileSync(join(dir, path), 'console.log("violation");\n');
  }
  const baseline = Object.fromEntries(attempted.map(path => [
    path, createHash('sha256').update(readFileSync(join(dir, path))).digest('hex'),
  ]));
  mkdirSync(join(dir, '.ai-factory'), { recursive: true });
  writeFileSync(join(dir, '.ai-factory/refresh-baseline.json'), JSON.stringify(baseline));
  for (const path of modified) writeFileSync(join(dir, path), 'console.log("consumer changed these bytes");\n');
  writeFileSync(join(dir, '.agents/tools/validator.override.md'), '# Consumer-owned validator directory\n');
  const source = readFileSync(join(root, 'setup.d/eslint-wire.sh'), 'utf8');
  const policy = source.match(/^_own_eslint_ignores\(\) \{[\s\S]*?^\}/m)?.[0];
  assert.ok(policy, 'actual installer ownership policy is present');
  // Load real ownership helpers. Persisted baseline hashes are explicit fixture
  // metadata; no helper is replaced by unconditional consent or an empty registry.
  const shell = `set -euo pipefail
INSTALL_SH_LIB_ONLY=1 source "$PKG_ROOT/setup.d/lib.sh"
GETFF_PORTABLE_PATHS=( ${attempted.map(path => '"$PROJECT_ROOT/' + path + '"').join(' ')} )
SKIPPED=( "$PROJECT_ROOT/${skipped}" )
${policy}
_own_eslint_ignores
`;
  const result = spawnSync('/bin/bash', [], {
    input: shell,
    env: { ...process.env, PROJECT_ROOT: dir, PKG_ROOT: root, DRY_RUN: '', FORCE: '' },
    encoding: 'utf8',
  });
  assert.equal(result.status, 0, result.stderr);
  const ignores = [...new Set(result.stdout.trim().split('\n').filter(Boolean))];
  assert.deepEqual([...ignores].sort(), [...intact].sort(), 'only recorded intact, unprotected delivery is excluded');
  for (const path of protectedPaths) assert.ok(!ignores.includes(path), path);
  assert.ok(!ignores.includes('.agents/tools/**'), 'user-owned tools retain enforcement');
  const config = 'export default [{files:["**/*.mjs","**/*.ts"],rules:{"no-console":"error"}}];\n';
  writeFileSync(join(dir, 'eslint.config.mjs'), config);
  const { ESLint } = createRequire(join(root, 'packages/core/package.json'))('eslint');
  const lint = new ESLint({ cwd: dir, overrideConfig: [{ ignores }], warnIgnored: false });
  for (const path of intact) assert.equal(await lint.isPathIgnored(join(dir, path)), true, path);
  for (const path of protectedPaths) assert.equal(await lint.isPathIgnored(join(dir, path)), false, path);
  const checkedPaths = [...userPaths, ...protectedPaths];
  const results = await lint.lintFiles(checkedPaths);
  assert.equal(results.length, checkedPaths.length);
  assert.ok(results.every(r => r.messages.some(m => m.ruleId === 'no-console')));
  assert.equal(readFileSync(join(dir, 'eslint.config.mjs'), 'utf8'), config, 'user rule bytes unchanged');
});
