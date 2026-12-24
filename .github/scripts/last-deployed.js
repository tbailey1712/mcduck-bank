#!/usr/bin/env node
'use strict';
// Finds the commit last deployed to a GitHub environment, using GitHub's own deployment record (a job with
// `environment:` creates a deployment; its latest status is `success` once the job passes). Nothing is written
// to the cloud project. Then refuses to go on if that commit is not an ancestor of the commit being deployed.
//
//   env: GH_TOKEN, GITHUB_REPOSITORY, GITHUB_SHA, GITHUB_OUTPUT (optional), DEPLOY_ENVIRONMENT
//
// Outcomes:
//   exit 0, output `sha=<40 hex>`   a previous successful deployment exists and is an ancestor of this commit
//   exit 0, output `sha=`           GitHub reports no successful deployment for this environment: first deploy
//   exit 1                          the API call failed, or the answer is malformed, or the ancestor check fails
// The current run's own deployment is never `success` while this runs (it is in_progress), so it is never chosen.
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');

const FULL_SHA = /^[0-9a-f]{40}$/;
const PER_PAGE = 100;
const MAX_PAGES = 5; // 500 newest deployments of the environment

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

// Newest successful deployment's sha, or '' if none. Throws on any API failure.
async function findLastDeployed({ fetchFn, token, repository, environment, apiUrl = 'https://api.github.com' }) {
  for (let page = 1; page <= MAX_PAGES; page += 1) {
    const base = `${apiUrl}/repos/${repository}/deployments`;
    const list = await getJson(fetchFn, token, `${base}?environment=${encodeURIComponent(environment)}&per_page=${PER_PAGE}&page=${page}`);
    if (!Array.isArray(list)) throw new Error('unexpected deployments response');
    for (const d of list) { // newest first
      const statuses = await getJson(fetchFn, token, `${base}/${d.id}/statuses?per_page=1`); // newest first
      if (!Array.isArray(statuses)) throw new Error('unexpected statuses response');
      if (statuses.length && statuses[0].state === 'success') {
        if (!FULL_SHA.test(String(d.sha))) throw new Error('deployment record has a malformed sha');
        return d.sha;
      }
    }
    if (list.length < PER_PAGE) break;
  }
  return '';
}

// git: (args: string[]) => void, throwing on a non-zero exit.
function checkAncestor(last, thisSha, git) {
  try { git(['cat-file', '-e', `${last}^{commit}`]); } catch (e) {
    return `refused: last deployed commit ${last} is not in this checkout (full history is required)`;
  }
  try { git(['merge-base', '--is-ancestor', last, thisSha]); } catch (e) {
    return `refused: this commit (${thisSha}) does not descend from the last deployed commit (${last}); an older or unrelated commit is never deployed over a newer one. To roll back, revert and merge.`;
  }
  return null;
}

async function main(env, io) {
  const { GH_TOKEN: token, GITHUB_REPOSITORY: repository, GITHUB_SHA: thisSha, DEPLOY_ENVIRONMENT: environment } = env;
  if (!token || !repository || !environment || !FULL_SHA.test(String(thisSha))) {
    io.err('missing GH_TOKEN, GITHUB_REPOSITORY, DEPLOY_ENVIRONMENT or a full GITHUB_SHA');
    return 1;
  }
  let last;
  try {
    last = await findLastDeployed({ fetchFn: io.fetch, token, repository, environment, apiUrl: env.GITHUB_API_URL || undefined });
  } catch (e) {
    io.err(`could not read the deployment record, so not deploying blind: ${e.message}`);
    return 1;
  }
  if (!last) {
    io.out(`no previous successful deployment of ${environment}: skipping the ancestor check`);
    io.output('sha=');
    return 0;
  }
  const problem = checkAncestor(last, thisSha, io.git);
  if (problem) { io.err(problem); return 1; }
  io.out(`last successful deployment of ${environment}: ${last} (an ancestor of this commit)`);
  io.output(`sha=${last}`);
  return 0;
}

module.exports = { findLastDeployed, checkAncestor, main };

if (require.main === module) {
  main(process.env, {
    fetch,
    git: (args) => { execFileSync('git', args, { stdio: 'ignore' }); },
    out: (l) => console.log(l),
    err: (l) => console.error(l),
    output: (l) => { if (process.env.GITHUB_OUTPUT) fs.appendFileSync(process.env.GITHUB_OUTPUT, `${l}\n`); },
  }).then((code) => process.exit(code));
}
