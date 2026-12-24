#!/usr/bin/env node
'use strict';
// Verifies a server deploy: every function in index.js is deployed and active, every schedule's
// Cloud Scheduler job is in the wanted state, and every callable refuses an unauthenticated call.
//
//   node scripts/verify-deploy.js --project <id> --schedules <paused|enabled>
//        [--last-deployed <sha> --this <sha>]
//
// --schedules paused (staging): jobs found enabled are paused and re-checked.
// --schedules enabled (production): a paused job is a problem; nothing is changed.
// With --last-deployed and --this, the run is refused unless the former is an ancestor of the latter.
// Prints names and states only. Exits non-zero, listing every problem.
// Not deployed: server/firebase.json ignores scripts/**.
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const REGION = 'us-central1';
const WARNING = 'warning: ';

// Parses index.js as text (requiring it would initialise Firebase). Recognises both a direct
// `exports.x = onCall(` / `onSchedule(` and the file's own wrappers `callable(` / `scheduled(`.
function expectedFunctions(indexSource) {
  const callables = [];
  const schedules = [];
  const re = /^\s*exports\.(\w+)\s*=\s*(onCall|callable|onSchedule|scheduled)\s*\(/gm;
  let m = re.exec(indexSource);
  while (m) {
    (m[2] === 'onCall' || m[2] === 'callable' ? callables : schedules).push(m[1]);
    m = re.exec(indexSource);
  }
  return { callables, schedules };
}

const shortName = (resource) => String(resource.name || '').split('/').pop();
const jobName = (fnName) => `firebase-schedule-${fnName}-${REGION}`;

// Returns problems (empty = ok). Entries starting with "warning: " are reported but not fatal.
function checkFunctions(expected, listed) {
  const byName = new Map(listed.map((f) => [shortName(f).toLowerCase(), f]));
  const problems = [];
  const wanted = [...expected.callables, ...expected.schedules];
  for (const name of wanted) {
    const f = byName.get(name.toLowerCase());
    if (!f) problems.push(`function ${name}: missing`);
    else if (f.state !== 'ACTIVE') problems.push(`function ${name}: state ${f.state}, want ACTIVE`);
  }
  const known = new Set(wanted.map((n) => n.toLowerCase()));
  for (const key of byName.keys()) {
    if (!known.has(key)) problems.push(`${WARNING}function ${key} is deployed but not in index.js`);
  }
  return problems;
}

function checkSchedules(expectedNames, jobs, want) {
  const wantState = want === 'paused' ? 'PAUSED' : 'ENABLED';
  const byName = new Map(jobs.map((j) => [shortName(j), j]));
  const problems = [];
  const toPause = [];
  for (const fnName of expectedNames) {
    const name = jobName(fnName);
    const j = byName.get(name);
    if (!j) { problems.push(`schedule ${fnName}: job ${name} missing`); continue; }
    if (j.state !== wantState) {
      problems.push(`schedule ${fnName}: job ${name} is ${j.state}, want ${wantState}`);
      if (want === 'paused' && j.state === 'ENABLED') toPause.push(name);
    }
  }
  return { problems, toPause };
}

// gitRunner: (cmd: string[]) => string, throwing on a non-zero exit. An unknown sha is refused (false).
function isAncestor(lastDeployedSha, thisSha, gitRunner) {
  const sha = /^[0-9a-f]{7,64}$/i;
  if (!sha.test(String(lastDeployedSha)) || !sha.test(String(thisSha))) return false;
  try { gitRunner(['git', 'cat-file', '-e', `${lastDeployedSha}^{commit}`]); } catch (e) { return false; }
  try { gitRunner(['git', 'merge-base', '--is-ancestor', lastDeployedSha, thisSha]); return true; } catch (e) { return false; }
}

// An unauthenticated POST to a callable must be answered UNAUTHENTICATED. Returns a problem or null.
async function probeCallable(project, name, fetchFn) {
  const url = `https://${REGION}-${project}.cloudfunctions.net/${name}`;
  let status;
  let body;
  try {
    const res = await fetchFn(url, { method: 'POST', headers: { 'content-type': 'application/json' }, body: '{"data":{}}' });
    status = res.status;
    body = await res.text();
  } catch (e) {
    return `callable ${name}: unauth probe failed to connect`;
  }
  let code = null;
  try { code = JSON.parse(body).error.status; } catch (e) { /* not a callable error body */ }
  return code === 'UNAUTHENTICATED' ? null : `callable ${name}: unauth probe got HTTP ${status}, want UNAUTHENTICATED`;
}

const gcloudJson = (run, args) => JSON.parse(run(['gcloud', ...args]) || '[]');

async function verify({ project, schedules, indexSource, run, fetch: fetchFn }) {
  const expected = expectedFunctions(indexSource);
  const problems = [];
  problems.push(...checkFunctions(expected, gcloudJson(run, ['functions', 'list', '--v2', '--project', project, '--format=json'])));

  const listJobs = () => gcloudJson(run, ['scheduler', 'jobs', 'list', '--project', project, '--location', REGION, '--format=json']);
  let result = checkSchedules(expected.schedules, listJobs(), schedules);
  if (schedules === 'paused' && result.toPause.length) {
    for (const name of result.toPause) {
      run(['gcloud', 'scheduler', 'jobs', 'pause', name, '--project', project, '--location', REGION]);
    }
    result = checkSchedules(expected.schedules, listJobs(), schedules);
  }
  problems.push(...result.problems);

  const probes = await Promise.all(expected.callables.map((n) => probeCallable(project, n, fetchFn)));
  problems.push(...probes.filter(Boolean));
  return { problems, expected };
}

function parseArgs(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i += 2) out[argv[i].replace(/^--/, '')] = argv[i + 1];
  return out;
}

async function main(argv) {
  const args = parseArgs(argv);
  if (!args.project || !['paused', 'enabled'].includes(args.schedules)) {
    console.error('usage: verify-deploy.js --project <id> --schedules <paused|enabled> [--last-deployed <sha> --this <sha>]');
    return 2;
  }
  const run = (cmd) => execFileSync(cmd[0], cmd.slice(1), { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  if (args['last-deployed'] || args.this) {
    if (!isAncestor(args['last-deployed'], args.this, run)) {
      console.error('refused: the last deployed commit is not an ancestor of this one (or is unknown)');
      return 1;
    }
  }
  const indexSource = fs.readFileSync(path.join(__dirname, '..', 'index.js'), 'utf8');
  let result;
  try {
    result = await verify({ project: args.project, schedules: args.schedules, indexSource, run, fetch });
  } catch (e) {
    console.error(`verify failed: ${String(e.message).split('\n')[0]}`);
    return 1;
  }
  const fatal = result.problems.filter((p) => !p.startsWith(WARNING));
  for (const p of result.problems) console.log(p);
  console.log(`${result.expected.callables.length} callables, ${result.expected.schedules.length} schedules checked: ${fatal.length} problem(s)`);
  return fatal.length ? 1 : 0;
}

module.exports = { expectedFunctions, checkFunctions, checkSchedules, isAncestor, probeCallable, verify, jobName };

if (require.main === module) main(process.argv.slice(2)).then((code) => process.exit(code));
