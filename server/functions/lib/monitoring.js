'use strict';

// Error reporting to Sentry: errors only, scrubbed to a fixed shape, and silent unless a real
// DSN is configured outside the emulator. Nothing here may change what a caller receives or
// throw into a money move: every entry point swallows its own failures.

const FLUSH_MS = 2000;

// A secret has to hold something, so an unused one holds one of these words. Anything that is
// not an https URL is also treated as no DSN.
const PLACEHOLDERS = ['', 'placeholder', 'none', 'unset', 'disabled', 'changeme', 'todo', 'n/a'];

const isUsableDsn = (dsn) => {
  if (typeof dsn !== 'string') return false;
  const v = dsn.trim();
  return !PLACEHOLDERS.includes(v.toLowerCase()) && /^https:\/\/[^\s@]+@\S+$/.test(v);
};

// Tags are the only free-form values that survive. Safety comes from the fixed key list and from
// callers putting only code-chosen values under those keys (function name, kind, error code, the
// bank id claim, the uid, a count). The pattern only keeps out emails and sentences; it does not
// by itself exclude a number.
const SAFE_TAG = /^[A-Za-z0-9_.:-]{1,128}$/;
const TAG_KEYS = ['function', 'kind', 'code', 'bank_id', 'uid', 'failed_count'];

const pickTags = (tags) => {
  const out = {};
  if (!tags || typeof tags !== 'object') return out;
  for (const key of TAG_KEYS) {
    if (tags[key] === undefined || tags[key] === null) continue;
    const v = String(tags[key]);
    out[key] = SAFE_TAG.test(v) ? v : '[redacted]';
  }
  return out;
};

// Only the shape of a stack survives: file, function and position. Never local variables or source lines.
const scrubFrame = (f) => {
  if (!f || typeof f !== 'object') return null;
  const out = {};
  for (const k of ['filename', 'function', 'lineno', 'colno', 'in_app']) if (f[k] !== undefined) out[k] = f[k];
  return out;
};

// An error becomes its type and its code word and nothing else: a message can carry an amount, an
// email, a description or a reason, and no pattern can reliably find those. The event is rebuilt
// from an allowlist, so a field added by the SDK later is dropped until it is listed here.
function scrubEvent(event) {
  try {
    if (!event || typeof event !== 'object') return null;
    const tags = pickTags(event.tags);
    const values = Array.isArray(event.exception && event.exception.values) ? event.exception.values : [];
    const out = {
      tags,
      exception: {
        values: values.filter((v) => v && typeof v === 'object').map((v) => {
          const type = SAFE_TAG.test(String(v.type)) ? String(v.type) : 'Error';
          const frames = Array.isArray(v.stacktrace && v.stacktrace.frames) ? v.stacktrace.frames.map(scrubFrame).filter(Boolean) : [];
          const ex = { type, value: tags.code ? `${type} ${tags.code}` : type };
          if (frames.length) ex.stacktrace = { frames };
          return ex;
        }),
      },
    };
    for (const k of ['event_id', 'timestamp', 'level', 'platform', 'release']) if (event[k] !== undefined) out[k] = event[k];
    return out;
  } catch (e) {
    return null; // an event that cannot be scrubbed is not sent
  }
}

// `sdk` is @sentry/node, or a fake in tests. `emulator` is true when running in the emulator.
// `loadSdk` loads the SDK only once a usable DSN is seen, so a cold start with reporting off
// never loads it.
function createMonitor({
  sdk: given, loadSdk = null, emulator = false, flushMs = FLUSH_MS, options = {},
}) {
  let sdk = given;
  let live = false;
  let initialised = false;

  const monitor = {
    flushMs,

    // Starts reporting. Returns whether it is on. No DSN, a placeholder or the emulator: stays off.
    init(dsn) {
      try {
        if (emulator || !isUsableDsn(dsn)) return false;
        if (!initialised) {
          initialised = true;
          if (!sdk) sdk = loadSdk();
          sdk.init({
            ...options,
            dsn: dsn.trim(),
            sendDefaultPii: false,
            tracesSampleRate: 0,
            defaultIntegrations: false,
            maxBreadcrumbs: 0,
            integrations: [],
            // Pinned so an SDK upgrade cannot switch them on. The runtime channel injection
            // replaces Module.prototype._compile and starts a loader thread (installed
            // @sentry/node build/cjs/runtime/index.js:3094); none of it belongs in a server that moves money.
            enableRuntimeChannelInjection: false,
            enableOpenTelemetrySetup: false,
            sendClientReports: false,
            includeServerName: false,
            beforeSend: scrubEvent,
            beforeBreadcrumb: () => null,
          });
          live = true;
        }
        return live;
      } catch (e) {
        console.error('Monitoring: could not start');
        return false;
      }
    },

    // Reports one error with its tags. Returns whether it was handed to the SDK; never throws.
    capture(err, tags) {
      if (!live) return false;
      try {
        sdk.withScope((scope) => {
          scope.setTags(pickTags(tags));
          sdk.captureException(err);
        });
        return true;
      } catch (e) {
        return false;
      }
    },

    // Waits for queued events, but never longer than the limit and never fails.
    async flush() {
      if (!live) return false;
      let timer;
      try {
        const limit = new Promise((resolve) => { timer = setTimeout(() => resolve(false), monitor.flushMs); });
        return (await Promise.race([sdk.flush(monitor.flushMs), limit])) === true;
      } catch (e) {
        return false;
      } finally {
        clearTimeout(timer);
      }
    },
  };
  return monitor;
}

// Binds the monitor to how a function learns its DSN. arm() runs at the start of every call or
// job: it starts reporting once and never throws. The emulator never reads the secret.
function createReporting({ monitor, emulator = false, readDsn }) {
  return {
    monitor,
    arm() {
      if (emulator) return;
      try { monitor.init(readDsn()); } catch (e) { /* no secret value: reporting stays off */ }
    },
  };
}

// What a function is wired to when nothing is configured.
const offMonitor = { init: () => false, capture: () => false, flush: async () => false };

module.exports = {
  createMonitor, createReporting, scrubEvent, isUsableDsn, offMonitor, FLUSH_MS,
};
