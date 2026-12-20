'use strict';

// Copies a family bank from the old Firebase project into the new server's data model.
//
// Usage (from server/functions/):
//   node scripts/migrate.js --from <old-project> --to <new-project> --bank <bank-id> \
//     --bank-name <name> --manager <uid> --house <uid> [--benchmark <percent>] [--write]
//
// The default is a dry run: it reads the old project, plans the copy, writes a report and
// stops. --write also writes the plan into the new project, which must be empty of every
// planned document and sign-in. The old project is only ever read. Nothing is overwritten,
// and a write that fails part-way is never resumed: clear the target first.
//
// Every option is required except --benchmark and --write, and each may be given once.
// --benchmark is the federal funds rate in percent with at most two decimals; without it
// the current rate is fetched from the New York Fed. --to may not be mcduck-bank-2025.
//
// Credentials are Application Default Credentials. Listing sign-ins may need
// GOOGLE_CLOUD_QUOTA_PROJECT set to the source project:
//   GOOGLE_CLOUD_QUOTA_PROJECT=<old-project> node scripts/migrate.js ...
//
// The console shows counts, blockers, warnings and the report's path only. Names and
// balances go only into the report, in server/migration-reports/ (git-ignored), readable
// by its owner alone.
//
// Exit code: 0 done, 1 blockers or a failed or refused write, 2 usage error or could not run.

const fs = require('node:fs');
const path = require('node:path');
const { readSource } = require('../lib/migration/read');
const { planMigration } = require('../lib/migration/plan');
const { writeMigration, MigrationError } = require('../lib/migration/write');
const { renderReport } = require('../lib/migration/report');

const PRODUCTION = 'mcduck-bank-2025';
const REPORT_DIR = path.join(__dirname, '..', '..', 'migration-reports');
const VALUE_OPTIONS = ['from', 'to', 'bank', 'bank-name', 'manager', 'house', 'benchmark'];
const REQUIRED = ['from', 'to', 'bank', 'bank-name', 'manager', 'house'];

class UsageError extends Error {}

// Strict: unknown, repeated or valueless options and extra words are all refused.
function parseArgs(argv) {
  const seen = {};
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (typeof arg !== 'string' || !arg.startsWith('--')) throw new UsageError('Unexpected argument; every argument is an option.');
    const name = arg.slice(2);
    if (name !== 'write' && !VALUE_OPTIONS.includes(name)) throw new UsageError(`Unknown option --${name}.`);
    if (Object.prototype.hasOwnProperty.call(seen, name)) throw new UsageError(`Option --${name} was given more than once.`);
    if (name === 'write') { seen.write = true; continue; }
    const value = argv[i + 1];
    if (value === undefined || value.startsWith('--') || value === '') throw new UsageError(`Option --${name} needs a value.`);
    seen[name] = value;
    i += 1;
  }
  for (const name of REQUIRED) if (!Object.prototype.hasOwnProperty.call(seen, name)) throw new UsageError(`Option --${name} is required.`);
  if (!/^[a-z][a-z0-9-]{3,28}[a-z0-9]$/.test(seen.from)) throw new UsageError('--from is not a project ID.');
  if (!/^[a-z][a-z0-9-]{3,28}[a-z0-9]$/.test(seen.to)) throw new UsageError('--to is not a project ID.');
  if (seen.from === seen.to) throw new UsageError('--from and --to must be different projects.');
  if (seen.to === PRODUCTION) throw new UsageError(`${PRODUCTION} may not be the target.`);
  if (!/^[A-Za-z0-9][A-Za-z0-9_-]{0,62}$/.test(seen.bank)) throw new UsageError('--bank is not a usable bank ID.');
  for (const name of ['manager', 'house']) {
    if (seen[name].includes('/') || seen[name].includes('@')) throw new UsageError(`--${name} must be a UID.`);
  }
  let benchmarkPercent = null;
  if (seen.benchmark !== undefined) {
    if (!/^\d{1,2}(\.\d{1,2})?$/.test(seen.benchmark)) throw new UsageError('--benchmark must be a percent with at most two decimals.');
    benchmarkPercent = Number(seen.benchmark);
    if (benchmarkPercent > 25) throw new UsageError('--benchmark must be from 0 to 25.');
  }
  return {
    from: seen.from,
    to: seen.to,
    bankId: seen.bank,
    bankName: seen['bank-name'],
    managerUid: seen.manager,
    houseUid: seen.house,
    benchmarkPercent,
    write: seen.write === true,
  };
}

function writeReport(dir, name, text) {
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const file = path.join(dir, name);
  fs.writeFileSync(file, text, { mode: 0o600, flag: 'wx' });
  return file;
}

// The whole job, with the connections passed in so tests can use emulators.
// deps: openSource() and openTarget() give { db, auth }; fetchBenchmark() gives a percent;
// reportDir, now() and log(line) are optional.
async function run(options, deps) {
  const log = deps.log || ((line) => console.log(line));
  const now = deps.now ? deps.now() : new Date();
  const dir = deps.reportDir || REPORT_DIR;

  let benchmarkPercent = options.benchmarkPercent;
  if (benchmarkPercent === null) {
    try {
      benchmarkPercent = await deps.fetchBenchmark(now);
    } catch (err) {
      log(`Could not get the federal funds rate (${err.code || err.name}). Give one with --benchmark.`);
      return 2;
    }
  }

  const source = deps.openSource();
  const read = await readSource(source.db, source.auth);
  const plan = planMigration(read, {
    bankId: options.bankId,
    bankName: options.bankName,
    managerUids: [options.managerUid],
    houseUid: options.houseUid,
    benchmarkPercent,
    now,
  });

  const stamp = now.toISOString().replace(/[:.]/g, '-');
  const file = writeReport(dir, `migration-${options.bankId}-${stamp}.txt`, renderReport(plan.report));
  const c = plan.report.counts;
  log(`${options.write ? 'WRITE' : 'DRY RUN'}: bank ${options.bankId}, ${options.from} to ${options.to}`);
  log(`Counts: ${c.accounts} accounts, ${c.transactions} transactions, ${c.requests} requests, ${c.requestsSkipped} requests skipped, ${c.auditLogs} audit logs, ${c.interestReservations} interest reservations, ${c.signInsImported} sign-ins to import, ${c.roundedRows} rounded rows, ${c.needsReview} accounts to review`);
  log(`House account ${options.houseUid}; manager ${options.managerUid}`);
  const left = plan.report.notCopied;
  const notCopied = [left.collections.length ? `collections ${left.collections.join(', ')}` : null, left.systemDocuments.length ? `system documents ${left.systemDocuments.join(', ')}` : null].filter(Boolean);
  if (notCopied.length) log(`Not copied: ${notCopied.join('; ')}`);
  for (const line of plan.report.blockers) log(`BLOCKER: ${line}`);
  for (const line of plan.report.warnings) log(`WARNING: ${line}`);
  log(`${c.blockers} blockers, ${c.warnings} warnings. Report: ${file}`);

  if (plan.blockers.length > 0) { log('Nothing was written: fix the blockers first.'); return 1; }
  if (!options.write) { log('Dry run: nothing was written.'); return 0; }

  const target = deps.openTarget();
  try {
    await writeMigration(target.db, target.auth, plan);
  } catch (err) {
    // Once a write may have started, no failure is "could not run": the target may be full.
    const known = err instanceof MigrationError;
    log(known ? `FAILED (${err.code}): ${err.message}` : `FAILED (unexpected ${String((err && err.code) || (err && err.name) || 'error')}): the target may hold a partial write and must be cleared before another try.`);
    for (const line of known ? err.details : []) log(`  ${line}`);
    return 1;
  }
  log('Written and verified: every document and sign-in was read back and matches the plan.');
  return 0;
}

function realDeps() {
  const { initializeApp, applicationDefault } = require('firebase-admin/app'); // eslint-disable-line global-require
  const { getFirestore } = require('firebase-admin/firestore'); // eslint-disable-line global-require
  const { getAuth } = require('firebase-admin/auth'); // eslint-disable-line global-require
  const { fetchBenchmarkPercent } = require('../lib/rates'); // eslint-disable-line global-require
  const open = (project) => {
    const app = initializeApp({ credential: applicationDefault(), projectId: project }, project);
    return { db: getFirestore(app), auth: getAuth(app) };
  };
  return { open, fetchBenchmark: (now) => fetchBenchmarkPercent(fetch, now) };
}

async function main(argv) {
  let options;
  try {
    options = parseArgs(argv);
  } catch (err) {
    if (!(err instanceof UsageError)) throw err;
    console.error(`${err.message} See the usage notes at the top of scripts/migrate.js.`);
    return 2;
  }
  if (process.env.FIRESTORE_EMULATOR_HOST || process.env.FIREBASE_AUTH_EMULATOR_HOST) {
    console.error('An emulator host is set; this script is for real projects. Unset it and retry.');
    return 2;
  }
  const real = realDeps();
  return run(options, {
    openSource: () => real.open(options.from),
    openTarget: () => real.open(options.to),
    fetchBenchmark: real.fetchBenchmark,
  });
}

if (require.main === module) {
  main(process.argv.slice(2)).then((code) => { process.exitCode = code; }, (err) => {
    console.error(`Could not run: ${String((err && err.code) || (err && err.name) || 'error')}`);
    process.exitCode = 2;
  });
}

module.exports = { parseArgs, run, UsageError };
