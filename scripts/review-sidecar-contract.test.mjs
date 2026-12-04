import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { resolve } from 'node:path';
import test from 'node:test';

const root = fileURLToPath(new URL('../', import.meta.url));
const yaml = createRequire(resolve(root, 'packages/core/package.json'))('js-yaml');
const role = readFileSync(resolve(root, '.agents/roles/review-sidecar.md'), 'utf8');
const statute = readFileSync(resolve(root, '.agents/rules/reviewer-discipline.md'), 'utf8');

test('shipped review-sidecar carries the exact triage yardstick without an unshipped rule dependency', () => {
  const yardstick = statute.match(/```text\n(Binding yardstick:[\s\S]*?)\n```/)[1];
  assert.ok(role.includes('```text\n' + yardstick + '\n```'),
    'consumer role must embed the measured rubric verbatim; .claude/rules is not delivered');
});

test('finding template carries the required failure scenario and per-axis provenance', () => {
  const template = role.split('## Output format')[1].split('Severity rules:')[0];
  assert.match(template, /Failure-scenario:/);
  assert.match(template, /layer.*corpus-measured/);
  assert.match(template, /whose.*judgment-only, not corpus-validated/);
  assert.match(template, /class.*measured null/);
});


test('plugin-only callers can decide whether to dispatch from the agent catalog alone', () => {
  const marketplace = JSON.parse(readFileSync(resolve(root, '.claude-plugin/marketplace.json'), 'utf8'));
  const plugin = resolve(root, marketplace.plugins.find(entry => entry.name === 'getff').source);
  assert.equal(existsSync(resolve(plugin, 'scripts/getff-codex-pr-review.mjs')), false);
  const shipped = readFileSync(resolve(plugin, 'agents/review-sidecar.md'), 'utf8');
  assert.equal(shipped, role);
  const { name, description } = yaml.load(shipped.split(/^---$/m)[1]);
  assert.equal(name, 'review-sidecar');
  assert.match(description, /before dispatch.*caller checks connected GitHub.*Codex reviews and threads/i);
  assert.match(description, /verify the bot, head, base changes and full pagination/i);
  assert.match(description, /reuse completed same-head hosted coverage/i);
  assert.match(description, /leave active reviews pending/i);
  assert.match(description, /dispatch uncovered work with only the diff and neutral scope/i);
  assert.match(description, /without a linked PR or accessible evidence, run the ordinary review/i);
});

test('the plugin foreground workflow reconciles evidence before a blind sidecar receives the diff', () => {
  const caller = readFileSync(resolve(root, 'plugin/skills/getff/SKILL.md'), 'utf8')
    .split('## Workflow when applying this skill')[1].split('## Verification protocol')[0];
  assert.match(caller, /Before dispatching a PR review.*caller reads existing Codex evidence/);
  assert.match(caller, /plugin alone.*review threads through the host’s connected GitHub tools/);
  assert.match(caller, /Verify the bot, revision, base changes and pagination/);
  assert.match(caller, /Leave an active run pending.*missing, stale or partial evidence/);
  assert.match(caller, /With no linked PR, proceed directly.*cold reviewer only the real diff and neutral scope/);
  const reviewer = role.split('The **cold reviewer** receives only')[1];
  assert.match(reviewer, /do not fetch hosted evidence/);
});
