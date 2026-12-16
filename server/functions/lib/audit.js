'use strict';

const { FieldValue } = require('firebase-admin/firestore');
const { auditCol } = require('./paths');

// Writes only through the given transaction, so the entry commits or fails
// together with the change it describes.
function writeAudit(txn, db, bankId, { action, actorUid, targetUid = null, refId = null, details = null }) {
  txn.create(auditCol(db, bankId).doc(), {
    action,
    actor_uid: actorUid,
    target_uid: targetUid,
    ref_id: refId,
    details,
    created_at: FieldValue.serverTimestamp(),
  });
}

module.exports = { writeAudit };
