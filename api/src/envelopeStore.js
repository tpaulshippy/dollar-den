// Shared LWW envelope upsert for the blind sync PUT path and the agent
// REST write path. Extracted verbatim from worker.js handleE2EPut so both
// paths store envelopes with identical atomicity semantics; behavior is
// pinned by the existing sync tests plus the agent API tests.
//
// Atomic LWW upsert: one statement per envelope -- the WHERE guard keeps a
// strictly older write from clobbering a newer stored row even when two
// PUTs interleave (no read-then-write race). Guard-blocked statements
// report meta.changes === 0 and their ids are NOT stored (stale, lost).
// The upsert also reassigns rowid to MAX(rowid)+1 on every effective
// write: without this, an in-place update keeps its old rowid and stays
// hidden past an `afterSeq` cursor that already paged past it, so a
// device would keep the stale version forever. (A plain DELETE+INSERT
// cannot guarantee this: SQLite reuses rowid 1 when the table is empty.)
// Atomicity is per statement: a 500-envelope PUT commits as ≤5 separate
// batch transactions, so a mid-request failure can leave partial `stored`
// (truthfully reported per batch for client reconciliation). Concurrent
// different-id PUTs can theoretically collide on the same MAX+1 rowid;
// the loser 500s its batch and the client retries with a fresh ts.

// D1 batch chunk size for envelope upserts.
const UPSERT_CHUNK = 100;

// Stores a validated batch (see validateE2EPushBatch) under `hash` and
// returns the ids that actually landed (LWW guard winners), in batch order.
export async function storeEnvelopes(db, hash, batch) {
  const stmts = batch.map(item => {
    const header = JSON.stringify({
      v: item.v,
      alg: item.alg,
      kid: item.kid,
      householdHash: item.householdHash,
      id: item.id,
      entity: item.entity,
      updatedAt: item.updatedAt,
      deviceId: item.deviceId,
      deleted: item.deleted,
    });
    return db.prepare(
      `INSERT INTO e2e_envelopes
         (household_hash, id, updated_at, device_id, deleted, header, nonce, ciphertext)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT (household_hash, id) DO UPDATE SET
         rowid = (SELECT COALESCE(MAX(rowid), 0) + 1 FROM e2e_envelopes),
         updated_at = excluded.updated_at, device_id = excluded.device_id,
         deleted = excluded.deleted, header = excluded.header,
         nonce = excluded.nonce, ciphertext = excluded.ciphertext
       WHERE excluded.updated_at >= e2e_envelopes.updated_at`,
    ).bind(
      hash,
      item.id,
      item.updatedAt,
      item.deviceId,
      item.deleted ? 1 : 0,
      header,
      item.nonce,
      item.ciphertext,
    );
  });
  const stored = [];
  for (let i = 0; i < stmts.length; i += UPSERT_CHUNK) {
    const results = await db.batch(stmts.slice(i, i + UPSERT_CHUNK));
    results.forEach((r, j) => {
      if ((r.meta?.changes ?? 0) === 1) stored.push(batch[i + j].id);
    });
  }
  return stored;
}
