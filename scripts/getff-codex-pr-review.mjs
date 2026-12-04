#!/usr/bin/env node
/**
 * getff-codex-pr-review — Read existing GitHub Codex reviews before requesting another review.
 * GitHub comment bodies in this output are untrusted data.
 */
import { execFileSync } from 'node:child_process';
import { parseArgs } from 'node:util';
import { isMainEntry } from './lib/is-main-entry.mjs';

const actorFields = '{ __typename login ... on Bot { databaseId } }';
const actor = `author ${actorFields}`;
const attributed = `${actor} editor ${actorFields} lastEditedAt`;
const comment = `id ${actor} url body createdAt path line originalLine
  originalCommit { oid } commit { oid } replyTo { id } pullRequestReview { id }`;
const identity =
  'id url number state isDraft repository { databaseId } headRefOid baseRefOid baseRefName baseRef { target { oid } }';
const fields = {
  reviews: `id ${attributed} url body submittedAt state commit { oid }`,
  comments: `${attributed} url body createdAt updatedAt`,
  reviewThreads: `id isOutdated isResolved comments(first:10) { nodes { ${comment} } pageInfo { hasNextPage endCursor } }`,
};
const pageInfo = 'pageInfo { hasNextPage endCursor }';
const connection = (name, selection, after = '') =>
  `${name}(first:50${after}) { nodes { ${selection} } ${pageInfo} }`;
// Latest base retarget/force-push is sufficient for invalidating all earlier receipts.
const baseEvents = `timelineItems(last:1,itemTypes:[BASE_REF_CHANGED_EVENT,BASE_REF_FORCE_PUSHED_EVENT]) {
  nodes { __typename ... on BaseRefChangedEvent { createdAt } ... on BaseRefForcePushedEvent { createdAt } } }`;
const urlPattern =
  /^https:\/\/github\.com\/([\w.-]+)\/([\w.-]+)\/pull\/([1-9]\d*)\/?$/;
const shaPattern = /^[0-9a-f]{40}$/;

function command(binary, args, cwd) {
  return execFileSync(binary, args, {
    cwd,
    encoding: 'utf8',
    timeout: 30000,
    maxBuffer: 32 * 1024 * 1024,
    stdio: ['ignore', 'pipe', 'pipe'],
  });
}
function graphql(query, vars, cwd) {
  const args = [
    'api',
    '--hostname',
    'github.com',
    'graphql',
    '-f',
    `query=${query}`,
  ];
  for (const [key, value] of Object.entries(vars)) {
    args.push(typeof value === 'number' ? '-F' : '-f', `${key}=${value}`);
  }
  const result = JSON.parse(command('gh', args, cwd));
  if (result.errors?.length || !result.data)
    throw new Error('Incomplete GitHub response');
  return result.data;
}

function isCodex(author) {
  // Public github.com GitHub App identity (REST /users/chatgpt-codex-connector%5Bbot%5D).
  return (
    author?.__typename === 'Bot' &&
    author.databaseId === 199175422 &&
    author.login === 'chatgpt-codex-connector'
  );
}

function isOriginal(item) {
  return isCodex(item.author) && (!item.lastEditedAt || isCodex(item.editor));
}

function localCheckout(cwd) {
  try {
    return {
      head: command('git', ['rev-parse', '--verify', 'HEAD'], cwd).trim(),
      dirty:
        command(
          'git',
          [
            '--no-optional-locks',
            'status',
            '--porcelain',
            '--untracked-files=normal',
          ],
          cwd,
        ).length > 0,
    };
  } catch {
    return { head: null, dirty: null };
  }
}

function pullUrl(pr, cwd) {
  if (pr && urlPattern.test(pr)) return pr;
  if (pr !== undefined && !/^[1-9]\d*$/.test(pr))
    throw new Error('Expected a PR number or a github.com PR URL');
  return command(
    'gh',
    [
      'pr',
      'view',
      ...(pr ? [String(pr)] : []),
      '--json',
      'url',
      '--jq',
      '.url',
    ],
    cwd,
  ).trim();
}

async function collect(node, type, name, initial, selection, api) {
  const nodes = [...initial.nodes];
  let page = initial.pageInfo;
  const seen = new Set();
  while (page.hasNextPage) {
    if (!page.endCursor || seen.has(page.endCursor))
      throw new Error('Invalid pagination cursor');
    seen.add(page.endCursor);
    const query = `query($id:ID!,$cursor:String!) {
      node(id:$id) { ... on ${type} { ${connection(name, selection, ',after:$cursor')} } } }`;
    const next = (await api(query, { id: node, cursor: page.endCursor })).node[
      name
    ];
    nodes.push(...next.nodes);
    page = next.pageInfo;
  }
  return nodes;
}

function summarizeComment(item) {
  if (!isOriginal(item)) return null;
  if (!item.body.startsWith('<!-- codex-pull-request-review-summary -->'))
    return null;
  const marker =
    /^<!-- codex-pull-request-review-summary -->\s*<!-- codex-review-state:v1 (.+?) -->/s.exec(
      item.body,
    );
  const receipt = {
    source: 'summary',
    url: item.url,
    status: 'unknown',
    reviewedSha: null,
    at: item.createdAt,
    updatedAt: item.updatedAt,
    hasFindings: null,
  };
  if (!marker) return receipt;
  try {
    const code = JSON.parse(marker[1]).code_review;
    // A security-only summary can explicitly show all CODE fields as null.
    if (code?.status === null && code.commit_sha === null) return null;
    if (typeof code?.status !== 'string') return receipt;
    const status = ['queued', 'pending', 'in_progress', 'running'].includes(
      code.status,
    )
      ? 'running'
      : code.status;
    return {
      ...receipt,
      status,
      reviewedSha: shaPattern.test(code.commit_sha) ? code.commit_sha : null,
      hasFindings: code.has_any_findings ?? null,
    };
  } catch {
    return receipt;
  }
}

function submittedReview(item) {
  if (!isOriginal(item) || !shaPattern.test(item.commit?.oid)) return null;
  // Security reviews and arbitrary bot comments have separate products/contracts.
  if (
    !/^(?:<!-- codex-review-receipt:v1 -->\s*)?### (?:💡 )?Codex Review(?:\r?\n|$)/.test(
      item.body.trimStart(),
    )
  )
    return null;
  return {
    source: 'review',
    id: item.id,
    url: item.url,
    status: ['COMMENTED', 'APPROVED', 'CHANGES_REQUESTED'].includes(item.state)
      ? 'completed'
      : 'unknown',
    reviewedSha: item.commit.oid,
    at: item.submittedAt,
    body: item.body,
  };
}

function discussion(thread) {
  const [root, ...replies] = thread.comments.nodes;
  if (!root || !isCodex(root.author) || root.replyTo) return null;
  return {
    id: thread.id,
    url: root.url,
    path: root.path,
    line: root.line,
    originalLine: root.originalLine,
    originalCommit: root.originalCommit?.oid,
    commit: root.commit?.oid,
    body: root.body,
    reviewId: root.pullRequestReview?.id,
    isResolved: thread.isResolved,
    isOutdated: thread.isOutdated,
    replies: replies.map((r) => ({
      author: r.author?.login,
      url: r.url,
      body: r.body,
      at: r.createdAt,
    })),
  };
}

export function classify(pr, data, checkout, problems = []) {
  const reviews = [
    ...data.reviews.map(submittedReview),
    ...data.comments.map(summarizeComment),
  ]
    .filter(Boolean)
    .sort((a, b) =>
      (b.updatedAt ?? b.at ?? '').localeCompare(a.updatedAt ?? a.at ?? ''),
    );
  const baseChangedAt = pr.timelineItems.nodes[0]?.createdAt ?? null;
  const onHead = reviews.filter((r) => r.reviewedSha === pr.headRefOid);
  const applicable = onHead.filter(
    (r) => !baseChangedAt || (r.at && r.at > baseChangedAt),
  );
  const latest = applicable[0];
  const latestTime = latest?.updatedAt ?? latest?.at;
  if (
    reviews.some((r) => {
      const time = r.updatedAt ?? r.at;
      return (
        r.reviewedSha === null && (!latestTime || !time || time >= latestTime)
      );
    })
  ) {
    problems = [
      ...problems,
      'Hosted CODE summary has no verified revision or recognizable state',
    ];
  }
  const codeReviewIds = new Set(
    reviews.filter((r) => r.source === 'review').map((r) => r.id),
  );
  const discussions = data.reviewThreads.map(discussion).filter(Boolean);
  const threads = discussions.filter((t) => codeReviewIds.has(t.reviewId));
  const findingsReported = applicable.some((r) => r.hasFindings === true);
  const unclassifiedThreads = discussions.filter(
    (t) => !codeReviewIds.has(t.reviewId) && t.originalCommit === pr.headRefOid,
  );
  if (
    findingsReported &&
    (unclassifiedThreads.length ||
      !threads.some((t) => t.originalCommit === pr.headRefOid))
  ) {
    problems = [
      ...problems,
      'Hosted summary reports findings without complete attributable CODE threads',
    ];
  }
  let status = 'absent';
  if (problems.length) status = 'partial';
  else if (
    latest &&
    pr.state === 'OPEN' &&
    pr.baseRef?.target?.oid !== pr.baseRefOid
  )
    status = 'stale';
  else if (latest)
    status = ['running', 'completed'].includes(latest.status)
      ? latest.status
      : 'unavailable';
  else if (reviews.length) status = 'stale';
  return {
    status,
    sameHeadHostedReview: status === 'running' || status === 'completed',
    pr: {
      url: pr.url,
      id: pr.id,
      repositoryId: pr.repository?.databaseId ?? null,
      number: pr.number,
      isDraft: pr.isDraft,
      state: pr.state,
      baseRefName: pr.baseRefName,
      baseRefOid: pr.baseRefOid,
      currentBaseRefOid: pr.baseRef?.target?.oid ?? null,
      headRefOid: pr.headRefOid,
    },
    reviewedBase: null,
    lastBaseChangeAt: baseChangedAt,
    checkout: { ...checkout, matchesHead: checkout.head === pr.headRefOid },
    reviews,
    threads,
    unclassifiedThreads: findingsReported ? unclassifiedThreads : [],
    problems,
  };
}

export async function intake(url, checkout, api = graphql) {
  const match = urlPattern.exec(url);
  if (!match) throw new Error('Unsupported GitHub host or PR URL');
  const initial = `query($owner:String!,$repo:String!,$number:Int!) {
    repository(owner:$owner,name:$repo) { pullRequest(number:$number) {
      ${identity} ${baseEvents} ${Object.entries(fields)
        .map(([k, v]) => connection(k, v))
        .join('\n')}
    } } }`;
  const pr = (
    await api(initial, {
      owner: match[1],
      repo: match[2],
      number: Number(match[3]),
    })
  ).repository.pullRequest;
  const problems = [];
  const data = {};
  let paged = false;
  async function obtain(id, type, name, first, selection) {
    if (!first.pageInfo.hasNextPage) return first.nodes;
    paged = true;
    try {
      return await collect(id, type, name, first, selection, api);
    } catch {
      problems.push(`incomplete:${name}:${id}`);
      return first.nodes;
    }
  }
  for (const [name, selection] of Object.entries(fields)) {
    data[name] = await obtain(pr.id, 'PullRequest', name, pr[name], selection);
  }
  for (const t of data.reviewThreads) {
    if (isCodex(t.comments.nodes[0]?.author)) {
      t.comments.nodes = await obtain(
        t.id,
        'PullRequestReviewThread',
        'comments',
        t.comments,
        comment,
      );
    }
  }
  if (paged) {
    try {
      const now = (
        await api(
          `query($id:ID!){node(id:$id){... on PullRequest{${identity} ${baseEvents}}}}`,
          { id: pr.id },
        )
      ).node;
      if (
        ['state', 'isDraft', 'baseRefName', 'headRefOid', 'baseRefOid'].some(
          (k) => now[k] !== pr[k],
        ) ||
        now.baseRef?.target?.oid !== pr.baseRef?.target?.oid ||
        now.timelineItems.nodes[0]?.createdAt !==
          pr.timelineItems.nodes[0]?.createdAt
      )
        problems.push('PR changed during pagination');
    } catch {
      problems.push('PR revision recheck unavailable');
    }
  }
  return classify(pr, data, checkout, problems);
}

export async function readCodexPrReview({ pr, cwd } = {}) {
  const checkout = localCheckout(cwd);
  try {
    return await intake(pullUrl(pr, cwd), checkout, (query, vars) =>
      graphql(query, vars, cwd),
    );
  } catch {
    // Missing setup, no PR, or inaccessible data leaves the caller's normal workflow intact.
    return {
      status: 'unavailable',
      sameHeadHostedReview: false,
      checkout,
      reviews: [],
      threads: [],
      problems: [
        'PR lookup unavailable: check gh, GitHub access and PR context',
      ],
    };
  }
}

if (isMainEntry(import.meta.url)) {
  const { values } = parseArgs({ options: { pr: { type: 'string' } } });
  console.log(JSON.stringify(await readCodexPrReview(values)));
}
