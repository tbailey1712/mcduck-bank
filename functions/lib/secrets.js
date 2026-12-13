const { defineSecret, defineString } = require('firebase-functions/params');

const SENDGRID_API_KEY = defineSecret('SENDGRID_API_KEY');
const TELEGRAM_BOT_TOKEN = defineSecret('TELEGRAM_BOT_TOKEN');
const TELEGRAM_CHAT_ID = defineString('TELEGRAM_CHAT_ID');

module.exports = { SENDGRID_API_KEY, TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID };
