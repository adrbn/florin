'use server'

import { randomUUID } from 'node:crypto'
import { rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { importLedgerMutation, type LedgerImportReport } from '@florin/db-pg'
import { revalidatePath } from 'next/cache'
import { db } from '@/db/client'
import { auth } from '@/server/auth'
import { NotALedgerError, readIosLedger } from '@/server/import/read-ios-ledger'

const MAX_BYTES = 50 * 1024 * 1024

export type ImportLedgerResult =
  | { success: true; report: LedgerImportReport }
  | { success: false; error: string }

/**
 * Merge an iPhone export into this server. `mode=preview` runs the whole
 * merge inside a transaction and rolls it back, so the counts shown before
 * confirming are exactly what `mode=apply` will write.
 */
export async function importIosLedger(formData: FormData): Promise<ImportLedgerResult> {
  const session = await auth()
  if (!session?.user) return { success: false, error: 'Not signed in.' }

  const file = formData.get('file')
  const apply = formData.get('mode') === 'apply'
  if (!(file instanceof File) || file.size === 0) {
    return { success: false, error: 'No file received.' }
  }
  if (file.size > MAX_BYTES) return { success: false, error: 'File is larger than 50 MB.' }

  const bytes = new Uint8Array(await file.arrayBuffer())
  const scratch = path.join(tmpdir(), `florin-import-${randomUUID()}.sqlite`)
  try {
    await writeFile(scratch, bytes)
    const ledger = readIosLedger(scratch, bytes)
    const report = await importLedgerMutation(db, ledger, apply)
    if (apply) revalidatePath('/', 'layout')
    return { success: true, report }
  } catch (err) {
    if (err instanceof NotALedgerError) return { success: false, error: err.message }
    console.error('importIosLedger failed', err)
    return { success: false, error: err instanceof Error ? err.message : 'Import failed.' }
  } finally {
    await rm(scratch, { force: true })
  }
}
