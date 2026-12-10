import { type SQL, sql } from 'drizzle-orm'
import type { PgDatabase, PgQueryResultHKT } from 'drizzle-orm/pg-core'

/*
 * Folding a ledger written by another Florin (the iPhone app's .sqlite
 * export) into this server.
 *
 * The phone was bootstrapped from this server, so both sides share row ids:
 * the same transaction is the same id here and there (the phone writes them
 * upper-case, Postgres lower-case). That makes the merge a matter of ids, not
 * of guessing:
 *
 *   - a row the server has never seen is inserted;
 *   - a row both have is overwritten only when the copy's `updated_at` is
 *     newer — the phone recategorised it, deleted it, renamed it;
 *   - anything else is left alone, so importing an older export is a no-op.
 *
 * Tables without `updated_at` only ever gain rows.
 */

export type LedgerRow = Record<string, unknown>
export type LedgerTables = Record<string, LedgerRow[]>

/** Parents before children: foreign keys are checked per row. */
export const IMPORT_TABLES = [
  'category_groups',
  'accounts',
  'categories',
  'recurring_rules',
  'transactions',
  'holdings',
  'monthly_budgets',
  'categorization_rules',
  'balance_snapshots',
  'payee_aliases',
] as const

/**
 * Never overwritten on an existing row. `source`/`external_id`/`legacy_id`
 * are the row's identity for bank dedup (and the phone labels rows it got
 * from the server `source = 'server'`, which means nothing here).
 * `bank_connection_id` points at a session of the *server's* banking app;
 * the phone's sessions belong to another Enable Banking app and are useless
 * here.
 */
const KEEP_ON_UPDATE = new Set([
  'id',
  'created_at',
  'source',
  'external_id',
  'legacy_id',
  'bank_connection_id',
])

/** References to tables the import does not carry: kept only if they resolve. */
const UNCARRIED_REFS: Record<string, string> = { bank_connection_id: 'bank_connections' }

export interface TableReport {
  inserted: number
  updated: number
  unchanged: number
  skipped: number
  errors: string[]
}

export interface LedgerImportReport {
  applied: boolean
  tables: Record<string, TableReport>
}

interface ColumnInfo {
  udt: string
}

type AnyPgDb = PgDatabase<PgQueryResultHKT, Record<string, unknown>>

const NUMERIC = new Set(['numeric', 'float4', 'float8', 'int2', 'int4', 'int8'])
const TIMESTAMP = new Set(['timestamptz', 'timestamp'])
const UUID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i

/**
 * Turn a SQLite cell into the text Postgres will cast to `udt`, or null.
 * Everything travels as text and is cast in SQL, so the driver never has to
 * guess a type.
 */
export function toPgText(value: unknown, udt: string): string | null {
  if (value === null || value === undefined) return null
  if (udt === 'text' || udt === 'varchar') return String(value)
  const raw = typeof value === 'string' ? value.trim() : value
  if (raw === '') return null
  if (udt === 'uuid') {
    // The phone marks an unpaired transfer leg `imported:<uuid>`.
    const found = UUID.exec(String(raw))
    if (!found) throw new Error(`not a uuid: ${String(raw)}`)
    return found[0].toLowerCase()
  }
  if (udt === 'bool') {
    if (typeof raw === 'number' || typeof raw === 'bigint')
      return raw !== 0 && raw !== 0n ? 'true' : 'false'
    return ['1', 'true', 't'].includes(String(raw).toLowerCase()) ? 'true' : 'false'
  }
  if (NUMERIC.has(udt)) {
    const n = Number(raw)
    if (!Number.isFinite(n)) throw new Error(`not a number: ${String(raw)}`)
    return String(n)
  }
  if (TIMESTAMP.has(udt)) return toIsoUtc(raw)
  if (udt === 'date') return toIsoUtc(raw).slice(0, 10)
  if (udt === 'jsonb' || udt === 'json') {
    const text = String(raw)
    try {
      JSON.parse(text)
      return text
    } catch {
      return JSON.stringify(text)
    }
  }
  return String(raw)
}

/** SQLite dates come as `2026-11-12 11:51:02`, `…T…Z` or `….000Z`, all UTC. */
function toIsoUtc(raw: unknown): string {
  let text = String(raw)
  if (/^\d{4}-\d{2}-\d{2} \d/.test(text)) text = text.replace(' ', 'T')
  if (/T\d{2}:\d{2}(:\d{2}(\.\d+)?)?$/.test(text)) text += 'Z'
  const d = new Date(text)
  if (Number.isNaN(d.getTime())) throw new Error(`not a date: ${String(raw)}`)
  return d.toISOString()
}

function rowsOf(result: unknown): LedgerRow[] {
  if (Array.isArray(result)) return result as LedgerRow[]
  return ((result as { rows?: LedgerRow[] }).rows ?? []) as LedgerRow[]
}

const ident = (name: string) => sql.raw(`"${name.replace(/"/g, '""')}"`)

class DryRun extends Error {}

/**
 * Merge `ledger` into the database. With `apply = false` the whole merge
 * runs and is rolled back, so the report is exactly what applying would do.
 */
export async function importLedgerMutation(
  db: AnyPgDb,
  ledger: LedgerTables,
  apply: boolean,
): Promise<LedgerImportReport> {
  const report: LedgerImportReport = { applied: false, tables: {} }
  try {
    await db.transaction(async (tx) => {
      const columns = await loadColumns(tx)
      const enums = await loadEnums(tx)
      for (const table of IMPORT_TABLES) {
        const rows = ledger[table]
        const target = columns.get(table)
        if (!rows || !target) continue
        report.tables[table] = await mergeTable(tx, table, rows, target, enums)
      }
      if (!apply) throw new DryRun()
    })
    report.applied = apply
  } catch (err) {
    if (!(err instanceof DryRun)) throw err
  }
  return report
}

async function loadColumns(tx: AnyPgDb): Promise<Map<string, Map<string, ColumnInfo>>> {
  const rows = rowsOf(
    await tx.execute(sql`
      SELECT table_name, column_name, udt_name
      FROM information_schema.columns
      WHERE table_schema = 'public'
    `),
  )
  const out = new Map<string, Map<string, ColumnInfo>>()
  for (const r of rows) {
    const table = String(r.table_name)
    if (!out.has(table)) out.set(table, new Map())
    out.get(table)?.set(String(r.column_name), { udt: String(r.udt_name) })
  }
  return out
}

async function loadEnums(tx: AnyPgDb): Promise<Map<string, Set<string>>> {
  const rows = rowsOf(
    await tx.execute(sql`
      SELECT t.typname, e.enumlabel
      FROM pg_enum e JOIN pg_type t ON t.oid = e.enumtypid
    `),
  )
  const out = new Map<string, Set<string>>()
  for (const r of rows) {
    const name = String(r.typname)
    if (!out.has(name)) out.set(name, new Set())
    out.get(name)?.add(String(r.enumlabel))
  }
  return out
}

async function mergeTable(
  tx: AnyPgDb,
  table: string,
  rows: LedgerRow[],
  target: Map<string, ColumnInfo>,
  enums: Map<string, Set<string>>,
): Promise<TableReport> {
  const report: TableReport = { inserted: 0, updated: 0, unchanged: 0, skipped: 0, errors: [] }
  const hasUpdatedAt = target.has('updated_at')

  for (const row of rows) {
    let statement: SQL
    try {
      statement = buildUpsert(table, row, target, enums, hasUpdatedAt)
    } catch (err) {
      skip(report, row, err)
      continue
    }
    try {
      // One savepoint per row: a row the server refuses (a unique key it
      // already holds under another id) is reported, not fatal.
      const result = await tx.transaction(async (sp) => rowsOf(await sp.execute(statement)))
      const first = result[0]
      if (!first) report.unchanged++
      else if (first.inserted === true || first.inserted === 't') report.inserted++
      else report.updated++
    } catch (err) {
      skip(report, row, err)
    }
  }
  return report
}

function skip(report: TableReport, row: LedgerRow, err: unknown) {
  report.skipped++
  if (report.errors.length < 10) {
    const message =
      err instanceof Error
        ? err.cause instanceof Error
          ? err.cause.message
          : err.message
        : String(err)
    report.errors.push(`${String(row.id ?? '?').toLowerCase()}: ${message}`)
  }
}

function buildUpsert(
  table: string,
  row: LedgerRow,
  target: Map<string, ColumnInfo>,
  enums: Map<string, Set<string>>,
  hasUpdatedAt: boolean,
): SQL {
  const id = toPgText(row.id, 'uuid')
  if (!id) throw new Error('row has no id')
  const names: string[] = []
  const values: SQL[] = []
  for (const [name, value] of Object.entries(row)) {
    const column = target.get(name)
    if (!column) continue
    const text = toPgText(value, column.udt)
    names.push(name)
    // A label only the phone uses (`source = 'server'`) says nothing here:
    // keep whatever the server already has. Leaving the column out is not
    // enough — the INSERT half of the upsert is checked for NOT NULL before
    // the conflict is.
    const labels = enums.get(column.udt)
    if (labels && text !== null && !labels.has(text)) {
      values.push(sql`(SELECT ${ident(name)} FROM ${ident(table)} WHERE id = ${id}::uuid)`)
      continue
    }
    // `::text` first: cast straight to the column type and postgres-js
    // learns the parameter is (say) a bool, then serialises it with its own
    // `x === true ? 't' : 'f'` — the string 'true' lands as false.
    const cast = sql`${text}::text::${ident(column.udt)}`
    const parent = UNCARRIED_REFS[name]
    values.push(parent ? sql`(SELECT id FROM ${ident(parent)} WHERE id = ${cast})` : cast)
  }

  const columnList = sql.join(names.map(ident), sql`, `)
  const insert = sql`INSERT INTO ${ident(table)} (${columnList}) VALUES (${sql.join(values, sql`, `)})`
  const updatable = names.filter((n) => !KEEP_ON_UPDATE.has(n))
  if (!hasUpdatedAt || !names.includes('updated_at') || updatable.length === 0) {
    return sql`${insert} ON CONFLICT (id) DO NOTHING RETURNING true AS inserted`
  }
  const set = sql.join(
    updatable.map((n) => sql`${ident(n)} = EXCLUDED.${ident(n)}`),
    sql`, `,
  )
  // The phone deletes a row by stamping `deleted_at` without touching
  // `updated_at`: a deletion is an edit too, so each side counts its latest
  // of the two (GREATEST skips NULLs).
  const t = ident(table)
  const latest = (side: SQL) =>
    target.has('deleted_at') && names.includes('deleted_at')
      ? sql`GREATEST(${side}.updated_at, ${side}.deleted_at)`
      : sql`${side}.updated_at`
  return sql`${insert}
    ON CONFLICT (id) DO UPDATE SET ${set}
    WHERE ${t}.updated_at IS NULL OR ${latest(t)} < ${latest(sql.raw('EXCLUDED'))}
    RETURNING (xmax = 0) AS inserted`
}
