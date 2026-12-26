import Foundation
import OSLog

/// Pulling accounts and transactions from the bank into the device's ledger.
///
/// A port of `syncConnection()`: for each live connection, walk the session's
/// account UIDs, upsert the account, take its balance, then page through its
/// transactions. Idempotent by `(source, external_id)`, so running it twice
/// changes nothing — which matters more here than on a server, because a phone
/// will run it on every reopen.
enum BankingSync {
    private static let log = Logger(subsystem: "com.adrbn.florin", category: "banking-sync")

    struct Result {
        var accounts = 0
        var inserted = 0
        var skipped = 0
        var failures: [String] = []
    }

    @discardableResult
    /// - Parameter pending: also ask for transactions the bank has received
    ///   but not yet booked. One extra call per account, so it is left to the
    ///   caller: worth it when someone is watching and waiting for a payment,
    ///   not worth it for a scheduled pull in the middle of the night.
    /// - Parameter trigger: who asked — `manual`, `scheduler` or `initial`.
    ///   Recorded so a sync that found nothing can be told apart from one that
    ///   never ran.
    static func run(
        store: LocalStore,
        config: EnableBanking.Config,
        pending: Bool = true,
        trigger: String = "manual"
    ) async throws -> Result {
        var result = Result()

        /*
         * Pas de banque pendant la démonstration.
         *
         * Le mode démonstration ouvre un autre fichier : une synchro qui
         * tournerait là écrirait de vraies opérations dans un grand livre
         * inventé — et elles n'arriveraient donc jamais dans le vrai. C'est
         * la seule porte par laquelle de l'argent réel entre, donc c'est ici
         * qu'on la ferme, et non dans chaque bouton qui l'appelle.
         */
        guard !LocalDemo.showcase else { return result }

        let connections = try store.database.query(
            """
            SELECT id, session_id, aspsp_name, sync_start_date
            FROM bank_connections WHERE status = 'active'
            """
        )

        for connection in connections {
            guard let connectionId = connection.string("id"),
                  let sessionId = connection.string("session_id")
            else { continue }

            /*
             * The run is opened before the first network call.
             *
             * The two tables this writes have been in the schema since the
             * start and nothing on the phone ever filled them, which is why
             * "the bank shows it and Florin does not" could only ever be
             * answered by reasoning. A row per run, a row per account, and the
             * question becomes a query.
             *
             * Opened up-front rather than written at the end, so a sync that
             * dies — a crash, a killed background task, a bank that never
             * answers — leaves evidence that it was tried at all.
             */
            let runId = UUID().uuidString
            let startedAt = Date()
            try? store.database.run(
                """
                INSERT INTO bank_sync_runs
                    (id, connection_id, trigger, started_at, status)
                VALUES (?, ?, ?, ?, 'running')
                """,
                [
                    .text(runId), .text(connectionId), .text(trigger),
                    .text(Timestamp.now()),
                ]
            )
            var accountsOk = 0
            var accountsTotal = 0

            do {
                let session = try await EnableBanking.session(config, id: sessionId)
                let uids = session.accounts ?? []
                accountsTotal = uids.count
                if uids.isEmpty {
                    /*
                     * Zero accounts is a real answer, not a failure.
                     *
                     * Some institutions expose consent but no account data over
                     * PSD2 — PayPal is the known one. Recording it as an error
                     * would have the user re-authorising forever; recording the
                     * count lets the UI say what actually happened.
                     */
                    result.failures.append(
                        Strings.device(
                            "v2.connect.noAccountsForBank",
                            "{bank} : 0 compte exposé",
                            ["bank": connection.string("aspsp_name") ?? "?"]
                        )
                    )
                }

                for uid in uids {
                    /*
                     * One account failing is not the sync failing.
                     *
                     * A bank that answers for the current account and refuses
                     * for the savings one used to abort the whole run at the
                     * first refusal, so the accounts after it in the list were
                     * never even tried. Each is recorded on its own row and the
                     * run carries on.
                     */
                    let line = UUID().uuidString
                    do {
                        let accountId = try await upsertAccount(
                            store: store, config: config, uid: uid, connectionId: connectionId
                        )
                        result.accounts += 1
                        let counts = try await importTransactions(
                            store: store, config: config, uid: uid, accountId: accountId,
                            since: connection.string("sync_start_date"), pending: pending
                        )
                        result.inserted += counts.inserted
                        result.skipped += counts.skipped
                        accountsOk += 1
                        try? store.database.run(
                            """
                            INSERT INTO bank_sync_account_results
                                (id, run_id, account_uid, account_id, balance_fetched,
                                 tx_fetched, tx_inserted)
                            VALUES (?, ?, ?, ?, 1, ?, ?)
                            """,
                            [
                                .text(line), .text(runId), .text(uid), .text(accountId),
                                .integer(Int64(counts.inserted + counts.skipped)),
                                .integer(Int64(counts.inserted)),
                            ]
                        )
                    } catch {
                        /*
                         * Le message, pas l'identifiant du compte.
                         *
                         * La ligne commençait par les 36 caractères de l'uid,
                         * qui tenaient à eux seuls toute la largeur : le
                         * journal affichait un identifiant tronqué là où la
                         * seule chose à lire est « la banque a refusé ». Et
                         * l'uid est déjà sur sa propre ligne juste en dessous,
                         * dans `bank_sync_account_results`, que l'écran
                         * déplie.
                         */
                        result.failures.append(error.localizedDescription)
                        try? store.database.run(
                            """
                            INSERT INTO bank_sync_account_results
                                (id, run_id, account_uid, balance_fetched, tx_error)
                            VALUES (?, ?, ?, 0, ?)
                            """,
                            [
                                .text(line), .text(runId), .text(uid),
                                .text(error.localizedDescription),
                            ]
                        )
                    }
                }

                /*
                 * Name what just arrived, from what is already here.
                 *
                 * Bank rows land uncategorised, which makes the review queue a
                 * list of raw labels — and leaves an upcoming debit saying
                 * nothing about what it is, when seeing that before it lands is
                 * most of the reason to look at it. The ledger already knows:
                 * this payee has been filed the same way for months.
                 */
                let dropped = try Self.collapseSettledDuplicates(store: store)
                if dropped > 0 {
                    log.notice("dropped \(dropped, privacy: .public) settled duplicates")
                }
                // A payment recorded at the till gives way to the bank's row.
                let settledWallet = try LocalWallet.settle(store: store)
                if settledWallet > 0 {
                    log.notice("settled \(settledWallet, privacy: .public) wallet payments")
                }

                // Avant le classeur, pas après : une ligne qu'on remet dans la
                // file est justement une ligne qu'il sait nommer.
                let rescued = try Self.enqueueAnnouncedArrivals(store: store)
                if rescued > 0 {
                    log.notice("re-queued \(rescued, privacy: .public) announced arrivals")
                }

                let named = try LocalCategoriser.backfill(store: store)
                if named > 0 { log.notice("categorised \(named, privacy: .public) rows") }

                // Après le classeur : un remboursement de marchand n'a pas de
                // mots à reconnaître, il a un montant — voir
                // `LocalReimbursements.propose`.
                let refunds = try LocalReimbursements.propose(store: store)
                if refunds > 0 { log.notice("linked \(refunds, privacy: .public) refunds") }

                /*
                 * A repayment that just arrived pays the loan now, not at the
                 * next launch. The month's instalment is the one transaction
                 * whose effect someone actively looks for after a sync.
                 */
                let repaid = try LocalLedger.reconcileLoanMirrors(store: store)
                if repaid > 0 {
                    log.notice("loan repayments recorded: \(repaid, privacy: .public)")
                }

                try store.database.run(
                    """
                    UPDATE bank_connections
                    SET last_synced_at = ?, last_sync_error = NULL,
                        updated_at = datetime('now')
                    WHERE id = ?
                    """,
                    [.text(Timestamp.now()), .text(connectionId)]
                )
            } catch {
                // Kept on the row rather than only raised: the next screen the
                // user opens should be able to say why a bank is stale.
                try? store.database.run(
                    """
                    UPDATE bank_connections
                    SET last_sync_error = ?, updated_at = datetime('now') WHERE id = ?
                    """,
                    [.text(error.localizedDescription), .text(connectionId)]
                )
                result.failures.append(error.localizedDescription)
                log.error("sync failed: \(error.localizedDescription, privacy: .public)")
            }

            /*
             * Close the run, whichever way it went.
             *
             * `partial` is the state worth having a word for: the sync reached
             * the bank and came back with some accounts and not others, which
             * looks like success from the outside and is the shape almost every
             * real complaint takes.
             */
            let status: String
            if accountsTotal == 0 {
                status = result.failures.isEmpty ? "ok" : "error"
            } else if accountsOk == accountsTotal {
                status = "ok"
            } else if accountsOk > 0 {
                status = "partial"
            } else {
                status = "error"
            }
            try? store.database.run(
                """
                UPDATE bank_sync_runs
                SET finished_at = ?, status = ?, accounts_total = ?, accounts_ok = ?,
                    tx_inserted = ?, error_summary = ?, duration_ms = ?
                WHERE id = ?
                """,
                [
                    .text(Timestamp.now()), .text(status),
                    .integer(Int64(accountsTotal)), .integer(Int64(accountsOk)),
                    .integer(Int64(result.inserted)),
                    // Dédoublonné : deux comptes que la même panne a refusés
                    // disaient deux fois la même phrase, l'uid n'étant plus là
                    // pour les distinguer — et ne distinguant rien d'utile.
                    result.failures.isEmpty
                        ? .null
                        : .text(
                            result.failures
                                .reduce(into: [String]()) {
                                    if !$0.contains($1) { $0.append($1) }
                                }
                                .joined(separator: " · ")
                        ),
                    .integer(Int64(Date().timeIntervalSince(startedAt) * 1000)),
                    .text(runId),
                ]
            )
        }
        return result
    }

    // MARK: - Accounts

    private static func upsertAccount(
        store: LocalStore,
        config: EnableBanking.Config,
        uid: String,
        connectionId: String
    ) async throws -> String {
        let details = try await EnableBanking.accountDetails(config, uid: uid)
        let balance = try await EnableBanking.balances(config, uid: uid).preferred ?? 0

        /*
         * The uid first, then the IBAN.
         *
         * Enable Banking's account uid is scoped to the session that produced
         * it: reconnecting the same bank hands back a different one for the
         * same real account. Matching on the uid alone therefore finds nothing
         * after a reconnection and the sync inserts a second account for money
         * that is already tracked — a balance counted twice, and a duplicate
         * that comes back on every sync after someone deletes it, because
         * deleting the row removes the only thing the lookup matched on.
         *
         * The IBAN is the account, whoever is asking and whenever. It is
         * written on every sync below, so an account synced once can always be
         * recognised again; one synced before this existed adopts its IBAN the
         * first time it is matched by uid.
         */
        let iban = details.accountId?.iban
        var existing = try store.database.scalar(
            "SELECT id FROM accounts WHERE sync_external_id = ?", [.text(uid)]
        )?.string

        if existing == nil, let iban, !iban.isEmpty {
            existing = try store.database.scalar(
                "SELECT id FROM accounts WHERE iban = ? AND is_archived = 0",
                [.text(iban)]
            )?.string
        }

        if let existing {
            /*
             * The bank owns the balance, the user owns the name.
             *
             * Overwriting the name on every sync would undo a rename the moment
             * it was made — banks return things like "COMPTE CHEQUE 12345"
             * that nobody wants on their dashboard.
             */
            try store.database.run(
                """
                UPDATE accounts
                SET current_balance = ?, last_synced_at = datetime('now'),
                    updated_at = datetime('now'),
                    iban = COALESCE(?, iban),
                    sync_provider = 'enable_banking',
                    sync_external_id = ?,
                    bank_connection_id = ?
                WHERE id = ?
                """,
                [
                    .real(balance),
                    iban.map { SQLiteValue.text($0) } ?? .null,
                    .text(uid), .text(connectionId), .text(existing),
                ]
            )
            return existing
        }

        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO accounts
                (id, name, kind, currency, current_balance, opening_balance,
                 sync_provider, sync_external_id, bank_connection_id,
                 last_synced_at, iban)
            VALUES (?, ?, ?, ?, ?, 0, 'enable_banking', ?, ?, datetime('now'), ?)
            """,
            [
                .text(id), .text(details.displayName), .text(kind(for: details)),
                .text(details.currency ?? "EUR"), .real(balance),
                .text(uid), .text(connectionId),
                iban.map { SQLiteValue.text($0) } ?? .null,
            ]
        )
        return id
    }

    /// Enable Banking's `cash_account_type` follows ISO 20022: CACC is a
    /// current account, SVGS a savings one. Anything else is treated as
    /// current, which is the safer default — a savings account shown as
    /// current is a cosmetic error, the reverse hides money from the budget.
    private static func kind(for details: AccountDetails) -> String {
        switch details.cashAccountType {
        case "SVGS": "savings"
        default: "checking"
        }
    }

    // MARK: - Transactions

    private static func importTransactions(
        store: LocalStore,
        config: EnableBanking.Config,
        uid: String,
        accountId: String,
        since: String?,
        pending: Bool
    ) async throws -> (inserted: Int, skipped: Int) {
        let calendar = Calendar(identifier: .gregorian)
        /*
         * Ninety days back, not "since we connected".
         *
         * `sync_start_date` defaults to the moment the connection was made, so
         * using it as the window meant the very first sync asked the bank for
         * today only — three transactions on an account with years of history.
         * The first pull takes everything the consent allows; later ones can
         * narrow, but never past the earliest row already held, or a gap opens
         * that nothing will ever fill.
         */
        _ = since
        let to = LocalQueries.dayFormatter.string(from: Date())

        var inserted = 0
        var skipped = 0
        /// Local rows already claimed in this run, so two bank rows cannot
        /// collapse onto one and quietly lose a transaction.
        var adopted: Set<String> = []
        /// Combien de fois un même libellé, un même jour, un même montant a
        /// déjà été vu dans ce relevé : c'est ce qui distingue deux achats
        /// identiques quand la banque ne les numérote pas.
        var repeats: [String: Int] = [:]
        var continuationKey: String?

        /*
         * Ask for everything, settle for what the bank gives.
         *
         * Ninety days was a guess dressed up as a limit. What a bank actually
         * exposes under one consent varies — some go back two years, some
         * refuse a window wider than a year outright, with an error rather
         * than a truncated answer. So the widest window is tried first and
         * narrowed only when it is refused: the ceiling ends up being the
         * bank's, which is the only real one, instead of ours.
         */
        /*
         * An account that already has history only needs what came after it.
         *
         * A ledger seeded from a server and then attached to a bank held both
         * copies of the same months: the server's rows and the bank's, keyed
         * differently, so nothing recognised them as the same money. Net worth
         * over thirty days read 4497 where it should read 1065 — roughly one
         * salary counted twice — and the curve grew spikes where a duplicated
         * credit landed.
         *
         * So the window starts at the newest row this account already holds,
         * minus a few days: banks book late, and re-reading a handful of
         * settled days is free because the external id makes it idempotent.
         * An account with nothing still gets everything.
         */
        /*
         * Ce que la banque a déjà donné — et rien d'autre.
         *
         * La question posée ici est « jusqu'où suis-je à jour côté banque »,
         * et seule une ligne venue de la banque y répond. Un versement noté à
         * la main, un abonnement prévu en janvier prochain : ces lignes-là
         * sont plus récentes que tout et ne disent rien. En les comptant, la
         * fenêtre partait d'un jour à venir, l'écart devenait négatif, et le
         * plancher la refermait sur trois jours — définitivement. Un
         * téléphone resté une semaine sans synchro perdait la semaine.
         *
         * Le plancher est un mois : relire un mois déjà écrit ne coûte rien
         * puisque la clé le reconnaît, et c'est ce qui rattrape les trous.
         */
        let existing = try store.database.scalar(
            """
            SELECT max(occurred_at) FROM transactions
            WHERE account_id = ? AND deleted_at IS NULL
              AND source = 'enable_banking'
            """,
            [.text(accountId)]
        )?.string

        var windows = [730, 365, 90]
        if let existing, existing.count >= 10,
           let newest = LocalQueries.dayFormatter.date(from: String(existing.prefix(10))) {
            let days = calendar.dateComponents([.day], from: newest, to: Date()).day ?? 0
            windows = [max(days + 3, 30)]
            log.notice("account already holds history to \(existing.prefix(10), privacy: .public)")
        }
        var from = ""
        var firstPage: TransactionsResponse?
        var lastFailure: Error?

        while !windows.isEmpty {
            let days = windows.removeFirst()
            let start = calendar.date(byAdding: .day, value: -days, to: Date()) ?? Date()
            from = LocalQueries.dayFormatter.string(from: start)
            do {
                firstPage = try await EnableBanking.transactions(
                    config, uid: uid, from: from, to: to
                )
                log.notice("history window accepted: \(days) days")
                break
            } catch {
                lastFailure = error
                log.notice("history window refused at \(days) days, narrowing")
            }
        }
        guard var page = firstPage else {
            throw lastFailure ?? EnableBanking.Failure.malformed
        }

        while true {
            for transaction in page.transactions {
                if try insert(
                    transaction, store: store, accountId: accountId,
                    uid: uid, adopted: &adopted, repeats: &repeats
                ) {
                    inserted += 1
                } else {
                    skipped += 1
                }
            }
            continuationKey = page.continuationKey
            guard let key = continuationKey else { break }
            page = try await EnableBanking.transactions(
                config, uid: uid, from: from, to: to, continuationKey: key
            )
        }

        /*
         * What has arrived but is not yet written down.
         *
         * A balance is live and a statement is not: an instant transfer credits
         * the account the second it lands, while the line describing it appears
         * only once the bank books it — that evening, or the next working day.
         * Until then the money is visible as a total and invisible as an event,
         * which reads exactly like a bug.
         *
         * Asking for it explicitly is the only way to see it early, because the
         * API returns booked entries unless told otherwise. Best effort in both
         * directions: plenty of banks publish nothing here, and a bank that
         * refuses the question must not fail a sync that has already succeeded.
         */
        if pending {
            do {
                let waiting = try await EnableBanking.transactions(
                    config, uid: uid, from: from, to: to, status: "PDNG"
                )
                var waitingRepeats: [String: Int] = [:]
                for transaction in waiting.transactions {
                    if try insert(
                        transaction, store: store, accountId: accountId,
                        uid: uid, adopted: &adopted, repeats: &waitingRepeats
                    ) {
                        inserted += 1
                    } else {
                        skipped += 1
                    }
                }
                log.notice("pending: \(waiting.transactions.count, privacy: .public) offered")
            } catch {
                log.notice("bank does not publish pending transactions")
            }
        }

        try recomputeBalanceFromOpening(store: store, accountId: accountId)
        return (inserted, skipped)
    }

    static func insert(
        _ transaction: BankTransaction,
        store: LocalStore,
        accountId: String,
        uid: String,
        adopted: inout Set<String>,
        repeats: inout [String: Int]
    ) throws -> Bool {
        guard let day = transaction.date else { return false }
        /*
         * A day is not a timestamp, and every screen here reads timestamps.
         *
         * Enable Banking books transactions on a date — "2026-08-26" — while
         * the rest of this app parses `occurred_at` as ISO-8601 with a time.
         * Stored raw, every imported row fell back to distantPast and printed
         * "1 janv. 1" under a real amount. Midnight UTC is the honest reading
         * of a booking date: the bank did not tell us the hour.
         */
        var date = day.count == 10 ? "\(day)T00:00:00Z" : day

        /*
         * Prefer the date the bank wrote in the label over the one it booked.
         *
         * The server already does this, which is exactly why the two sides
         * disagreed: it had the purchase on the 25th and the bank returned the
         * 26th. Reading the same date here makes the two agree at the source,
         * instead of widening the matching window until two genuinely
         * different purchases of the same amount start merging into one.
         */
        let label = ([transaction.counterparty]
            + (transaction.remittanceInformation ?? [])).joined(separator: " ")
        if let booked = LocalQueries.dayFormatter.date(from: String(date.prefix(10))),
           let real = TrueDate.extract(from: label, bookedAt: booked) {
            date = LocalQueries.dayFormatter.string(from: real) + "T00:00:00Z"
        }

        /*
         * The external id has to include the account.
         *
         * Some banks — La Banque Postale among them — number entries by their
         * position in the statement rather than by anything stable, so the same
         * reference can mean different rows on different accounts. Scoping the
         * key to the account is what stops one bank's counter colliding with
         * another's.
         */
        let stable = transaction.transactionId
            ?? transaction.entryReference.flatMap {
                BankTransaction.isPositional($0) ? nil : $0
            }
        /*
         * Deux fois le même café, le même jour : deux lignes, pas une.
         *
         * Faute d'identifiant stable, la clé est le contenu — le jour, le
         * montant, le libellé. Deux achats réellement distincts mais
         * identiques la produisent à l'identique, et le second était rejeté
         * comme un doublon : l'argent sortait du compte sans jamais entrer
         * dans le grand livre, et le paiement noté sur le téléphone restait
         * en prévision pour toujours, à attendre une ligne jetée.
         *
         * Alors on compte. Le deuxième exemplaire d'un même contenu dans un
         * même relevé prend un rang, le troisième un autre. Le premier garde
         * sa clé nue, pour que tout ce qui est déjà écrit le reste. La
         * banque rend le relevé entier à chaque fois, donc le rang retombe
         * toujours au même endroit et une synchro rejouée n'ajoute rien.
         */
        var reference = stable
            ?? "\(date):\(transaction.signedAmount):\(transaction.counterparty)"
        if stable == nil {
            let rank = (repeats[reference] ?? 0) + 1
            repeats[reference] = rank
            if rank > 1 { reference += "#\(rank)" }
        }
        let externalId = "\(uid):\(reference)"

        let already = try store.database.scalar(
            "SELECT id FROM transactions WHERE source = 'enable_banking' AND external_id = ?",
            [.text(externalId)]
        )?.string
        guard already == nil else { return false }

        /*
         * Une ligne effacée le reste, quelle que soit la session qui la rend.
         *
         * L'uid change d'une connexion à l'autre pour un même compte, et
         * plusieurs peuvent être actives à la fois. Une ligne fusionnée ou
         * supprimée sous l'une revenait donc sous l'autre comme une inconnue :
         * quatre virements comptés deux fois. Les lignes vivantes, elles,
         * passent par l'adoption plus bas, qui les met aussi à jour.
         */
        let buried = try store.database.scalar(
            """
            SELECT id FROM transactions
            WHERE source = 'enable_banking' AND account_id = ?
              AND deleted_at IS NOT NULL
              AND substr(external_id, instr(external_id, ':') + 1) = ?
            """,
            [.text(accountId), .text(reference)]
        )?.string
        guard buried == nil else { return false }

        /*
         * The same row may already be here under someone else's name.
         *
         * The window deliberately re-reads a few settled days, on the grounds
         * that the external id makes re-insertion harmless. It does — for rows
         * this bank put here. A ledger seeded from a server holds those same
         * days keyed as "server:<id>", which no bank id will ever match, so
         * every sync re-inserted the overlap as new: yesterday's purchases
         * came back marked "à vérifier" days after they had been reviewed.
         *
         * Same account, same day, same amount is a match worth trusting inside
         * a window this small. The existing row is adopted — it keeps its
         * category and its reviewed state, and gains the bank id so the next
         * sync recognises it directly.
         */
        /*
         * Within a few days, not on the same day.
         *
         * The two sides date the same purchase differently: a server that
         * recorded the value date has "Casa E CO −26,68" on the 25th while the
         * bank, returning the booking date, has it on the 26th. Requiring an
         * exact day meant every such row was re-inserted as new and came back
         * unreviewed — twenty of them, on a server that had none left to
         * review.
         *
         * One day of tolerance, now that both sides read the date out of the
         * label the same way. Three was needed while they disagreed, and it
         * was too wide for someone who buys the same coffee at the same price
         * on consecutive days — those would have merged into one.
         */
        let bookedDay = String(date.prefix(10))
        /*
         * Amount and date narrow it down; the name decides.
         *
         * Two transfers of the same amount a day apart would otherwise be
         * indistinguishable — and a row whose label carries no date still
         * needs that day of tolerance. So candidates are gathered and then
         * judged: an exact date is trusted on its own, a neighbouring day only
         * when the names agree. The bank sends a counterparty ("Jean
         * Dupont") while the ledger holds the whole label ("VIREMENT INSTANTANE
         * DE Jean Dupont"), so one containing the other is the test.
         *
         * `adopted` stops two bank rows landing on the same local one, which
         * would silently drop a real transaction.
         */
        /*
         * A provisional row can be replaced, whoever wrote it.
         *
         * The search used to skip anything the bank had already written, on
         * the reasoning that a bank row is authoritative and should not be
         * overwritten. True of a settled one — and wrong about the case this
         * exists for: a bank announces a transfer under one reference while it
         * is pending and books it under another, so the settled version came
         * back as a second row and the salary appeared twice, once in "en
         * prévision" under its IBAN and once as itself. Anything still pending
         * or still dated ahead is provisional by definition and is exactly
         * what the arriving row supersedes.
         */
        let needle = LocalLedger.normalize(transaction.counterparty)
        let candidates = try store.database.query(
            """
            SELECT id, normalized_payee, bank_payee, source,
                   abs(julianday(substr(occurred_at, 1, 10)) - julianday(?)) AS drift
            FROM transactions
            WHERE account_id = ? AND deleted_at IS NULL
              AND abs(julianday(substr(occurred_at, 1, 10)) - julianday(?)) <= 1
              /*
               * Le centime que la banque retient, et l'annonce qui l'ignorait.
               *
               * Le montant était exigé à l'identique, alors que le commentaire
               * de l'adoption dit le contraire deux écrans plus bas : une
               * autorisation devient une écriture « parfois sous un autre
               * montant ». Un revenu noté 7,30 d'après le relevé du service
               * qui paie, crédité 7,29 par la banque, n'avait donc aucun
               * candidat : l'arrivée s'est écrite à côté, et corriger le
               * montant après coup ne rejoue rien — la clé existe, la
               * recherche est court-circuitée pour toujours.
               *
               * Un centime de jeu, et seulement quand le montant déjà là
               * n'est pas celui de la banque : il vient d'une main ou d'une
               * prévision, et la banque le remplace. Deux lignes bancaires à
               * un centime l'une de l'autre restent deux opérations — la
               * banque n'arrondit pas ses propres chiffres deux fois.
               */
              AND (abs(amount - ?) < 0.005
                   OR (source <> 'enable_banking' AND abs(amount - ?) < 0.015))
              /*
               * Except a card payment recorded at the till.
               *
               * Taken here, it was matched on day and amount alone, before
               * `LocalWallet.settle` could weigh the merchant: of two card
               * debits of one amount on one day, the first to arrive took the tap
               * and its name, so a lunch was listed under the bakery
               * paid that morning and the bakery came in again beside it.
               * The row also kept `scheduled`, and read "Prévu" for good.
               * Taps are settled after the sync, where the name counts.
               */
              AND source <> 'ios_shortcut'
              /*
               * A settled bank row is no longer off limits either.
               *
               * It was, on the reasoning that the bank had already spoken and
               * nothing should overwrite it. That held only while a reference
               * meant one transaction for ever. It does not: La Banque Postale
               * renumbers, this app has itself keyed rows two different ways,
               * and every re-identification of an already-written row arrived
               * here as a stranger and was filed as a second debit.
               *
               * Nothing is lost by allowing it. `adopted` keeps the match
               * one-to-one, so two genuine purchases of the same amount on the
               * same day still claim one row each; and a row whose twin never
               * comes back simply keeps the key it had.
               */
            ORDER BY drift
            """,
            [
                .text(bookedDay),
                .text(accountId),
                .text(bookedDay),
                .real(transaction.signedAmount),
                .real(transaction.signedAmount),
            ]
        )

        let ownNumbers = OwnAccounts.shared.numbers()
        let match = candidates.first { row in
            guard let id = row.string("id"), !adopted.contains(id) else { return false }
            /*
             * Another bank row has to carry the same name, even on the day.
             *
             * Day and amount alone let a 12-euro card purchase take the place
             * of a direct debit of 12 euros announced for that date: the
             * purchase got the debit's name, and the booked debit came in
             * beside it as an apparent duplicate. A renumbered row or an
             * announcement turning into a booking still names its merchant.
             *
             * What it is weighed against is the bank's own label for the row,
             * not the name it carries: those are the same thing only until
             * someone corrects one, and correcting one is not supposed to hide
             * the row from the bank that wrote it.
             */
            if row.string("source") == "enable_banking",
               !labelsAgree(transaction.counterparty, bankWord(row), own: ownNumbers) {
                return false
            }
            if (row.double("drift") ?? 1) < 0.5 { return true }
            /*
             * L'annonce, puis la ligne qui nomme enfin quelqu'un.
             *
             * La Banque Postale publie un virement instantané sous un libellé
             * qui n'est que les mots du rail — « VIREMENT INSTANTANE CREDIT »,
             * ni nom ni référence — puis le réécrit un ou deux jours plus tard
             * avec l'expéditeur. La clé porte la date ET le libellé : les deux
             * changent, donc la seconde arrivait en étrangère. Neuf paires de
             * ce genre dans un grand livre, dont un remboursement reçu compté
             * deux fois le jour même où on le cherchait.
             *
             * Le test de nom ci-dessous ne peut pas les rapprocher : il
             * demande qu'un libellé contienne l'autre, et « VIREMENT INSTANTANE
             * CREDIT » n'est pas dans « VIREMENT INSTANTANE WERO DE MME … ».
             * Mais un libellé qui ne dit rien ne contredit rien : c'est une
             * place tenue, et la ligne détaillée est ce qu'elle attendait.
             *
             * Dans ce sens seulement. Une annonce qui arriverait APRÈS la ligne
             * détaillée écraserait son nom par le vide, puisque l'adoption
             * écrit le libellé entrant.
             */
            if LocalLedger.saysNothing(bankWord(row)),
               !LocalLedger.saysNothing(transaction.counterparty) { return true }
            /*
             * Et dans l'autre sens aussi, car l'adoption n'écrit pas le nom.
             *
             * La raison donnée plus haut pour n'aller que dans un sens — une
             * annonce muette écraserait le nom de la ligne détaillée — n'est
             * pas vraie de ce code : l'adoption écrit `bank_payee`, jamais
             * `payee`. Un libellé qui ne dit rien ne contredit rien, de quel
             * côté qu'il tombe. « VIREMENT INSTANTANE CREDIT » arrivant la
             * veille d'un revenu déjà nommé à la main restait donc une
             * étrangère, et le revenu était compté deux fois.
             */
            if LocalLedger.saysNothing(transaction.counterparty),
               !LocalLedger.saysNothing(bankWord(row)) { return true }
            if sharesReference(transaction.counterparty, bankWord(row)) { return true }
            let payee = LocalLedger.normalize(bankWord(row))
            guard !needle.isEmpty, !payee.isEmpty else { return false }
            return payee.contains(needle) || needle.contains(payee)
        }

        let bookedToday = LocalQueries.dayFormatter.string(from: Date())
        let upcoming = transaction.status == "PDNG" || String(date.prefix(10)) > bookedToday

        if let twin = match?.string("id") {
            adopted.insert(twin)
            /*
             * Settling is a change worth writing down.
             *
             * An authorisation becomes a booking with a real date and,
             * sometimes, a different amount — a restaurant adds the tip, a
             * fuel pump releases the hold. And a row parked outside the review
             * queue while it was unsettled has to enter it once it is real,
             * or it is filed away having never been looked at.
             *
             * Deux façons d'être provisoire, et le test n'en connaissait
             * qu'une. Un prélèvement que La Banque Postale annonce pour le 30
             * arrive sans drapeau « pending » : il entre donc avec
             * `is_pending = 0`, hors file parce que sa date n'est pas venue.
             * Le jour où il passe vraiment, la condition `is_pending = 1`
             * était fausse depuis le début et ne pouvait plus devenir vraie —
             * la ligne restait classée sans avoir jamais été regardée. Cinq
             * prélèvements du ledger étaient dans ce cas. La date compte donc
             * autant que le drapeau, des deux côtés de la comparaison.
             */
            let nowPending = transaction.status == "PDNG"
            try store.database.run(
                """
                UPDATE transactions
                SET source = 'enable_banking', external_id = ?, bank_payee = ?,
                    is_pending = ?, occurred_at = ?, amount = ?, booked_at = ?,
                    status = 'cleared',
                    needs_review = CASE
                        WHEN (is_pending = 1 OR substr(occurred_at, 1, 10) > ?)
                            AND ? = 0 THEN 1
                        ELSE needs_review
                    END,
                    updated_at = datetime('now')
                WHERE id = ?
                """,
                [
                    .text(externalId),
                    .text(transaction.counterparty),
                    .integer(nowPending ? 1 : 0),
                    .text(date),
                    .real(transaction.signedAmount),
                    transaction.bookingDate.map { SQLiteValue.text($0) } ?? .null,
                    .text(bookedToday),
                    .integer(upcoming ? 1 : 0),
                    .text(twin),
                ]
            )
            return false
        }

        let payee = transaction.counterparty
        let fresh = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 bank_payee, memo, source, external_id, status, needs_review, is_pending,
                 booked_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'enable_banking', ?, 'cleared', ?, ?, ?)
            """,
            [
                .text(fresh), .text(accountId), .text(date),
                .real(transaction.signedAmount),
                .text(transaction.transactionAmount?.currency ?? "EUR"),
                .text(payee), .text(LocalLedger.normalize(payee)), .text(payee),
                (transaction.remittanceInformation?.joined(separator: " ")).map {
                    $0.isEmpty ? SQLiteValue.null : .text($0)
                } ?? .null,
                .text(externalId),
                /*
                 * Not for review until it has happened.
                 *
                 * Keyed on the status alone this only covered what the bank
                 * flags as pending — and La Banque Postale publishes a direct
                 * debit for the 31st with no flag at all, so two rows dated in
                 * the future still sat in the queue asking to be checked. The
                 * date decides; they join when they are real.
                 */
                .integer(upcoming ? 0 : 1),
                .integer(transaction.status == "PDNG" ? 1 : 0),
                // Vide quand la banque annonce sans avoir comptabilisé.
                transaction.bookingDate.map { SQLiteValue.text($0) } ?? .null,
            ]
        )
        /*
         * Une ligne que cette synchro vient d'écrire n'est pas à prendre.
         *
         * `adopted` retenait les lignes adoptées, jamais celles créées : le
         * deuxième de deux achats identiques du même jour adoptait donc le
         * premier, écrit quelques lignes plus haut, et l'un des deux
         * paiements n'entrait jamais dans le grand livre. Le rang (« #2 »)
         * lui donnait bien sa propre clé ; il ne le protégeait pas d'être
         * confondu avec son jumeau. C'est exactement ce que le commentaire
         * d'au-dessus promettait déjà : la correspondance reste une pour une.
         */
        adopted.insert(fresh)
        return true
    }

    /*
     * Ce que la banque, elle, appelle cette ligne.
     *
     * Le `payee` d'une ligne appartient à qui l'a modifié en dernier : c'est
     * une correction, pas une identité. `bank_payee` est le libellé que la
     * banque a écrit, et le seul qu'il soit juste de comparer au libellé
     * qu'elle envoie aujourd'hui — sans quoi un virement renommé à la main
     * devient méconnaissable à sa propre banque. Les lignes écrites avant que
     * cette colonne existe retombent sur le nom qu'elles portent, comme avant.
     */
    /*
     * Une annonce faite sous son propre numéro de compte ne dément personne.
     *
     * La banque qui annonce un virement avant de le comptabiliser n'a pas
     * encore de contrepartie à nommer : elle nomme la ligne d'après le compte
     * où l'argent atterrit, « FR76… DUPONT ». Le libellé comptabilisé, lui,
     * nomme l'émetteur — deux textes sans un mot commun pour une seule et
     * même opération. Exiger ce mot commun laissait donc l'annonce en place
     * et écrivait la ligne comptabilisée à côté : un salaire compté deux
     * fois, et le nom qu'on avait donné resté sur celle des deux qui ne sert
     * plus à rien.
     *
     * Le garde-fou existe contre l'achat qui prendrait la place d'un
     * prélèvement du même montant ce jour-là. Un libellé qui ne nomme qu'un
     * compte du grand livre ne nomme aucun commerçant : il ne peut donc en
     * démentir aucun.
     */
    static func labelsAgree(_ incoming: String, _ existing: String, own: Set<String>) -> Bool {
        if OwnAccounts.named(by: existing, among: own)
            || OwnAccounts.named(by: incoming, among: own) { return true }
        return LocalLedger.namesAgree(incoming, existing, whenUnsure: true)
    }

    /// « PREL DE ILIAD fmit-90000001 », puis « PRELEVEMENT DE ILIAD REF :
    /// fmit-90000001 IDENT : … » : le même numéro d'opération, réécrit.
    /// Toutes les références du plus pauvre doivent être chez l'autre, sinon
    /// un simple numéro de créancier rapprocherait deux factures.
    static func sharesReference(_ one: String, _ other: String) -> Bool {
        func references(_ label: String) -> Set<Substring> {
            Set(label.split { !$0.isLetter && !$0.isNumber }
                .filter { $0.filter(\.isNumber).count >= 8 })
        }
        let left = references(one), right = references(other)
        guard !left.isEmpty, !right.isEmpty else { return false }
        return left.isSubset(of: right) || right.isSubset(of: left)
    }

    private static func bankWord(_ row: SQLiteRow) -> String {
        let bank = row.string("bank_payee") ?? ""
        return bank.isEmpty ? (row.string("normalized_payee") ?? "") : bank
    }

    /// A bank-synced account's balance is what the bank says, so the opening
    /// balance is derived backwards from it rather than the other way round.
    private static func recomputeBalanceFromOpening(
        store: LocalStore,
        accountId: String
    ) throws {
        let balance = try store.database.scalar(
            "SELECT current_balance FROM accounts WHERE id = ?", [.text(accountId)]
        )?.double ?? 0
        let moved = try store.database.scalar(
            """
            SELECT coalesce(sum(amount), 0) FROM transactions
            WHERE account_id = ? AND deleted_at IS NULL AND status = 'cleared'
            """,
            [.text(accountId)]
        )?.double ?? 0
        try store.database.run(
            "UPDATE accounts SET opening_balance = ? WHERE id = ?",
            [.real(((balance - moved) * 100).rounded() / 100), .text(accountId)]
        )
    }
}

extension BankingSync {
    /*
     * Drop provisional rows the settled version left behind.
     *
     * Adoption only fires while both versions are in front of it. A transfer
     * announced under one reference and booked under another escaped that
     * window, and nothing would ever clear it: a bank stops returning a
     * pending entry once it settles, so the ghost sat in "en prévision" until
     * its date passed and then counted a second time in the balance.
     *
     * Same rule as adoption — same account, same amount to the cent, a day
     * apart at most — applied the other way round, and only ever removing the
     * provisional side. Run after a sync and at launch, because the ledger a
     * launch opens may already carry one from before the fix.
     */
    /*
     * A transfer's mirror leg carries no category.
     *
     * The leg that lands against a loan is not spending — the spending is the
     * money leaving the current account, and the category belongs there. A
     * mirror that carries one cancels the row it mirrors in any query that
     * does not exclude transfer legs, and one of these had drifted onto
     * "Rent", which is not even the right bill.
     *
     * New mirrors are written without a category; these are the ones from
     * before that was true.
     */
    @discardableResult
    static func clearMirrorCategories(store: LocalStore) throws -> Int {
        let rows = try store.database.query(
            """
            SELECT t.id AS id
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            WHERE a.kind = 'loan' AND t.deleted_at IS NULL
              AND t.amount > 0 AND t.category_id IS NOT NULL
              AND t.transfer_pair_id IS NOT NULL
            """
        )
        for row in rows {
            guard let id = row.string("id") else { continue }
            try store.database.run(
                "UPDATE transactions SET category_id = NULL WHERE id = ?", [.text(id)]
            )
        }
        return rows.count
    }

    /*
     * L'annonce effacée lègue ce que son propriétaire y avait mis.
     *
     * Les deux lignes sont la même opération : la banque a annoncé le virement,
     * puis l'a comptabilisé sous une autre référence et parfois sous un autre
     * libellé. Entre les deux, quelqu'un a pris le temps de renommer le
     * marchand, de le classer, d'écrire une note — et tout cela partait avec
     * l'annonce, la ligne survivante revenant au libellé brut de la banque et
     * sans catégorie.
     *
     * Le nom ne passe que dans un sens : il faut que l'annonce porte un nom
     * écrit à la main — `bank_payee` dit ce que la banque, elle, avait écrit —
     * et que la survivante en soit encore au sien. Le propriétaire a le dernier
     * mot des deux côtés.
     */
    @discardableResult
    static func collapseSettledDuplicates(store: LocalStore) throws -> Int {
        let ghosts = try store.database.query(
            """
            SELECT p.id AS id, p.payee AS payee, p.bank_payee AS bank_payee,
                   p.category_id AS category_id, p.memo AS memo,
                   p.transfer_pair_id AS pair,
                   s.id AS keep_id, s.category_id AS keep_category, s.memo AS keep_memo,
                   s.transfer_pair_id AS keep_pair,
                   (p.bank_payee IS NOT NULL AND p.bank_payee <> p.payee
                    AND (s.bank_payee IS NULL OR s.bank_payee = s.payee)) AS renamed
            FROM transactions p
            JOIN transactions s
              ON s.account_id = p.account_id
             AND s.id <> p.id
             AND s.deleted_at IS NULL
             AND s.is_pending = 0
             AND substr(s.occurred_at, 1, 10) <= date('now')
             AND abs(s.amount - p.amount) < 0.005
             AND abs(julianday(substr(s.occurred_at, 1, 10))
                     - julianday(substr(p.occurred_at, 1, 10))) <= 1
            WHERE p.deleted_at IS NULL
              AND p.source = 'enable_banking'
              AND (p.is_pending = 1 OR substr(p.occurred_at, 1, 10) > date('now'))
            """
        )
        /// Un même fantôme peut rencontrer deux lignes réglées ; il n'a qu'une
        /// succession à laisser.
        var spent: Set<String> = []
        var removed = 0
        for ghost in ghosts {
            guard let id = ghost.string("id"), let keep = ghost.string("keep_id"),
                  !spent.contains(id) else { continue }
            spent.insert(id)
            removed += 1

            var sets: [String] = []
            var values: [SQLiteValue] = []
            if ghost.int("renamed") == 1, let payee = ghost.string("payee") {
                sets.append("payee = ?")
                sets.append("normalized_payee = ?")
                values.append(.text(payee))
                values.append(.text(LocalLedger.normalize(payee)))
            }
            if ghost.string("keep_category") == nil, let category = ghost.string("category_id") {
                sets.append("category_id = ?")
                values.append(.text(category))
            }
            if (ghost.string("keep_memo") ?? "").isEmpty, let memo = ghost.string("memo"),
               !memo.isEmpty {
                sets.append("memo = ?")
                values.append(.text(memo))
            }
            /*
             * Et l'appariement, quand il veut encore dire quelque chose.
             *
             * Porter un `transfer_pair_id` n'est pas avoir une contrepartie :
             * c'est le miroir d'un prêt, écrit en face, qui le dit. Sans cela
             * il resterait accroché à une ligne effacée et la dette garderait
             * une échéance qu'elle n'a jamais franchie.
             */
            if let inherited = ghost.string("pair"),
               try counterpartExists(store, pair: inherited, excluding: id),
               try !counterpartExists(
                   store, pair: ghost.string("keep_pair") ?? "", excluding: keep
               ) {
                sets.append("transfer_pair_id = ?")
                values.append(.text(inherited))
            }
            if !sets.isEmpty {
                try store.database.run(
                    """
                    UPDATE transactions SET \(sets.joined(separator: ", ")),
                        updated_at = datetime('now')
                    WHERE id = ?
                    """,
                    values + [.text(keep)]
                )
            }

            try store.database.run(
                "UPDATE transactions SET deleted_at = datetime('now') WHERE id = ?",
                [.text(id)]
            )
        }
        return removed
    }

    /*
     * Bank rows that took another row's name.
     *
     * Before adoption weighed names, a card purchase could settle onto an
     * announced direct debit of the same amount and day, and keep the debit's
     * name, note and category. The key it was given still ends with the
     * bank's own label, so where that label names another merchant the row is
     * put back under it and asked about again. Only while payee and note still
     * hold the same bank text: a renamed payee or a note written since is the
     * owner's word, and a tap's note ("Apple Pay") never named the merchant.
     */
    /*
     * Les lignes que le trou d'au-dessus a déjà avalées.
     *
     * Le test corrigé empêche les prochaines d'y tomber, il ne ressort pas
     * celles qui y sont. Elles se reconnaissent sans ambiguïté : annoncées
     * avant leur date (`created_at` d'un jour antérieur à `occurred_at`),
     * échues depuis, hors de la file et sans catégorie. Ce portrait ne vise
     * que les prélèvements annoncés — un virement apparié le même jour n'est
     * pas sans catégorie par accident, c'est un virement, et il n'entre pas
     * dans la file pour se faire poser une question qui n'a pas de réponse.
     *
     * Une seule fois, marquée dans `settings` : relancée à chaque synchro
     * elle remettrait dans la file, indéfiniment, toute ligne que son
     * propriétaire a choisi de laisser sans catégorie.
     */
    @discardableResult
    static func enqueueAnnouncedArrivals(store: LocalStore) throws -> Int {
        let marker = "review_rescue_announced_at"
        guard try store.database.scalar(
            "SELECT value FROM settings WHERE key = ?", [.text(marker)]
        )?.string == nil else { return 0 }

        let before = store.database.changes
        try store.database.run(
            """
            UPDATE transactions
            SET needs_review = 1, updated_at = datetime('now')
            WHERE deleted_at IS NULL AND source = 'enable_banking'
              AND needs_review = 0 AND is_pending = 0 AND category_id IS NULL
              AND substr(created_at, 1, 10) < substr(occurred_at, 1, 10)
              AND substr(occurred_at, 1, 10) <= date('now', 'localtime')
            """
        )
        let moved = store.database.changes - before
        try store.database.run(
            "INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)",
            [.text(marker), .text(Timestamp.now())]
        )
        return moved
    }

    @discardableResult
    static func restoreBankLabels(store: LocalStore) throws -> Int {
        let rows = try store.database.query(
            """
            SELECT id, external_id, memo FROM transactions
            WHERE source = 'enable_banking' AND deleted_at IS NULL
              AND memo IS NOT NULL AND memo <> '' AND payee = memo
            """
        )
        var restored = 0
        for row in rows {
            guard let id = row.string("id"), let memo = row.string("memo"),
                  let label = LocalWallet.bankLabel(inKey: row.string("external_id") ?? ""),
                  !LocalLedger.namesAgree(label, memo, whenUnsure: true) else { continue }
            try store.database.run(
                """
                UPDATE transactions
                SET payee = ?, normalized_payee = ?, memo = ?, category_id = NULL,
                    needs_review = 1, updated_at = datetime('now')
                WHERE id = ?
                """,
                [.text(label), .text(LocalLedger.normalize(label)), .text(label), .text(id)]
            )
            restored += 1
        }
        return restored
    }

    /*
     * The same debit, written twice because the bank renamed it.
     *
     * On 28 August the loan instalment and the Orange bill were fetched and
     * keyed by their contents. On 1 September the same two came back carrying
     * La Banque Postale's entry references — "2026-08-31.0", "2026-08-31.1",
     * the row's rank in the day and nothing else — and were written again as
     * strangers. The plan then showed two mensualités for a month with one.
     *
     * Refusing positional references stops it happening again; this takes back
     * the four rows it already made. What identifies a pair here is not that
     * two rows look alike — two identical train tickets on one day are two
     * tickets — but that one of them is keyed by a scheme this app no longer
     * writes and the other is not. Genuine twins share a scheme, so they are
     * never touched.
     *
     * The survivor inherits the discarded row's transfer pairing, or a loan
     * mirror would be left attached to a row that no longer exists and the
     * debt would keep a step it never took.
     */
    private static func counterpartExists(
        _ store: LocalStore, pair: String, excluding id: String
    ) throws -> Bool {
        guard !pair.isEmpty else { return false }
        return try store.database.scalar(
            """
            SELECT 1 FROM transactions
            WHERE transfer_pair_id = ? AND id <> ? AND deleted_at IS NULL
            LIMIT 1
            """,
            [.text(pair), .text(id)]
        ) != nil
    }

    static func collapseRelabelledDuplicates(store: LocalStore) throws -> Int {
        let pairs = try store.database.query(
            """
            SELECT stale.id AS drop_id, stale.transfer_pair_id AS drop_pair,
                   kept.id AS keep_id, kept.transfer_pair_id AS keep_pair,
                   stale.account_id AS account_id
            FROM transactions stale
            JOIN transactions kept
              ON kept.account_id = stale.account_id
             AND kept.id <> stale.id
             AND kept.deleted_at IS NULL
             AND kept.source = 'enable_banking'
             AND abs(kept.amount - stale.amount) < 0.005
             AND substr(kept.occurred_at, 1, 10) = substr(stale.occurred_at, 1, 10)
             AND kept.external_id NOT GLOB
                 '*:[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].[0-9]*'
            WHERE stale.deleted_at IS NULL
              AND stale.source = 'enable_banking'
              AND stale.external_id GLOB
                  '*:[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].[0-9]*'
            ORDER BY stale.created_at
            """
        )

        var spent: Set<String> = []
        var touched: Set<String> = []
        var removed = 0
        for pair in pairs {
            guard let dropId = pair.string("drop_id"),
                  let keepId = pair.string("keep_id"),
                  !spent.contains(dropId), !spent.contains(keepId)
            else { continue }
            spent.insert(dropId)
            spent.insert(keepId)

            /*
             * The survivor takes the pairing that still means something.
             *
             * Having a pair id is not the same as having a counterpart: the
             * row kept here carries one whose other half was never written,
             * while the row being discarded is the one the loan mirror is
             * actually attached to. Comparing the ids alone would keep the
             * empty pairing and leave the mirror hanging off a deleted row.
             */
            if let inherited = pair.string("drop_pair"),
               try counterpartExists(store, pair: inherited, excluding: dropId),
               try !counterpartExists(
                   store, pair: pair.string("keep_pair") ?? "", excluding: keepId
               ) {
                try store.database.run(
                    "UPDATE transactions SET transfer_pair_id = ? WHERE id = ?",
                    [.text(inherited), .text(keepId)]
                )
            }
            try store.database.run(
                "UPDATE transactions SET deleted_at = datetime('now') WHERE id = ?",
                [.text(dropId)]
            )
            if let account = pair.string("account_id") { touched.insert(account) }
            removed += 1
        }
        for account in touched {
            try recomputeBalanceFromOpening(store: store, accountId: account)
        }
        return removed
    }

    /*
     * L'annonce et la ligne, déjà écrites toutes les deux.
     *
     * La garde posée dans l'adoption empêche la prochaine ; celle-ci reprend
     * les dix que la banque a déjà fait entrer deux fois — 75,42 € de crédits
     * et 26 € de virements sortants comptés en double, dont un remboursement
     * de 25,30 € reçu la veille et cherché le lendemain.
     *
     * Celle qui survit est l'ANNONCE, pas la ligne détaillée : c'est elle qui
     * est là depuis un jour ou deux, elle qui porte le nom qu'on lui a donné,
     * la catégorie, le lien vers la dépense remboursée. Elle n'hérite donc de
     * rien — il n'y a qu'à lui passer le libellé détaillé, et le nom avec si
     * personne ne l'avait renommée.
     *
     * Chaque clé bancaire reste sur sa ligne, celle qui est effacée comprise :
     * un relevé rendu en entier à chaque synchro republie les deux, et une
     * ligne supprimée en douceur les reconnaît aussi bien qu'une vivante.
     * Déplacer la clé demandait de l'ôter d'abord à l'autre, et l'index unique
     * voyait passer deux lignes sur la même.
     */
    static func collapseAnnouncedTransfers(store: LocalStore) throws -> Int {
        let pairs = try store.database.query(
            """
            SELECT ghost.id AS ghost_id,
                   ghost.bank_payee AS ghost_label, ghost.payee AS ghost_payee,
                   ghost.transfer_pair_id AS ghost_pair,
                   ghost.reimburses_tx_id AS ghost_link,
                   ghost.account_id AS account_id,
                   detail.id AS detail_id, detail.bank_payee AS detail_label,
                   detail.transfer_pair_id AS detail_pair,
                   detail.reimburses_tx_id AS detail_link
            FROM transactions ghost
            JOIN transactions detail
              ON detail.account_id = ghost.account_id
             AND detail.id <> ghost.id
             AND detail.deleted_at IS NULL
             AND detail.source = 'enable_banking'
             AND abs(detail.amount - ghost.amount) < 0.005
             -- La ligne détaillée arrive APRÈS l'annonce, jamais avant.
             AND julianday(substr(detail.occurred_at, 1, 10))
                 - julianday(substr(ghost.occurred_at, 1, 10)) BETWEEN 0 AND 3
            WHERE ghost.deleted_at IS NULL
              AND ghost.source = 'enable_banking'
              AND ghost.bank_payee IS NOT NULL
            ORDER BY ghost.created_at
            """
        )

        var spent: Set<String> = []
        var touchedAccounts: Set<String> = []
        var collapsed = 0
        for pair in pairs {
            guard let ghostId = pair.string("ghost_id"),
                  let detailId = pair.string("detail_id"),
                  !spent.contains(ghostId), !spent.contains(detailId),
                  let ghostLabel = pair.string("ghost_label"),
                  let detailLabel = pair.string("detail_label"),
                  LocalLedger.saysNothing(ghostLabel),
                  !LocalLedger.saysNothing(detailLabel)
            else { continue }
            spent.insert(ghostId)
            spent.insert(detailId)

            // Renommée à la main, elle garde son nom ; restée telle que la
            // banque l'a posée, elle prend enfin celui qui veut dire quelque
            // chose. La catégorie déjà choisie ne bouge pas, dans les deux cas.
            let untouched = pair.string("ghost_payee") == ghostLabel
            let name = untouched ? detailLabel : (pair.string("ghost_payee") ?? detailLabel)
            try store.database.run(
                """
                UPDATE transactions
                SET bank_payee = ?, payee = ?, normalized_payee = ?,
                    reimburses_tx_id = coalesce(reimburses_tx_id, ?),
                    updated_at = datetime('now')
                WHERE id = ?
                """,
                [
                    .text(detailLabel), .text(name), .text(LocalLedger.normalize(name)),
                    pair.string("detail_link").map { SQLiteValue.text($0) } ?? .null,
                    .text(ghostId),
                ]
            )

            // L'appariement qui veut encore dire quelque chose suit, sinon la
            // contrepartie resterait accrochée à une ligne effacée.
            if let inherited = pair.string("detail_pair"),
               try counterpartExists(store, pair: inherited, excluding: detailId),
               try !counterpartExists(
                   store, pair: pair.string("ghost_pair") ?? "", excluding: ghostId
               ) {
                try store.database.run(
                    "UPDATE transactions SET transfer_pair_id = ? WHERE id = ?",
                    [.text(inherited), .text(ghostId)]
                )
            }

            // Ce qu'une rentrée disait rembourser pointe sur celle qui reste.
            try store.database.run(
                "UPDATE transactions SET reimburses_tx_id = ? WHERE reimburses_tx_id = ?",
                [.text(ghostId), .text(detailId)]
            )
            try store.database.run(
                """
                UPDATE transactions
                SET deleted_at = datetime('now'), merge_suggested_tx_id = ?,
                    updated_at = datetime('now')
                WHERE id = ?
                """,
                [.text(ghostId), .text(detailId)]
            )
            if let account = pair.string("account_id") { touchedAccounts.insert(account) }
            collapsed += 1
        }
        for account in touchedAccounts {
            try recomputeBalanceFromOpening(store: store, accountId: account)
        }
        return collapsed
    }

    /*
     * Les doublons déjà écrits, repris une fois pour toutes.
     *
     * Deux preuves seulement, jamais une ressemblance : la copie porte la clé
     * d'une ligne que l'app avait déjà fusionnée dans une autre, ou les deux
     * libellés portent le même numéro d'opération à trois jours près. La plus
     * ancienne reste, avec le nom et la catégorie qu'on lui a donnés.
     */
    static func collapseReturnedDuplicates(store: LocalStore) throws -> Int {
        let pairs = try store.database.query(
            """
            SELECT copy.id AS copy_id, kept.id AS keep_id, copy.account_id AS account_id,
                   copy.bank_payee AS copy_label, kept.bank_payee AS keep_label, 1 AS merged
            FROM transactions copy
            JOIN transactions buried
              ON buried.account_id = copy.account_id AND buried.source = copy.source
             AND buried.deleted_at IS NOT NULL
             AND substr(buried.external_id, instr(buried.external_id, ':'))
                 = substr(copy.external_id, instr(copy.external_id, ':'))
            JOIN transactions kept
              ON kept.id = buried.merge_suggested_tx_id AND kept.id <> copy.id
             AND kept.deleted_at IS NULL AND kept.account_id = copy.account_id
             AND abs(kept.amount - copy.amount) < 0.005
            WHERE copy.deleted_at IS NULL AND copy.source = 'enable_banking'
            UNION ALL
            SELECT copy.id, kept.id, copy.account_id, copy.bank_payee, kept.bank_payee, 0
            FROM transactions copy
            JOIN transactions kept
              ON kept.account_id = copy.account_id AND kept.source = copy.source
             AND kept.deleted_at IS NULL AND abs(kept.amount - copy.amount) < 0.005
             AND julianday(substr(copy.occurred_at, 1, 10))
                 - julianday(substr(kept.occurred_at, 1, 10)) BETWEEN 1 AND 3
             AND kept.created_at < copy.created_at
            WHERE copy.deleted_at IS NULL AND copy.source = 'enable_banking'
              AND copy.is_pending = 0 AND kept.is_pending = 0
            """
        )
        var spent: Set<String> = []
        var touched: Set<String> = []
        var removed = 0
        for pair in pairs {
            guard let copy = pair.string("copy_id"), let keep = pair.string("keep_id"),
                  !spent.contains(copy), !spent.contains(keep),
                  pair.int("merged") == 1 || sharesReference(
                      pair.string("copy_label") ?? "", pair.string("keep_label") ?? ""
                  )
            else { continue }
            spent.formUnion([copy, keep])
            try store.database.run(
                """
                UPDATE transactions SET
                    category_id = coalesce(category_id,
                        (SELECT category_id FROM transactions WHERE id = ?)),
                    reimburses_tx_id = coalesce(reimburses_tx_id,
                        (SELECT reimburses_tx_id FROM transactions WHERE id = ?)),
                    transfer_pair_id = coalesce(transfer_pair_id,
                        (SELECT transfer_pair_id FROM transactions WHERE id = ?)),
                    updated_at = datetime('now')
                WHERE id = ?
                """,
                [.text(copy), .text(copy), .text(copy), .text(keep)]
            )
            try store.database.run(
                "UPDATE transactions SET reimburses_tx_id = ? WHERE reimburses_tx_id = ?",
                [.text(keep), .text(copy)]
            )
            try store.database.run(
                """
                UPDATE transactions
                SET deleted_at = datetime('now'), merge_suggested_tx_id = ?,
                    updated_at = datetime('now')
                WHERE id = ?
                """,
                [.text(keep), .text(copy)]
            )
            if let account = pair.string("account_id") { touched.insert(account) }
            removed += 1
        }
        for account in touched {
            try recomputeBalanceFromOpening(store: store, accountId: account)
        }
        return removed
    }
}
