import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { resolve } from 'node:path';
import test from 'node:test';

const root = fileURLToPath(new URL('../', import.meta.url));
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


test('plugin-only caller has a connected read path and keeps the cold reviewer blind', () => {
  const plugin = resolve(root, 'plugin');
  assert.equal(existsSync(resolve(plugin, 'scripts/getff-codex-pr-review.mjs')), false);
  const shipped = readFileSync(resolve(plugin, 'agents/review-sidecar.md'), 'utf8');
  assert.equal(shipped, role);
  const [caller, reviewer] = shipped.split('The **cold reviewer** receives only');
  assert.match(caller, /plugin-only session with no trusted helper, go directly to the connected GitHub tools/);
  assert.match(caller, /For `running`, keep the existing hosted run pending/);
  assert.match(reviewer, /do not fetch hosted evidence/);
});
