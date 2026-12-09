// Test helpers: fake Worker env for node:test (Dollar Den v2-only).
//
// * D1 is emulated with node:sqlite (same SQL dialect, real migration).
//   The shim implements the D1 surface the worker uses:
//   prepare(sql).bind(...).all()/.first()/.run() and db.batch([...]).
// * No R2, no JWT/session secrets: the v2 worker binds only DB.

import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
export const MIGRATION_SQL_0001_V2 = readFileSync(
  join(root, 'migrations', '0001_v2.sql'),
  'utf8',
);
export const MIGRATION_SQL_0002_GUARDRAILS = readFileSync(
  join(root, 'migrations', '0002_guardrail_indexes.sql'),
  'utf8',
);
// All migrations in order (v2-only fresh install + idempotent guardrail
// indexes). The deploy job replays every file: the FakeD1 constructor must
// do the same so replay-idempotency regressions fail loudly in tests.
export const MIGRATION_SQL = MIGRATION_SQL_0001_V2 + '\n' + MIGRATION_SQL_0002_GUARDRAILS;

function normalizeValue(v) {
  // node:sqlite may return BigInt for INTEGER; D1 returns numbers.
  if (typeof v === 'bigint') return Number(v);
  return v;
}

function normalizeRow(row) {
  if (!row) return row;
  const out = {};
  for (const [k, v] of Object.entries(row)) out[k] = normalizeValue(v);
  return out;
}

class FakeStatement {
  constructor(db, sql) {
    this.db = db;
    this.sql = sql;
    this.params = [];
  }

  bind(...params) {
    // D1 also accepts bind(array); mirror that.
    this.params =
      Array.isArray(params[0]) && params.length === 1 ? params[0] : params;
    return this;
  }

  #run() {
    const stmt = this.db.prepare(this.sql);
    return stmt;
  }

  all() {
    // D1 .all() never throws on empty; returns { results: [] }.
    const rows = this.#run()
      .all(...this.params)
      .map(normalizeRow);
    return { results: rows, success: true };
  }

  first() {
    const row = this.#run().get(...this.params);
    return row === undefined ? null : normalizeRow(row);
  }

  run() {
    const info = this.#run().run(...this.params);
    return {
      success: true,
      meta: {
        changes: Number(info.changes),
        last_row_id: Number(info.lastInsertRowid),
      },
    };
  }
}

export class FakeD1 {
  constructor() {
    this.db = new DatabaseSync(':memory:');
    this.db.exec(MIGRATION_SQL);
  }

  prepare(sql) {
    return new FakeStatement(this.db, sql);
  }

  async batch(statements) {
    // Transactional here (pinned by helpers.test.js), but production D1
    // batch() only runs statements sequentially WITHOUT rollback -- so the
    // worker must never depend on batch atomicity. A conditional statement
    // matching zero rows does not stop later statements in prod; code
    // needing all-or-nothing must sequence single atomic statements and
    // check each result (see enrollDevice's consume-then-bind, which binds
    // only after the conditional consume reports changes === 1).
    const out = [];
    this.db.exec('BEGIN');
    try {
      for (const s of statements) out.push(s.run());
    } catch (e) {
      this.db.exec('ROLLBACK');
      throw e;
    }
    this.db.exec('COMMIT');
    return out;
  }

  exec(sql) {
    this.db.exec(sql);
  }
}

export function makeEnv(overrides = {}) {
  return {
    DB: new FakeD1(),
    ...overrides,
  };
}

export function url(path) {
  return `https://dollarden.test${path}`;
}

export async function postJson(path, env, body, headers = {}) {
  const { handleRequest } = await import('../src/worker.js');
  return handleRequest(
    new Request(url(path), {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...headers },
      body: JSON.stringify(body),
    }),
    env,
  );
}

export async function getJson(path, env, headers = {}) {
  const { handleRequest } = await import('../src/worker.js');
  return handleRequest(new Request(url(path), { headers }), env);
}
