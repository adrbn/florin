'use client'

import { useRef, useState, useTransition } from 'react'
import { useT } from '../../i18n/context'
import { Button } from '../ui/button'

interface TableCounts {
  inserted: number
  updated: number
  unchanged: number
  skipped: number
  errors: string[]
}

export type ImportLedgerOutcome =
  | { success: true; report: { applied: boolean; tables: Record<string, TableCounts> } }
  | { success: false; error: string }

interface ImportLedgerButtonProps {
  onImport: (formData: FormData) => Promise<ImportLedgerOutcome>
}

/**
 * Merge an iPhone export (.sqlite) into this server. Picking the file runs a
 * dry run first — the server performs the whole merge and rolls it back — so
 * what is shown before confirming is exactly what will be written.
 */
export function ImportLedgerButton({ onImport }: ImportLedgerButtonProps) {
  const t = useT()
  const input = useRef<HTMLInputElement>(null)
  const [file, setFile] = useState<File | null>(null)
  const [outcome, setOutcome] = useState<ImportLedgerOutcome | null>(null)
  const [pending, startTransition] = useTransition()

  const run = (picked: File, mode: 'preview' | 'apply') => {
    const form = new FormData()
    form.set('file', picked)
    form.set('mode', mode)
    startTransition(async () => {
      try {
        setOutcome(await onImport(form))
      } catch (err: unknown) {
        const error =
          err instanceof Error ? err.message : t('settings.importFailed', 'Import failed')
        setOutcome({ success: false, error })
      }
    })
  }

  const onPick = (event: React.ChangeEvent<HTMLInputElement>) => {
    const picked = event.target.files?.[0] ?? null
    event.target.value = ''
    setFile(picked)
    setOutcome(null)
    if (picked) run(picked, 'preview')
  }

  const report = outcome?.success ? outcome.report : null
  const changes = report
    ? Object.entries(report.tables).filter(([, c]) => c.inserted + c.updated + c.skipped > 0)
    : []

  return (
    <div className="space-y-2">
      <input
        ref={input}
        type="file"
        accept=".sqlite,application/x-sqlite3,application/vnd.sqlite3"
        className="hidden"
        onChange={onPick}
      />
      <Button onClick={() => input.current?.click()} disabled={pending} variant="outline" size="sm">
        {pending && !report
          ? t('settings.importReading', 'Reading…')
          : t('settings.importButton', 'Import an iPhone export (.sqlite)')}
      </Button>

      {outcome && !outcome.success && <p className="text-xs text-destructive">{outcome.error}</p>}

      {report && (
        <div className="space-y-1.5 rounded-md border border-border/60 p-2 text-xs">
          <p className="font-medium text-foreground">
            {report.applied
              ? t('settings.importDone', 'Imported.')
              : t('settings.importPreview', 'What the import will do:')}
          </p>
          {changes.length === 0 ? (
            <p className="text-muted-foreground">
              {t('settings.importNothing', 'Nothing new — this server is already up to date.')}
            </p>
          ) : (
            <ul className="space-y-0.5 font-mono text-muted-foreground">
              {changes.map(([table, c]) => (
                <li key={table}>
                  {table}: +{c.inserted} · ~{c.updated}
                  {c.skipped > 0 && (
                    <span className="text-destructive">
                      {' '}
                      · {t('settings.importSkipped', 'skipped')} {c.skipped}
                    </span>
                  )}
                </li>
              ))}
            </ul>
          )}
          {changes.some(([, c]) => c.errors.length > 0) && (
            <details className="text-muted-foreground">
              <summary>{t('settings.importErrors', 'Why rows were skipped')}</summary>
              <ul className="mt-1 space-y-0.5 break-all font-mono text-[10px]">
                {changes.flatMap(([table, c]) =>
                  c.errors.map((e) => <li key={`${table}-${e}`}>{`${table} ${e}`}</li>),
                )}
              </ul>
            </details>
          )}
          {!report.applied && file && changes.length > 0 && (
            <Button onClick={() => run(file, 'apply')} disabled={pending} size="sm">
              {pending
                ? t('settings.importApplying', 'Importing…')
                : t('settings.importConfirm', 'Import')}
            </Button>
          )}
          <p className="text-[11px] text-muted-foreground">
            {t(
              'settings.importLegend',
              '+ new rows · ~ rows changed on the phone since. Bank links and anything edited here more recently are kept.',
            )}
          </p>
        </div>
      )}
    </div>
  )
}
