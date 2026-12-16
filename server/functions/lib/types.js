'use strict';

// Single definition of ledger transaction types. `reversal` takes the opposite
// direction of the entry it reverses, so it has no fixed direction here.
const TRANSACTION_TYPES = Object.freeze({
  deposit: 'credit',
  interest: 'credit',
  withdrawal: 'debit',
  service_charge: 'debit',
  bankfee: 'debit', // legacy: accepted in migration, not offered for new entries
  reversal: null,
});

const ADMIN_ENTRY_TYPES = Object.freeze(['deposit', 'withdrawal', 'service_charge', 'interest']);

function directionFor(type) {
  const direction = Object.prototype.hasOwnProperty.call(TRANSACTION_TYPES, type)
    ? TRANSACTION_TYPES[type]
    : undefined;
  if (!direction) {
    throw new Error(`No fixed direction for transaction type: ${type}`);
  }
  return direction;
}

module.exports = { TRANSACTION_TYPES, directionFor, ADMIN_ENTRY_TYPES };
