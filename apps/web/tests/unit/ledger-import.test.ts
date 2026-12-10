import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { PGlite } from '@electric-sql/pglite'
import { importLedgerMutation } from '@florin/db-pg'
import type { SQL } from 'drizzle-orm'
import { PgDialect } from 'drizzle-orm/pg-core'
import { drizzle } from 'drizzle-orm/pglite'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { NotALedgerError, readIosLedger } from '@/server/import/read-ios-ledger'
import { toPgText } from '../../../../packages/db-pg/src/actions/import-ledger'

const ACC = '11111111-1111-4111-8111-111111111111'
const CONN = '22222222-2222-4222-8222-222222222222'
const TX_OLD = '33333333-3333-4333-8333-333333333333'
const TX_EDITED = '44444444-4444-4444-8444-444444444444'
const TX_NEW = '55555555-5555-4555-8555-555555555555'
const TX_CLASH = '66666666-6666-4666-8666-666666666666'
const CAT = '77777777-7777-4777-8777-777777777777'
const TX_GONE = '99999999-9999-4999-8999-999999999999'

const SERVER_SCHEMA = `
  CREATE TYPE sync_provider AS ENUM ('enable_banking', 'manual');
  CREATE TYPE transaction_source AS ENUM ('enable_banking', 'manual');
  CREATE TABLE bank_connections (id uuid PRIMARY KEY);
  CREATE TABLE accounts (
    id uuid PRIMARY KEY, name text NOT NULL, sync_provider sync_provider,
    bank_connection_id uuid REFERENCES bank_connections(id),
    current_balance numeric(14,2) NOT NULL DEFAULT 0, is_active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());
  CREATE TABLE categories (id uuid PRIMARY KEY, name text NOT NULL);
  CREATE TABLE transactions (
    id uuid PRIMARY KEY, account_id uuid REFERENCES accounts(id), category_id uuid REFERENCES categories(id),
    occurred_at timestamptz NOT NULL, amount numeric(14,2) NOT NULL, payee text NOT NULL DEFAULT '',
    source transaction_source NOT NULL, external_id text, transfer_pair_id uuid,
    deleted_at timestamptz, created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now());
  CREATE UNIQUE INDEX tx_source_ext ON transactions (source, external_id) WHERE external_id IS NOT NULL;
  INSERT INTO bank_connections VALUES ('${CONN}');
  INSERT INTO accounts (id, name, sync_provider, bank_connection_id, current_balance, updated_at)
    VALUES ('${ACC}', 'Checking', 'enable_banking', '${CONN}', 100, '2026-01-01T00:00:00Z');
  INSERT INTO transactions (id, account_id, occurred_at, amount, payee, source, external_id, updated_at) VALUES
    ('${TX_OLD}', '${ACC}', '2026-01-02', -10, 'Server wins', 'manual', NULL, '2026-03-01T00:00:00Z'),
    ('${TX_EDITED}', '${ACC}', '2026-01-03', -20, 'Before', 'enable_banking', 'ref-1', '2026-01-03T00:00:00Z'),
    ('${TX_CLASH}', '${ACC}', '2026-01-04', -5, 'Holds ref-2', 'enable_banking', 'ref-2', '2026-01-04T00:00:00Z'),
    ('${TX_GONE}', '${ACC}', '2026-01-05', -3, 'Deleted on phone', 'manual', NULL, '2026-01-05T00:00:00Z');
`

/** An export as the phone writes it: upper-case ids, its own labels, SQLite types. */
function writePhoneExport(file: string) {
  const db = new DatabaseSync(file)
  db.exec(`
    CREATE TABLE accounts (id TEXT, name TEXT, sync_provider TEXT, bank_connection_id TEXT,
      current_balance REAL, is_active INTEGER, created_at TEXT, updated_at TEXT);
    CREATE TABLE categories (id TEXT, name TEXT, emoji TEXT);
    CREATE TABLE transactions (id TEXT, account_id TEXT, category_id TEXT, occurred_at TEXT,
      amount REAL, payee TEXT, source TEXT, external_id TEXT, transfer_pair_id TEXT,
      deleted_at TEXT, created_at TEXT, updated_at TEXT, receipt_id TEXT);
    CREATE TABLE receipts (id TEXT);
  `)
  db.prepare('INSERT INTO accounts VALUES (?,?,?,?,?,?,?,?)').run(
    ACC.toUpperCase(),
    'Checking',
    'server',
    'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA',
    250.5,
    0,
    '2025-12-01 00:00:00',
    '2026-02-01 08:00:00',
  )
  db.prepare('INSERT INTO categories VALUES (?,?,?)').run(CAT.toUpperCase(), 'Meals', null)
  const tx = db.prepare('INSERT INTO transactions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)')
  // Older than the server's copy: must not overwrite it.
  tx.run(
    TX_OLD.toUpperCase(),
    ACC.toUpperCase(),
    null,
    '2026-01-02T00:00:00Z',
    -99,
    'Phone stale',
    'server',
    null,
    null,
    null,
    '2026-01-02 00:00:00',
    '2026-02-01 00:00:00',
    null,
  )
  // Recategorised and marked as a transfer on the phone, later than the server.
  tx.run(
    TX_EDITED.toUpperCase(),
    ACC.toUpperCase(),
    CAT.toUpperCase(),
    '2026-01-03T00:00:00Z',
    -20,
    'After',
    'server',
    'ref-9',
    `imported:${TX_EDITED.toUpperCase()}`,
    null,
    '2026-01-03 00:00:00',
    '2026-02-10 12:30:00',
    'R1',
  )
  // Only on the phone.
  tx.run(
    TX_NEW.toUpperCase(),
    ACC.toUpperCase(),
    CAT.toUpperCase(),
    '2026-02-05T00:00:00.000Z',
    -7.25,
    'New coffee',
    'manual',
    null,
    null,
    null,
    '2026-02-05 09:00:00',
    '2026-02-05 09:00:00',
    null,
  )
  // A new id whose bank reference the server already holds under another id.
  tx.run(
    '88888888-8888-4888-8888-888888888888',
    ACC.toUpperCase(),
    null,
    '2026-01-04T00:00:00Z',
    -5,
    'Duplicate',
    'enable_banking',
    'ref-2',
    null,
    null,
    '2026-01-04 00:00:00',
    '2026-02-06 00:00:00',
    null,
  )
  // Deleted on the phone, which stamps deleted_at and leaves updated_at as it was.
  tx.run(
    TX_GONE.toUpperCase(),
    ACC.toUpperCase(),
    null,
    '2026-01-05T00:00:00Z',
    -3,
    'Deleted on phone',
    'manual',
    null,
    null,
    '2026-02-20 10:00:00',
    '2026-01-05 00:00:00',
    '2026-01-05 00:00:00',
    null,
  )
  db.close()
}

describe('iPhone export import', () => {
  let dir: string
  let file: string
  let pg: PGlite

  beforeEach(async () => {
    dir = mkdtempSync(path.join(tmpdir(), 'florin-import-test-'))
    file = path.join(dir, 'export.sqlite')
    writePhoneExport(file)
    pg = new PGlite()
    await pg.exec(SERVER_SCHEMA)
  })

  afterEach(async () => {
    await pg.close()
    rmSync(dir, { recursive: true, force: true })
  })

  const ledger = () => readIosLedger(file, readFileSync(file))
  const tx = async (id: string) =>
    (await pg.query<Record<string, unknown>>('SELECT * FROM transactions WHERE id = $1', [id]))
      .rows[0]

  it('reads only the tables the server can hold', () => {
    expect(Object.keys(ledger()).sort()).toEqual(['accounts', 'categories', 'transactions'])
  })

  it('refuses a file that is not SQLite', () => {
    const bogus = path.join(dir, 'bogus.sqlite')
    writeFileSync(bogus, 'not a database')
    expect(() => readIosLedger(bogus, readFileSync(bogus))).toThrow(NotALedgerError)
  })

  it('previews without writing anything', async () => {
    const report = await importLedgerMutation(drizzle(pg) as never, ledger(), false)
    expect(report.applied).toBe(false)
    expect(report.tables.transactions).toMatchObject({
      inserted: 1,
      updated: 2,
      unchanged: 1,
      skipped: 1,
    })
    expect(await tx(TX_NEW)).toBeUndefined()
    expect((await tx(TX_EDITED))?.payee).toBe('Before')
  })

  it('adds what is missing and takes only the newer edits', async () => {
    const report = await importLedgerMutation(drizzle(pg) as never, ledger(), true)
    expect(report.applied).toBe(true)
    expect(report.tables.categories).toMatchObject({ inserted: 1 })

    expect((await tx(TX_NEW))?.payee).toBe('New coffee')
    expect((await tx(TX_OLD))?.payee).toBe('Server wins')

    const edited = await tx(TX_EDITED)
    expect(edited?.payee).toBe('After')
    expect(edited?.category_id).toBe(CAT)
    // `imported:<id>` is the phone's marker for an unpaired transfer leg.
    expect(edited?.transfer_pair_id).toBe(TX_EDITED)
    // Bank identity is never rewritten from the phone.
    expect(edited?.source).toBe('enable_banking')
    expect(edited?.external_id).toBe('ref-1')
  })

  it('carries a deletion that left updated_at untouched', async () => {
    await importLedgerMutation(drizzle(pg) as never, ledger(), true)
    expect((await tx(TX_GONE))?.deleted_at).not.toBeNull()
  })

  it('reports a row the server holds under another id instead of failing', async () => {
    const report = await importLedgerMutation(drizzle(pg) as never, ledger(), true)
    expect(report.tables.transactions.skipped).toBe(1)
    expect(report.tables.transactions.errors[0]).toMatch(/^88888888/)
  })

  it('keeps the server bank link and ignores labels only the phone uses', async () => {
    await importLedgerMutation(drizzle(pg) as never, ledger(), true)
    const account = (await pg.query<Record<string, unknown>>('SELECT * FROM accounts')).rows[0]
    expect(account.current_balance).toBe('250.50')
    expect(account.is_active).toBe(false)
    expect(account.bank_connection_id).toBe(CONN)
    expect(account.sync_provider).toBe('enable_banking')
  })

  it('is a no-op the second time', async () => {
    await importLedgerMutation(drizzle(pg) as never, ledger(), true)
    const again = await importLedgerMutation(drizzle(pg) as never, ledger(), true)
    for (const counts of Object.values(again.tables)) {
      expect(counts.inserted + counts.updated).toBe(0)
    }
  })
})

describe('toPgText', () => {
  it('reads SQLite cells as Postgres text', () => {
    expect(toPgText(1, 'bool')).toBe('true')
    expect(toPgText(0, 'bool')).toBe('false')
    expect(toPgText('2026-11-12 11:51:02', 'timestamptz')).toBe('2026-11-12T11:51:02.000Z')
    expect(toPgText('2026-11-30T00:00:00Z', 'date')).toBe('2026-11-30')
    expect(toPgText('ABCDEF01-2345-4678-89AB-CDEF01234567', 'uuid')).toBe(
      'abcdef01-2345-4678-89ab-cdef01234567',
    )
    expect(toPgText('', 'uuid')).toBeNull()
    expect(toPgText('', 'text')).toBe('')
    expect(toPgText(null, 'numeric')).toBeNull()
    expect(toPgText(-7.25, 'numeric')).toBe('-7.25')
  })

  it('refuses what it cannot convert', () => {
    expect(() => toPgText('soon', 'timestamptz')).toThrow()
    expect(() => toPgText('not-an-id', 'uuid')).toThrow()
  })
})

describe('parameters sent to the driver', () => {
  // postgres-js asks the server each parameter's type, then serialises it
  // itself: a bool gets `x === true ? 't' : 'f'`, so the text 'true' became
  // false and every flag of an import landed off. PGlite does not do this,
  // hence the look at the SQL rather than at a round trip.
  it('casts every value through text', async () => {
    const dialect = new PgDialect()
    const sent: string[] = []
    const fake = {
      execute: async (query: SQL) => {
        const { sql: text } = dialect.sqlToQuery(query)
        if (text.includes('information_schema')) {
          return [
            { table_name: 'accounts', column_name: 'id', udt_name: 'uuid' },
            { table_name: 'accounts', column_name: 'is_active', udt_name: 'bool' },
            { table_name: 'accounts', column_name: 'current_balance', udt_name: 'numeric' },
            { table_name: 'accounts', column_name: 'updated_at', udt_name: 'timestamptz' },
          ]
        }
        if (text.includes('pg_enum')) return []
        sent.push(text)
        return []
      },
      transaction: async (fn: (tx: unknown) => Promise<unknown>) => fn(fake),
    }
    await importLedgerMutation(
      fake as never,
      {
        accounts: [
          { id: ACC, is_active: 1, current_balance: 1.5, updated_at: '2026-01-01 00:00:00' },
        ],
      },
      true,
    )
    expect(sent).toHaveLength(1)
    const casts = [...sent[0].matchAll(/\$\d+::(\w+)/g)].map((m) => m[1])
    expect(casts.length).toBeGreaterThan(0)
    expect(casts.every((c) => c === 'text' || c === 'uuid')).toBe(true)
  })
})
