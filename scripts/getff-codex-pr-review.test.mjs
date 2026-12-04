import test from 'node:test';
import assert from 'node:assert/strict';
import {
  classify,
  intake,
  readCodexPrReview,
} from './getff-codex-pr-review.mjs';

const head = 'a'.repeat(40);
const base = 'b'.repeat(40);
const earlier = 'c'.repeat(40);
const bot = {
  login: 'chatgpt-codex-connector',
  __typename: 'Bot',
  databaseId: 199175422,
};
const at = '2026-11-12T00:00:00Z';
const checkout = { head: earlier, dirty: true };
const pr = {
  id: 'p',
  number: 37,
  url: 'https://github.com/sample/test/pull/37',
  state: 'OPEN',
  baseRefName: 'main',
  baseRefOid: base,
  headRefOid: head,
  baseRef: { target: { oid: base } },
  timelineItems: { nodes: [] },
};
const summary = (sha, status = 'completed') => ({
  author: bot,
  url: pr.url + '#issuecomment-91',
  createdAt: at,
  body:
    '<!-- codex-pull-request-review-summary -->\n<!-- codex-review-state:v1 ' +
    JSON.stringify({
      code_review: { status, commit_sha: sha, has_any_findings: false },
    }) +
    ' -->',
});
const formal = (sha) => ({
  id: 'r',
  author: bot,
  url: pr.url + '#pullrequestreview-2',
  state: 'COMMENTED',
  submittedAt: at,
  commit: { oid: sha },
  body: '<!-- codex-review-receipt:v1 -->\n### 💡 Codex Review\n\nFindings:',
});
const data = (comments = [], reviews = []) => ({
  comments,
  reviews,
  reviewThreads: [],
});
const page = (nodes, endCursor = null) => ({
  nodes,
  pageInfo: { endCursor, hasNextPage: !!endCursor },
});
const original = {
  author: bot,
  body: 'Review finding.',
  path: 'src/a',
  line: 10,
  originalLine: 7,
  replyTo: null,
  pullRequestReview: { id: 'r' },
  url: pr.url + '#discussion_r14',
  commit: { oid: head },
  originalCommit: { oid: earlier },
};

test('hosted summary covers the PR head only, independently of the working copy', () => {
  const r = classify(pr, data([summary(head)]), checkout);
  assert.equal(r.status, 'completed');
  assert.equal(r.sameHeadHostedReview, true);
  assert.equal(r.reviews[0].hasFindings, false);
  assert.equal(r.reviewedBase, null);
  assert.deepEqual(r.checkout, { ...checkout, matchesHead: false });
});

test('an unbound running or malformed genuine summary yields partial evidence', () => {
  const active = summary(null, 'queued');
  const malformed = {
    ...active,
    body: '<!-- codex-pull-request-review-summary --> invalid state',
  };
  for (const [input, status] of [
    [active, 'running'],
    [malformed, 'unknown'],
  ]) {
    const r = classify(pr, data([input]), checkout);
    assert.equal(r.status, 'partial');
    assert.equal(r.sameHeadHostedReview, false);
    assert.equal(r.reviews[0].status, status);
    assert.equal(r.reviews[0].reviewedSha, null);
  }
  assert.equal(
    classify(pr, data([summary(null, null)]), checkout).status,
    'absent',
  );
});

test('a later verified completion supersedes an older unversioned summary', () => {
  const older = {
    ...summary(null, 'running'),
    createdAt: '2026-11-01T00:00:00Z',
  };
  assert.equal(
    classify(pr, data([older], [formal(head)]), checkout).status,
    'completed',
  );
});

test('a current summary with missing inline findings cannot supply complete coverage', () => {
  const report = summary(head);
  report.body = report.body.replace(
    '"has_any_findings":false',
    '"has_any_findings":true',
  );
  const thread = {
    comments: page([{ ...original, originalCommit: { oid: head } }]),
  };
  const result = classify(
    pr,
    { ...data([report]), reviewThreads: [thread] },
    checkout,
  );
  assert.equal(result.status, 'partial');
  assert.equal(result.unclassifiedThreads[0].url, original.url);
  assert.equal(result.sameHeadHostedReview, false);
});

test('rejects user-forged summaries, a bot impersonation and a different review product', () => {
  const fake = { ...summary(head), author: { ...bot, __typename: 'User' } };
  const other = { ...formal(head), author: { ...bot, databaseId: 12 } };
  const security = { ...formal(head), body: '### 💡 Codex Security Review' };
  const edited = {
    ...summary(head),
    lastEditedAt: at,
    editor: { login: 'maintainer' },
  };
  assert.equal(
    classify(pr, data([fake, edited], [other, security]), checkout).status,
    'absent',
  );
});

test('marks older head, retargeted PR and divergent current base as stale; retains original threads', () => {
  const t = {
    id: 't',
    isResolved: false,
    isOutdated: false,
    comments: page([original]),
  };
  const d = { ...data([], [formal(earlier)]), reviewThreads: [t] };
  const result = classify(pr, d, checkout);
  assert.equal(result.status, 'stale');
  assert.equal(result.threads[0].originalCommit, earlier);
  assert.equal(result.threads[0].url, original.url);
  assert.equal(result.sameHeadHostedReview, false);
  const retargeted = {
    ...pr,
    timelineItems: { nodes: [{ createdAt: '2026-11-13T00:00:00Z' }] },
  };
  assert.equal(
    classify(retargeted, data([summary(head)]), checkout).status,
    'stale',
  );
  const baseMoved = { ...pr, baseRef: { target: { oid: earlier } } };
  assert.equal(
    classify(baseMoved, data([summary(head)]), checkout).status,
    'stale',
  );
  assert.equal(
    classify(pr, data([summary(head, 'in_progress')]), checkout).status,
    'running',
  );
});

test('paginates summaries and replies, and verifies that the observed PR base/head stayed stable', async () => {
  const t = {
    id: 't',
    isResolved: true,
    isOutdated: true,
    comments: page([original], 'moreReplies'),
  };
  const p = {
    ...pr,
    reviews: page([formal(earlier)]),
    comments: page([], 'moreComments'),
    reviewThreads: page([t]),
  };
  const calls = [];
  const api = async (_, vars) => {
    calls.push(vars);
    if (vars.number) return { repository: { pullRequest: p } };
    if (vars.cursor === 'moreComments')
      return { node: { comments: page([summary(head)]) } };
    if (vars.cursor === 'moreReplies')
      return {
        node: {
          comments: page([
            { author: { login: 'maintainer' }, body: 'fixed', url: 'u' },
          ]),
        },
      };
    return { node: pr };
  };
  const result = await intake(pr.url, checkout, api);
  assert.equal(result.status, 'completed');
  assert.deepEqual(
    calls.map((c) => c.cursor),
    [undefined, 'moreComments', 'moreReplies', undefined],
  );
  assert.equal(result.threads[0].replies[0].body, 'fixed');
  assert.equal(result.threads[0].isResolved, true);
});

test('failed pagination and a head change never claim reusable hosted coverage', async () => {
  for (const failure of ['page', 'pin']) {
    const p = {
      ...pr,
      reviews: page([formal(head)], 'more'),
      comments: page([]),
      reviewThreads: page([]),
    };
    const result = await intake(pr.url, checkout, async (_, vars) => {
      if (vars.number) return { repository: { pullRequest: p } };
      if (vars.cursor) {
        if (failure === 'page') throw new Error('no access');
        return { node: { reviews: page([]) } };
      }
      return { node: { ...pr, headRefOid: earlier } };
    });
    assert.equal(result.status, 'partial');
    assert.equal(result.sameHeadHostedReview, false);
    assert.equal(result.reviews.length, 1);
  }
});

test('invalid/unsupported repo input is unavailable without launching a review', async () => {
  const result = await readCodexPrReview({
    pr: 'https://git.example.org/a/b/pull/1',
  });
  assert.equal(result.status, 'unavailable');
  assert.equal(result.sameHeadHostedReview, false);
});
