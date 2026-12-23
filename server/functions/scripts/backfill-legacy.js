'use strict';

// Fills legacy_comment and legacy_fields into a bank that was already migrated, from the
// old project. See lib/migration/backfill.js for the rules.
//
// Usage (from server/functions/):
//   node scripts/backfill-legacy.js --from <old-project> --to <new-project> --bank <bank-id> \
//     --manager <uid> --house <uid> [--write]
//
// The default is a dry run: it reads both projects and prints counts. --write sets only
// legacy_comment and legacy_fields, with update(), on documents that already exist and do
// not hold a different value. Nothing is created, replaced or deleted. The old project is
// only ever read. --manager and --house are the ones given to migrate.js. --to may not be
// mcduck-bank-2025.
//
// Credentials are Application Default Credentials. Listing sign-ins may need
// GOOGLE_CLOUD_QUOTA_PROJECT set to the source project.
//
// The console shows counts and document ids only. Exit code, as in migrate.js: 0 done, 1 ran
// but not clean (blockers, any document holding a different value, a failed write or
// read-back, in a dry run as well), 2 usage error or could not run. Documents that are not
// in conflict are still filled and verified before a conflict makes the exit code 1.

const { runBackfill } = require('../lib/migration/backfill');

const PRODUCTION = 'mcduck-bank-2025';
const VALUE_OPTIONS = ['from', 'to', 'bank', 'manager', 'house'];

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
  if (!/^[a-z][a-z0-9-]{3,28}[a-z0-9]$/.test(seen.from)) throw new UsageError('--from is not a project ID.');
  if (!/^[a-z][a-z0-9-]{3,28}[a-z0-9]$/.test(seen.to)) throw new UsageError('--to is not a project ID.');
  if (seen.from === seen.to) throw new UsageError('--from and --to must be different projects.');
  if (seen.to === PRODUCTION) throw new UsageError(`${PRODUCTION} may not be the target.`);
  if (!/^[A-Za-z0-9][A-Za-z0-9_-]{0,62}$/.test(seen.bank)) throw new UsageError('--bank is not a usable bank ID.');
  for (const name of ['manager', 'house']) {
    if (seen[name].includes('/') || seen[name].includes('@')) throw new UsageError(`--${name} must be a UID.`);
  }
  return {
    from: seen.from, to: seen.to, bankId: seen.bank, managerUid: seen.manager, houseUid: seen.house, write: seen.write === true,
  };
}

function realDeps(options) {
  const { initializeApp, applicationDefault } = require('firebase-admin/app'); // eslint-disable-line global-require
  const { getFirestore } = require('firebase-admin/firestore'); // eslint-disable-line global-require
  const { getAuth } = require('firebase-admin/auth'); // eslint-disable-line global-require
  const open = (project) => {
    const app = initializeApp({ credential: applicationDefault(), projectId: project }, project);
    return { db: getFirestore(app), auth: getAuth(app) };
  };
  return { openSource: () => open(options.from), openTarget: () => open(options.to) };
}

async function main(argv) {
  let options;
  try {
    options = parseArgs(argv);
  } catch (err) {
    if (!(err instanceof UsageError)) throw err;
    console.error(`${err.message} See the usage notes at the top of scripts/backfill-legacy.js.`);
    return 2;
  }
  if (process.env.FIRESTORE_EMULATOR_HOST || process.env.FIREBASE_AUTH_EMULATOR_HOST) {
    console.error('An emulator host is set; this script is for real projects. Unset it and retry.');
    return 2;
  }
  return runBackfill(options, realDeps(options));
}

if (require.main === module) {
  main(process.argv.slice(2)).then((code) => { process.exitCode = code; }, (err) => {
    console.error(`Could not run: ${String((err && err.code) || (err && err.name) || 'error')}`);
    process.exitCode = 2;
  });
}

module.exports = { parseArgs, UsageError };
