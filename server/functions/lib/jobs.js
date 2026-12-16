'use strict';

const { Timestamp } = require('firebase-admin/firestore');
const { jobLogsCol } = require('./paths');
const { logFailure } = require('./errors');

// Errors in a log are a code and a message, never the whole object.
const describeError = (err) => ({
  code: String((err && err.code) || 'unknown'),
  message: String((err && err.message) || ''),
});

// One job_logs entry per bank per run. `result` is whatever the job returned.
async function writeJobLog(ctx, bankId, job, result, error = null) {
  const failed = error !== null || (result && result.failed > 0);
  await jobLogsCol(ctx.db, bankId).add({
    job,
    status: failed ? 'failed' : 'ok',
    result: result || null,
    error: error === null ? null : describeError(error),
    created_at: Timestamp.fromDate(ctx.now()),
  });
}

// Runs run(bankId) for every bank and logs each outcome. A failing bank never
// stops the next one; at the end the call throws if any bank or account failed,
// so the scheduled run shows as failed. A finding (a reconcile mismatch) is not a failure.
async function forEachBank(ctx, job, run) {
  const banks = await ctx.db.collection('banks').select().get();
  const failedBanks = [];
  for (const { id: bankId } of banks.docs) {
    let result = null;
    let error = null;
    try {
      // eslint-disable-next-line no-await-in-loop
      result = await run(bankId);
    } catch (err) {
      error = err;
      logFailure(`Job ${job} for bank ${bankId}`, err);
    }
    try {
      // eslint-disable-next-line no-await-in-loop
      await writeJobLog(ctx, bankId, job, result, error);
    } catch (err) {
      error = error || err;
      logFailure(`Job ${job} log for bank ${bankId}`, err);
    }
    if (error !== null || (result && result.failed > 0)) failedBanks.push(bankId);
  }
  if (failedBanks.length > 0) {
    throw new Error(`${job} failed for ${failedBanks.length} bank(s): ${failedBanks.join(', ')}`);
  }
}

module.exports = { writeJobLog, forEachBank };
