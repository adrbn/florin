import { DatabaseSync } from 'node:sqlite'
import { IMPORT_TABLES, type LedgerTables } from '@florin/db-pg'

const SQLITE_MAGIC = 'SQLite format 3\u0000'

export class NotALedgerError extends Error {
  constructor() {
    super('This file is not a Florin iPhone export (.sqlite).')
  }
}

/**
 * Read the tables the server can hold out of an iPhone export.
 *
 * The export is a plain SQLite file (VACUUM INTO, no WAL), so it opens
 * read-only. Tables the phone keeps for itself (receipts, wallet journal,
 * merchant pins…) have no home in Postgres and are not read.
 */
export function readIosLedger(path: string, header: Uint8Array): LedgerTables {
  const magic = new TextDecoder().decode(header.subarray(0, SQLITE_MAGIC.length))
  if (magic !== SQLITE_MAGIC) throw new NotALedgerError()

  const db = new DatabaseSync(path, { readOnly: true })
  try {
    const present = new Set(
      db
        .prepare("SELECT name FROM sqlite_master WHERE type = 'table'")
        .all()
        .map((r) => String(r.name)),
    )
    if (!present.has('transactions') || !present.has('accounts')) throw new NotALedgerError()

    const out: LedgerTables = {}
    for (const table of IMPORT_TABLES) {
      if (!present.has(table)) continue
      out[table] = db.prepare(`SELECT * FROM "${table}"`).all() as LedgerTables[string]
    }
    return out
  } finally {
    db.close()
  }
}
