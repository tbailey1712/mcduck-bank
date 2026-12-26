'use strict';

// The field on banks/{bankId}/accounts/{uid} that says whether the account is paid interest.
const FLAG = 'interest_bearing';

// The flag on an account document's data: true, false, or null when the field is
// missing or not a boolean. Only the literal true is paid.
function flagOf(data) {
  const value = data ? data[FLAG] : undefined;
  return typeof value === 'boolean' ? value : null;
}

module.exports = { FLAG, flagOf };
