'use strict';

// Gives every existing account its interest_bearing flag. Run once per environment after the
// first deploy of version 1.5.
//
// Usage (from server/functions/):
//   node scripts/set-interest-flags.js --project <project-id> --bank <bank-id> [--write]
//
// The default is a dry run: it reads the bank and prints what it would set. --write sets only
// the interest_bearing field, with update(), one account at a time. Members with no flag get
// true; the house account (private/settings.house_account_uid) gets false. A member who
// already has true or false is left alone, so the script is safe to run again. Nothing is
// created, replaced or deleted. --project may not be mcduck-bank-2025 (the frozen old project).
//
// Credentials are Application Default Credentials.
//
// The console shows counts and account ids only. Exit code: 0 done, 1 any failed write,
// 2 usage error or could not run.

const PRODUCTION = 'mcduck-bank-2025';
const VALUE_OPTIONS = ['project', 'bank'];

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
  for (const name of VALUE_OPTIONS) if (!Object.prototype.hasOwnProperty.call(seen, name)) throw new UsageError(`Option --${name} is required.`);
  if (!/^[a-z][a-z0-9-]{3,28}[a-z0-9]$/.test(seen.project)) throw new UsageError('--project is not a project ID.');
  if (seen.project === PRODUCTION) throw new UsageError(`${PRODUCTION} is the frozen old project and may not be used.`);
  if (!/^[A-Za-z0-9][A-Za-z0-9_-]{0,62}$/.test(seen.bank)) throw new UsageError('--bank is not a usable bank ID.');
  return { project: seen.project, bankId: seen.bank, write: seen.write === true };
}

function realDeps() {
  const { runSetup } = require('../lib/interestFlagSetup'); // eslint-disable-line global-require
  const openDb = (project) => {
    const { initializeApp, applicationDefault } = require('firebase-admin/app'); // eslint-disable-line global-require
    const { getFirestore } = require('firebase-admin/firestore'); // eslint-disable-line global-require
    return getFirestore(initializeApp({ credential: applicationDefault(), projectId: project }));
  };
  return { openDb, runSetup };
}

async function main(argv, deps = realDeps(), io = console) {
  let options;
  try {
    options = parseArgs(argv);
  } catch (err) {
    if (!(err instanceof UsageError)) throw err;
    io.error(`${err.message} See the usage notes at the top of scripts/set-interest-flags.js.`);
    return 2;
  }
  if (process.env.FIRESTORE_EMULATOR_HOST || process.env.FIREBASE_AUTH_EMULATOR_HOST) {
    io.error('An emulator host is set; this script is for real projects. Unset it and retry.');
    return 2;
  }
  const result = await deps.runSetup({
    db: deps.openDb(options.project), bankId: options.bankId, write: options.write, log: io.log,
  });
  io.log(options.write
    ? `done: ${result.written} written, ${result.failed.length} failed`
    : `dry run: ${result.toSet.length} would be set; run again with --write`);
  return result.failed.length > 0 ? 1 : 0;
}

if (require.main === module) {
  main(process.argv.slice(2)).then((code) => { process.exitCode = code; }, (err) => {
    console.error(`Could not run: ${String((err && err.code) || (err && err.name) || 'error')}`);
    process.exitCode = 2;
  });
}

module.exports = { parseArgs, UsageError, main };
