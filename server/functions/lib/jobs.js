'use strict';

const { Timestamp } = require('firebase-admin/firestore');
const { jobLogsCol } = require('./paths');
const { logFailure } = require('./errors');
const { notify } = require('./handlers');

// A result is a failure when it lists any of: `failed` (an account could not be done),
// `mismatches` (an account does not match its ledger), `missing` (a job that should have
// run did not) or `unchecked` (that check could not be run). Only arrays with entries count.
const hasEntries = (list) => Array.isArray(list) && list.length > 0;
const hasFailures = (result) => Boolean(result)
  && (hasEntries(result.failed) || hasEntries(result.mismatches) || hasEntries(result.missing)
    || hasEntries(result.unchecked));

// Errors in a log are a code and a message, never the whole object.
const describeError = (err) => ({
  code: String((err && err.code) || 'unknown'),
  message: String((err && err.message) || ''),
});

// One job_logs entry per bank per run. `result` is whatever the job returned.
async function writeJobLog(ctx, bankId, job, result, error = null) {
  const failed = error !== null || hasFailures(result);
  await jobLogsCol(ctx.db, bankId).add({
    job,
    status: failed ? 'failed' : 'ok',
    result: result || null,
    error: error === null ? null : describeError(error),
    created_at: Timestamp.fromDate(ctx.now()),
  });
}

// Sends every message after all the money work and logs are done, within one
// time limit, so a stuck push can neither change a result nor keep the run open.
async function sendMessages(ctx, queued) {
  const limit = ctx.pushTimeoutMs === undefined ? 10000 : ctx.pushTimeoutMs;
  let timer;
  const timeout = new Promise((resolve) => { timer = setTimeout(() => resolve('timeout'), limit); });
  // All at once: one stuck push must not silence the ones behind it. notify never rejects.
  // No limit per push: the total above is the only one.
  const sending = Promise.all(queued.map(({ bankId, to, uid, msg }) => notify(
    () => (to === 'user' ? ctx.push.toUser(bankId, uid, msg) : ctx.push.toManagers(bankId, msg)),
    null,
  ))).then(() => 'done');
  const outcome = await Promise.race([sending, timeout]);
  clearTimeout(timer);
  if (outcome === 'timeout') console.error(`Jobs: pushes did not finish within ${limit} ms`);
}

// Runs run(bankId) for every bank and logs each outcome. run returns its result
// and the messages to send; messages are stripped from the log and sent last.
// A failing bank never stops the next one; at the end the call throws if there
// were no banks, or any bank or account failed, or reconcile found a mismatch or
// a missing interest run, so the scheduled run shows as failed and the alert
// email fires. Every bank is still checked, and the messages go out, first.
// The thrown message names banks and counts only, never accounts or amounts.
async function forEachBank(ctx, job, run) {
  const banks = await ctx.db.collection('banks').select().get();
  if (banks.empty) throw new Error(`${job} found no banks to run`);
  const failedBanks = [];
  const queued = [];
  for (const { id: bankId } of banks.docs) {
    let result = null;
    let error = null;
    try {
      // eslint-disable-next-line no-await-in-loop
      const { messages = [], ...rest } = await run(bankId);
      result = rest;
      for (const m of messages) queued.push({ bankId, ...m });
    } catch (err) {
      error = err;
      // A run that throws may carry messages for the managers (see interest.js).
      if (Array.isArray(err && err.messages)) for (const m of err.messages) queued.push({ bankId, ...m });
      logFailure(`Job ${job} for bank ${bankId}`, err);
    }
    try {
      // eslint-disable-next-line no-await-in-loop
      await writeJobLog(ctx, bankId, job, result, error);
    } catch (err) {
      error = error || err;
      logFailure(`Job ${job} log for bank ${bankId}`, err);
    }
    if (error !== null || hasFailures(result)) failedBanks.push(bankId);
  }
  await sendMessages(ctx, queued);
  if (failedBanks.length > 0) {
    throw new Error(`${job} failed for ${failedBanks.length} bank(s): ${failedBanks.join(', ')}`);
  }
}

module.exports = { writeJobLog, forEachBank, sendMessages, hasFailures };
