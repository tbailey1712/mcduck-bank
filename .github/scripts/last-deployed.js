#!/usr/bin/env node
'use strict';
// Guard for a deploy: refuses unless the commit being deployed descends from every commit that GitHub records as
// possibly live in this environment. Nothing is written to the cloud project.
//
// A job with `environment:` creates a deployment. Its latest status says how it ended:
//   success           the newest one is the anchor. It was itself guarded, so it descends from everything recorded
//                     before it, and the scan stops there.
//   failure, error    newer than the anchor: the deploy step may have changed the project, so the commit counts
//   anything else     in_progress, queued, pending, waiting, inactive, or no status: ignored. This includes the
//                     current run's own record, which is in_progress while this script runs.
// The newest 500 deployments (5 pages of 100) are read at most, as a bound on the window newer than the last success.
// If the scan has not reached a success or the end of the list by then, the script FAILS: it never turns "could not
// see everything" into "none". (Stale non-success records can be marked inactive: see server/DEPLOY.md.)
//
//   env: GH_TOKEN, GITHUB_REPOSITORY, GITHUB_SHA, GITHUB_OUTPUT (optional), DEPLOY_ENVIRONMENT
//
// Outcomes:
//   exit 0, output `sha=<40 hex>`   at least one counted deployment; this commit descends from all of them; the
//                                   output is the newest counted one (passed on to verify-deploy.js)
//   exit 0, output `sha=`           no counted deployment: first deploy, the ancestor check is skipped
//   exit 1                          API failure, malformed answer, window cap reached, a recorded commit missing from
//                                   this checkout, or this commit not descending from a recorded one
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');

const FULL_SHA = /^[0-9a-f]{40}$/;
const PER_PAGE = 100;
const MAX_PAGES = 5;

async function getJson(fetchFn, token, url) {
  const res = await fetchFn(url, {
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: 'application/vnd.github+json',
      'X-GitHub-Api-Version': '2022-11-28',
    },
  });
  if (!res.ok) throw new Error(`GitHub API ${res.status} for ${url.replace(/\?.*/, '')}`);
  return res.json();
}

// Returns the shas (newest first, unique) to check: every failure/error newer than the newest success, then that
// success. Throws on any API failure, malformed answer, or when the page cap is reached inside the window.
async function findDeployed({ fetchFn, token, repository, environment, apiUrl = 'https://api.github.com' }) {
  const shas = [];
  const add = (sha) => {
    if (!FULL_SHA.test(String(sha))) throw new Error('deployment record has a malformed sha');
    if (!shas.includes(sha)) shas.push(sha);
  };
  for (let page = 1; ; page += 1) {
    if (page > MAX_PAGES) throw new Error(`no successful deployment of ${environment} within the newest ${MAX_PAGES * PER_PAGE} records: cannot see the window`);
    const base = `${apiUrl}/repos/${repository}/deployments`;
    const list = await getJson(fetchFn, token, `${base}?environment=${encodeURIComponent(environment)}&per_page=${PER_PAGE}&page=${page}`);
    if (!Array.isArray(list)) throw new Error('unexpected deployments response');
    for (const d of list) { // newest first
      const statuses = await getJson(fetchFn, token, `${base}/${d.id}/statuses?per_page=1`); // newest first
      if (!Array.isArray(statuses)) throw new Error('unexpected statuses response');
      const state = statuses.length ? statuses[0].state : '';
      if (state === 'success') { add(d.sha); return shas; }
      if (state === 'failure' || state === 'error') add(d.sha);
    }
    if (list.length < PER_PAGE) return shas;
  }
}

// git: (args: string[]) => void, throwing on a non-zero exit. Returns a problem message, or null if thisSha descends
// from every recorded sha.
function checkAncestors(recorded, thisSha, git) {
  for (const last of recorded) {
    try { git(['cat-file', '-e', `${last}^{commit}`]); } catch (e) {
      return `refused: recorded deployed commit ${last} is not in this checkout. See "Recovery when the guard refuses" in server/DEPLOY.md.`;
    }
    try { git(['merge-base', '--is-ancestor', last, thisSha]); } catch (e) {
      return `refused: this commit (${thisSha}) does not descend from commit ${last}, which may be live; an older or unrelated commit is never deployed over a newer one. To roll back, revert and merge (see "Roll back" in server/DEPLOY.md).`;
    }
  }
  return null;
}

async function main(env, io) {
  const { GH_TOKEN: token, GITHUB_REPOSITORY: repository, GITHUB_SHA: thisSha, DEPLOY_ENVIRONMENT: environment } = env;
  if (!token || !repository || !environment || !FULL_SHA.test(String(thisSha))) {
    io.err('missing GH_TOKEN, GITHUB_REPOSITORY, DEPLOY_ENVIRONMENT or a full GITHUB_SHA');
    return 1;
  }
  let recorded;
  try {
    recorded = await findDeployed({ fetchFn: io.fetch, token, repository, environment, apiUrl: env.GITHUB_API_URL || undefined });
  } catch (e) {
    io.err(`could not read the deployment record, so not deploying blind: ${e.message}`);
    return 1;
  }
  if (!recorded.length) {
    io.out(`no earlier deployment of ${environment} that may be live: skipping the ancestor check`);
    io.output('sha=');
    return 0;
  }
  const problem = checkAncestors(recorded, thisSha, io.git);
  if (problem) { io.err(problem); return 1; }
  io.out(`${environment}: this commit descends from all ${recorded.length} recorded deployed commit(s); newest ${recorded[0]}`);
  io.output(`sha=${recorded[0]}`);
  return 0;
}

module.exports = { findDeployed, checkAncestors, main };

if (require.main === module) {
  main(process.env, {
    fetch,
    git: (args) => { execFileSync('git', args, { stdio: 'ignore' }); },
    out: (l) => console.log(l),
    err: (l) => console.error(l),
    output: (l) => { if (process.env.GITHUB_OUTPUT) fs.appendFileSync(process.env.GITHUB_OUTPUT, `${l}\n`); },
  }).then((code) => process.exit(code));
}
