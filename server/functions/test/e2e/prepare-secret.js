'use strict';
// The Functions emulator reads secrets from .secret.local. Writes a dummy one for the e2e
// run, only if there is none: an existing file is neither read nor overwritten. The
// emulator never sends email, so the value is never used.
const fs = require('node:fs');
const path = require('node:path');

const file = path.join(__dirname, '..', '..', '.secret.local');
try {
  fs.writeFileSync(file, 'SENDGRID_API_KEY=fake-key-for-emulator-tests-only\n', { flag: 'wx' });
  console.log('Wrote a dummy .secret.local (git-ignored)');
} catch (err) {
  if (err.code !== 'EEXIST') throw err;
  console.log('.secret.local already exists; left alone');
}
