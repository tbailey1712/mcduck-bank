#!/usr/bin/env node
'use strict';
// Makes each scheduled function's Cloud Scheduler job call it as the account the function ACTUALLY runs as.
//
//   node scripts/align-schedules.js --project <id> [--index <path>]
//
// Why: the Firebase CLI sets a scheduled function's invoker from the function's account on every deploy, but it never
// changes the token account of a job that already exists. After the functions' account changes (to functions-runtime,
// or back on a rollback) the jobs would keep the old token. Run after the functions deploy and before verify-deploy.js.
//
// For each scheduled function exported by index.js (--index, default: the one beside this script; a copy kept elsewhere
// needs --index): reads the deployed functions and the jobs; if a job's token account differs from its function's
// deployed account, updates ONLY that job's token account (and passes its token audience again if it had one). Nothing
// else is changed. Reads the job back afterwards: the token must be the wanted one, the audience, schedule, time zone
// and target unchanged. Job state: gcloud's documentation does not say whether an update keeps a paused job paused, so
// a job that was PAUSED before is looked at after the update on EVERY path (update error, failed read-back too) and
// paused again if it is not paused; if that cannot be confirmed the run fails. An enabled job is never paused,
// nothing is ever resumed. A job in UPDATE_FAILED is retried even if its token already reads right; any other state
// that is not ENABLED or PAUSED is reported (non-zero exit), never "already follows".
// Prints job names, and gcloud's own error text with URLs and runs of 10 or more digits masked and any address
// hidden. Exits non-zero if a job or function is missing, an account is not reported, an update fails or the
// read-back differs. Node built-ins only.
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const REGION = 'us-central1';
const jobName = (fnName) => `firebase-schedule-${fnName}-${REGION}`;
const shortName = (r) => String((r && r.name) || '').split('/').pop();

// Names of the scheduled exports: `exports.x = onSchedule(` or the file's own `scheduled(`.
function scheduledNames(indexSource) {
  const names = [];
  const re = /^\s*exports\.(\w+)\s*=\s*(onSchedule|scheduled)\s*\(/gm;
  let m = re.exec(indexSource);
  while (m) { names.push(m[1]); m = re.exec(indexSource); }
  return names;
}

const token = (j) => (j && j.httpTarget && j.httpTarget.oidcToken) || null;
const fnAccount = (f) => (f && f.serviceConfig && f.serviceConfig.serviceAccountEmail) || null;
const json = (run, args) => JSON.parse(run(['gcloud', ...args]) || '[]');
const jobArgs = (project) => ['--project', project, '--location', REGION];

// What an update must not change.
const untouched = (j) => JSON.stringify([j.schedule, j.timeZone, j.attemptDeadline, j.retryConfig,
  j.httpTarget && j.httpTarget.uri, j.httpTarget && j.httpTarget.httpMethod, j.httpTarget && j.httpTarget.body]);

// gcloud's own message, made safe for a public log: URLs, runs of 10 or more digits (project numbers) and any address
// are masked, and the length is capped. Never print an error from gcloud any other way.
function scrub(e) {
  const raw = `${(e && e.stderr) || ''} ${(e && e.message) || ''}`;
  return raw
    .replace(/[A-Za-z][A-Za-z0-9+.-]*:\/\/[^\s"'<>)]+/g, '<url>')
    .replace(/[^\s"'<>(),;=:]+@[^\s"'<>(),;]+/g, '<address>')
    .replace(/\d{10,}/g, '<digits>')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 400);
}

const OK_STATES = ['ENABLED', 'PAUSED'];

// Returns { problems: string[], notes: string[] }. run: (cmd: string[]) => string, throwing on a non-zero exit.
function align({ project, indexSource, run }) {
  const problems = [];
  const notes = [];
  const funcs = new Map(json(run, ['functions', 'list', '--v2', '--project', project, '--format=json']).map((f) => [shortName(f).toLowerCase(), f]));
  const jobs = new Map(json(run, ['scheduler', 'jobs', 'list', ...jobArgs(project), '--format=json']).map((j) => [shortName(j), j]));
  const describe = (name) => json(run, ['scheduler', 'jobs', 'describe', name, ...jobArgs(project), '--format=json']);

  for (const fnName of scheduledNames(indexSource)) {
    const name = jobName(fnName);
    const f = funcs.get(fnName.toLowerCase());
    const job = jobs.get(name);
    if (!f) { problems.push(`schedule ${fnName}: function missing`); continue; }
    if (!job) { problems.push(`schedule ${fnName}: job ${name} missing`); continue; }
    const want = fnAccount(f);
    if (!want) { problems.push(`schedule ${fnName}: the function reports no service account; job ${name} left alone`); continue; }
    const have = token(job);
    if (!have) { problems.push(`schedule ${fnName}: job ${name} has no OIDC token; left alone`); continue; }
    // A job whose last update failed is retried even when its token already reads right: the token shown may not be live.
    if (have.serviceAccountEmail === want && job.state !== 'UPDATE_FAILED') {
      if (OK_STATES.includes(job.state)) notes.push(`${name}: already follows its function`);
      else problems.push(`schedule ${fnName}: job ${name} is in state ${job.state}, which this script does not change; look at it with gcloud scheduler jobs describe`);
      continue;
    }

    const wasPaused = job.state === 'PAUSED';
    const before = { state: job.state, audience: have.audience, rest: untouched(job) };
    const cmd = ['gcloud', 'scheduler', 'jobs', 'update', 'http', name, ...jobArgs(project), `--oidc-service-account-email=${want}`];
    if (have.audience) cmd.push(`--oidc-token-audience=${have.audience}`);
    let updateError = null;
    try { run(cmd); } catch (e) { updateError = e; }

    // Whatever happened to the update, a job that was paused must end paused: look, and pause it again if it is not.
    // An enabled job is never paused; nothing is resumed.
    let after = null;
    try { after = describe(name); } catch (e) { after = null; }
    let pausedAgain = false;
    if (wasPaused && (!after || after.state !== 'PAUSED')) {
      try {
        run(['gcloud', 'scheduler', 'jobs', 'pause', name, ...jobArgs(project)]);
        pausedAgain = true;
      } catch (e) { /* reported below */ }
      try { after = describe(name); } catch (e) { after = null; }
    }

    if (updateError) problems.push(`schedule ${fnName}: updating job ${name} failed: ${scrub(updateError)}`);
    if (wasPaused) {
      if (after && after.state === 'PAUSED') { if (pausedAgain) notes.push(`${name}: was paused, the update left it running, paused again`); }
      else problems.push(`schedule ${fnName}: job ${name} was paused and could not be confirmed paused; check it with gcloud scheduler jobs describe`);
    }
    if (updateError) continue;
    if (!after) { problems.push(`schedule ${fnName}: could not read job ${name} back after the update`); continue; }

    const t = token(after) || {};
    const bad = [];
    if (t.serviceAccountEmail !== want) bad.push('token account not changed');
    if (before.audience && t.audience !== before.audience) bad.push('token audience changed');
    if (untouched(after) !== before.rest) bad.push('schedule or target changed');
    if (before.state === 'UPDATE_FAILED') { if (!OK_STATES.includes(after.state)) bad.push(`state is still ${after.state}`); }
    else if (after.state !== before.state) bad.push(`state changed from ${before.state} to ${after.state}`);
    if (bad.length) problems.push(`schedule ${fnName}: job ${name} after the update: ${bad.join(', ')}`);
    else notes.push(`${name}: token account updated to follow its function`);
  }
  return { problems, notes };
}

const USAGE = 'usage: align-schedules.js --project <id> [--index <path>]';

// io: { run, indexSource, readFile (optional), stdout, stderr }. Returns the exit code.
async function main(argv, io) {
  const { run, stdout, stderr } = io;
  const args = {};
  for (let i = 0; i < argv.length; i += 2) args[argv[i].replace(/^--/, '')] = argv[i + 1] === undefined ? '' : argv[i + 1];
  if (!args.project) { stderr(USAGE); return 2; }
  let source = io.indexSource;
  if (args.index !== undefined) {
    try { source = (io.readFile || ((f) => fs.readFileSync(f, 'utf8')))(args.index); } catch (e) {
      stderr(`cannot read --index ${args.index}: ${String(e.message).split('\n')[0]}`);
      return 1;
    }
  }
  let result;
  try { result = align({ project: args.project, indexSource: source, run }); } catch (e) {
    stderr(`could not list the functions and jobs; nothing was changed: ${scrub(e)}`);
    return 1;
  }
  for (const n of result.notes) stdout(n);
  for (const p of result.problems) stderr(p);
  stdout(`${result.problems.length} problem(s)`);
  return result.problems.length ? 1 : 0;
}

module.exports = { align, main, jobName, scheduledNames, scrub };

if (require.main === module) {
  const run = (cmd) => execFileSync(cmd[0], cmd.slice(1), { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  const indexSource = process.argv.includes('--index') ? undefined : fs.readFileSync(path.join(__dirname, '..', 'index.js'), 'utf8');
  main(process.argv.slice(2), { run, indexSource, stdout: (l) => console.log(l), stderr: (l) => console.error(l) }).then((c) => process.exit(c));
}
