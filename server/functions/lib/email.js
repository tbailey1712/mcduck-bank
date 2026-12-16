'use strict';

const SEND_URL = 'https://api.sendgrid.com/v3/mail/send';

// Errors here carry a code and a fixed message only: never the key, an address
// or anything the service replied with.
const emailError = (code, message) => Object.assign(new Error(message), { code });

// A plain-text copy of the HTML, for mail clients that ask for one.
function toText(html) {
  return String(html)
    .replace(/<(style|title)[^>]*>[\s\S]*?<\/\1>/gi, ' ')
    .replace(/<[^>]*>/g, ' ')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/&amp;/g, '&')
    .replace(/\s+/g, ' ')
    .trim();
}

// Sends one message through the SendGrid v3 mail API. `fetch` and `timeoutMs`
// are there for tests.
function createEmailSender({
  apiKey, from, fetch: fetchFn = fetch, timeoutMs = 10000,
}) {
  const key = typeof apiKey === 'string' ? apiKey.trim() : '';
  const sender = typeof from === 'string' ? from.trim() : '';
  if (key === '' || sender === '') throw emailError('email/not-configured', 'The email sender needs an API key and a from address.');

  return async function sendEmail(to, subject, html) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    let res;
    try {
      res = await fetchFn(SEND_URL, {
        method: 'POST',
        headers: { Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({
          personalizations: [{ to: [{ email: to }] }],
          from: { email: sender },
          subject,
          content: [{ type: 'text/plain', value: toText(html) }, { type: 'text/html', value: html }],
        }),
        signal: controller.signal,
      });
    } catch (err) {
      if (controller.signal.aborted) throw emailError('email/timeout', 'The email service did not answer in time.');
      throw emailError('email/network', 'The email service could not be reached.');
    } finally {
      clearTimeout(timer);
    }
    // The reply is never read; let go of it so the connection is freed.
    if (res.body && typeof res.body.cancel === 'function') res.body.cancel().catch(() => {});
    if (!res.ok) {
      throw emailError(`email/http-${res.status}`, `The email service refused the message (${res.status}).`);
    }
  };
}

module.exports = { createEmailSender };
