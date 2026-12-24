#!/usr/bin/env node
'use strict';
// Verifies a server deploy: every function in index.js is deployed and active, every schedule's
// Cloud Scheduler job is in the wanted state, and every callable refuses an unauthenticated call.
//
//   node scripts/verify-deploy.js --project <id> --schedules <paused|enabled>
//        [--allow-pause] [--last-deployed <sha> --this <sha>]
//   node scripts/verify-deploy.js --project <id> --precheck-removed
// Both forms accept --index <path>: the index.js whose exports are the wanted functions (default: the one beside this
// script). The script needs nothing but Node built-ins, so it can be run from a copy kept elsewhere.
//
// --precheck-removed (run BEFORE a deploy that is made without --force): makes only the functions list call and fails
// if a deployed function of codebase "server" is no longer exported by index.js. Without --force the Firebase CLI
// aborts on such a function only in the functions release phase, after indexes and rules have already been released.
// A function that is exported but not yet deployed is fine (it is about to be created).
//
// --schedules paused (staging): jobs found enabled are paused and re-checked.
// --schedules enabled (production): a paused job is a problem; nothing is changed.
// --schedules paused is refused unless the project id ends in -stage or --allow-pause is given.
// With --last-deployed and --this (both full 40-character shas, both required together), the run is refused
// unless the former is an ancestor of the latter. The checkout needs full history (fetch-depth: 0).
// Runtime account: when the given index.js uses a serviceAccount option in its shared options (BASE), every function must run
// as functions-runtime@<project> and every schedule's job token must be that account. When it does not (an emergency
// rollback to an older commit, whose functions legitimately run as the default account) the account is not required,
// but a job token that differs from its own function's account is still reported.
// Prints names and states only. Exits non-zero, listing every problem.
// Not deployed: server/firebase.json ignores scripts/**.
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const REGION = 'us-central1';
const WARNING = 'warning: ';
const PROBE_TIMEOUT_MS = 15000;
const FULL_SHA = /^[0-9a-f]{40}$/i;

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

const RUNTIME_ACCOUNT_ID = 'functions-runtime';
const runtimeAccountEmail = (project) => `${RUNTIME_ACCOUNT_ID}@${project}.iam.gserviceaccount.com`;
// True when the shared options of index.js (the `const BASE = { ... };` object) name a serviceAccount, i.e. the functions
// really are asked to run as the dedicated account. Judged by that use, not by a constant that may be left behind:
// removing the option alone is a rollback. Comments are ignored.
function expectsRuntimeAccount(indexSource) {
  const code = String(indexSource).replace(/\/\*[\s\S]*?\*\//g, '').replace(/^\s*\/\/.*$/gm, '').replace(/\s\/\/ .*$/gm, '');
  const m = /\bconst\s+BASE\s*=\s*\{([\s\S]*?)\}\s*;/.exec(code);
  return m ? /\bserviceAccount\b\s*[:,}]|\bserviceAccount\s*$/.test(m[1]) : false;
}
// Names an account for a message. Messages never carry an address (it can contain a project number).
const accountLabel = (email) => {
  if (!email) return 'no account';
  if (String(email).startsWith(`${RUNTIME_ACCOUNT_ID}@`)) return RUNTIME_ACCOUNT_ID;
  if (/compute@[^@]*gserviceaccount\.com$/.test(email)) return 'the default account';
  return 'another account';
};
const functionAccount = (f) => (f && f.serviceConfig && f.serviceConfig.serviceAccountEmail) || null;

const shortName = (resource) => String(resource.name || '').split('/').pop();
const jobName = (fnName) => `firebase-schedule-${fnName}-${REGION}`;

// Returns problems (empty = ok). Entries starting with "warning: " are reported but not fatal.
// account: the full address every function must run as, or falsy when the index.js does not ask for one.
function checkFunctions(expected, listed, account) {
  const byName = new Map(listed.map((f) => [shortName(f).toLowerCase(), f]));
  const problems = [];
  const wanted = [...expected.callables, ...expected.schedules];
  for (const name of wanted) {
    const f = byName.get(name.toLowerCase());
    if (!f) problems.push(`function ${name}: missing`);
    else if (f.state !== 'ACTIVE') problems.push(`function ${name}: state ${f.state}, want ACTIVE`);
    else if (account && functionAccount(f) !== account) {
      problems.push(`function ${name}: runs as ${functionAccount(f) ? accountLabel(functionAccount(f)) : '(no service account reported)'}, want ${accountLabel(account)}`);
    }
  }
  const known = new Set(wanted.map((n) => n.toLowerCase()));
  for (const key of byName.keys()) {
    if (!known.has(key)) problems.push(`${WARNING}function ${key} is deployed but not in index.js`);
  }
  return problems;
}

// opts.account: the full address every job token must be, or falsy. opts.functions: the listed functions, so a job token can
// be compared with its own function's account when no account is expected.
function checkSchedules(expectedNames, jobs, want, opts = {}) {
  const { account, functions = [] } = opts;
  const fnByName = new Map(functions.map((f) => [shortName(f).toLowerCase(), f]));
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
    const token = j.httpTarget && j.httpTarget.oidcToken && j.httpTarget.oidcToken.serviceAccountEmail;
    const wantToken = account || functionAccount(fnByName.get(fnName.toLowerCase()));
    if (token && wantToken && token !== wantToken) {
      problems.push(`schedule ${fnName}: job ${name} calls the function as ${accountLabel(token)} (its token), want ${accountLabel(wantToken)}`);
    }
  }
  return { problems, toPause };
}

// gitRunner: (cmd: string[]) => string, throwing on a non-zero exit. An unknown sha is refused (false).
function isAncestor(lastDeployedSha, thisSha, gitRunner) {
  if (!FULL_SHA.test(String(lastDeployedSha)) || !FULL_SHA.test(String(thisSha))) return false;
  try { gitRunner(['git', 'cat-file', '-e', `${lastDeployedSha}^{commit}`]); } catch (e) { return false; }
  try { gitRunner(['git', 'merge-base', '--is-ancestor', lastDeployedSha, thisSha]); return true; } catch (e) { return false; }
}

// An unauthenticated POST to a callable must be answered UNAUTHENTICATED. Returns a problem or null.
async function probeCallable(project, name, fetchFn) {
  const url = `https://${REGION}-${project}.cloudfunctions.net/${name}`;
  let status;
  let body;
  try {
    const res = await fetchFn(url, {
      method: 'POST', headers: { 'content-type': 'application/json' }, body: '{"data":{}}', signal: AbortSignal.timeout(PROBE_TIMEOUT_MS),
    });
    status = res.status;
    body = await res.text();
  } catch (e) {
    if (e && (e.name === 'TimeoutError' || e.name === 'AbortError')) return `callable ${name}: unauth probe timed out after ${PROBE_TIMEOUT_MS / 1000}s`;
    return `callable ${name}: unauth probe failed to connect`;
  }
  let code = null;
  try { code = JSON.parse(body).error.status; } catch (e) { /* not a callable error body */ }
  return code === 'UNAUTHENTICATED' ? null : `callable ${name}: unauth probe got HTTP ${status}, want UNAUTHENTICATED`;
}

const CODEBASE = 'server'; // server/firebase.json; the CLI labels each function with firebase-functions-codebase
const CODEBASE_LABEL = 'firebase-functions-codebase';

// Classifies the deployed functions for the pre-deploy check. A function labelled with this codebase that index.js does
// not export is removed. A listed function whose name matches an index.js export but whose label is missing, or names
// a DIFFERENT codebase, is ambiguous: the caller must fail, because it cannot tell which codebase the function belongs
// to, so it cannot tell what a deploy would delete. Unlabelled functions that match nothing are not ours (the CLI files
// them under its "default" codebase). { removed: [{name, region}], ambiguous: [name] }
function classifyDeployed(expected, listed) {
  const known = new Set([...expected.callables, ...expected.schedules].map((n) => n.toLowerCase()));
  const labelOf = (f) => (f.labels ? f.labels[CODEBASE_LABEL] : undefined);
  const matching = listed.filter((f) => known.has(shortName(f).toLowerCase()));
  const removed = listed
    .filter((f) => labelOf(f) === CODEBASE && !known.has(shortName(f).toLowerCase()))
    .map((f) => ({ name: shortName(f), region: (String(f.name).match(/\/locations\/([^/]+)\//) || [])[1] || REGION }));
  const ambiguous = matching.filter((f) => labelOf(f) !== CODEBASE).map(shortName);
  return { removed, ambiguous };
}

const gcloudJson = (run, args) => JSON.parse(run(['gcloud', ...args]) || '[]');

const pauseAllowed = (project, allowPause) => allowPause === true || String(project).endsWith('-stage');

async function verify({
  project, schedules, allowPause = false, indexSource, run, fetch: fetchFn, log = () => {},
}) {
  if (schedules === 'paused' && !pauseAllowed(project, allowPause)) {
    throw new Error(`refused: --schedules paused only runs on a project ending in -stage (or with --allow-pause); got ${project}`);
  }
  const expected = expectedFunctions(indexSource);
  const account = expectsRuntimeAccount(indexSource) ? runtimeAccountEmail(project) : null;
  const problems = [];
  const listed = gcloudJson(run, ['functions', 'list', '--v2', '--project', project, '--format=json']);
  problems.push(...checkFunctions(expected, listed, account));

  const listJobs = () => gcloudJson(run, ['scheduler', 'jobs', 'list', '--project', project, '--location', REGION, '--format=json']);
  let result = checkSchedules(expected.schedules, listJobs(), schedules, { account, functions: listed });
  if (schedules === 'paused' && result.toPause.length) {
    for (const name of result.toPause) {
      run(['gcloud', 'scheduler', 'jobs', 'pause', name, '--project', project, '--location', REGION]);
      log(`paused ${name}`);
    }
    result = checkSchedules(expected.schedules, listJobs(), schedules, { account, functions: listed });
  }
  problems.push(...result.problems);

  const probes = await Promise.all(expected.callables.map((n) => probeCallable(project, n, fetchFn)));
  problems.push(...probes.filter(Boolean));
  return { problems, expected };
}

const FLAGS = new Set(['allow-pause', 'precheck-removed']);

function parseArgs(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i += 1) {
    const key = argv[i].replace(/^--/, '');
    if (FLAGS.has(key)) out[key] = true;
    else { out[key] = argv[i + 1] === undefined ? '' : argv[i + 1]; i += 1; }
  }
  return out;
}

const USAGE = 'usage (either form also takes --index <path>): verify-deploy.js --project <id> --precheck-removed | --project <id> --schedules <paused|enabled> [--allow-pause] [--last-deployed <40-hex sha> --this <40-hex sha>] (the ancestor check needs full git history)';

// io: { run, fetch, indexSource, readFile (optional), stdout, stderr }, all injectable. Returns the exit code.
async function main(argv, io) {
  const { run, fetch: fetchFn, indexSource, stdout, stderr } = io;
  const args = parseArgs(argv);
  let source = indexSource;
  if (args.index !== undefined) {
    try { source = (io.readFile || ((f) => fs.readFileSync(f, 'utf8')))(args.index); } catch (e) {
      stderr(`cannot read --index ${args.index}: ${String(e.message).split('\n')[0]}`);
      return 1;
    }
  }
  if (args['precheck-removed'] === true) {
    if (!args.project) { stderr(USAGE); return 2; }
    try {
      const { removed, ambiguous } = classifyDeployed(expectedFunctions(source), gcloudJson(run, ['functions', 'list', '--v2', '--project', args.project, '--format=json']));
      if (!removed.length && !ambiguous.length) { stdout('precheck: no deployed function of this codebase is missing from index.js'); return 0; }
      if (removed.length) {
        stderr(`refused: ${removed.length} deployed function(s) are no longer in index.js. A deploy without --force would stop part-way, after the rules and indexes were released. Delete them first (see "A function removed from source" in server/DEPLOY.md), then re-run the job:`);
        for (const r of removed) stderr(`  firebase functions:delete ${r.name} --region ${r.region} --project ${args.project}`);
      }
      if (ambiguous.length) {
        stderr(`refused: cannot tell which codebase these functions belong to (the firebase-functions-codebase label is missing or names another codebase), so cannot tell what a deploy would delete: ${ambiguous.join(', ')}. Nothing was deployed. See "The precheck cannot tell the codebase" in server/DEPLOY.md.`);
      }
      return 1;
    } catch (e) {
      stderr(`precheck failed: ${String(e.message).split('\n')[0]}`);
      return 1;
    }
  }
  if (!args.project || !['paused', 'enabled'].includes(args.schedules)) {
    stderr(USAGE);
    return 2;
  }
  const hasLast = 'last-deployed' in args;
  const hasThis = 'this' in args;
  if (hasLast || hasThis) {
    if (!hasLast || !hasThis || !isAncestor(args['last-deployed'], args.this, run)) {
      stderr('refused: the last deployed commit is not a valid ancestor of this one (both full shas are required; unknown or unrelated shas are refused)');
      return 1;
    }
  }
  let result;
  try {
    result = await verify({
      project: args.project, schedules: args.schedules, allowPause: args['allow-pause'] === true, indexSource: source, run, fetch: fetchFn, log: stdout,
    });
  } catch (e) {
    stderr(String(e.message).split('\n')[0]);
    return 1;
  }
  const fatal = result.problems.filter((p) => !p.startsWith(WARNING));
  for (const p of result.problems) stdout(p);
  stdout(`${result.expected.callables.length} callables, ${result.expected.schedules.length} schedules checked: ${fatal.length} problem(s)`);
  return fatal.length ? 1 : 0;
}

module.exports = { expectsRuntimeAccount, runtimeAccountEmail, expectedFunctions, checkFunctions, checkSchedules, classifyDeployed, isAncestor, probeCallable, verify, jobName, main };

if (require.main === module) {
  const run = (cmd) => execFileSync(cmd[0], cmd.slice(1), { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  // The default index.js beside the script is read only when --index is absent: a copy kept elsewhere has none.
  const indexSource = process.argv.includes('--index') ? undefined : fs.readFileSync(path.join(__dirname, '..', 'index.js'), 'utf8');
  main(process.argv.slice(2), {
    run, fetch, indexSource, stdout: (l) => console.log(l), stderr: (l) => console.error(l),
  }).then((code) => process.exit(code));
}
