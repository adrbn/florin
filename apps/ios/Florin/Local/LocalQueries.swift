import Foundation

/// The dashboard, computed on the device.
///
/// This is the first screen's worth of arithmetic moved off the server. It
/// returns the exact `Overview` the API returns, so every view, every model
/// and every formatter above it is untouched — the app cannot tell which
/// source it is reading, which is the only way a port like this stays honest
/// about looking identical.
///
/// What is *not* here yet is stated rather than faked: the savings rates, the
/// spending forecast and the goal are the densest parts of `dashboard.ts` and
/// they are ported next. Until then they come back empty, which is also the
/// truthful answer for a ledger that has one account and no history.
enum LocalQueries {
    static func overview(store: LocalStore, locale: String) throws -> Overview {
        let db = store.database
        let short = shortLocale(locale)

        let accounts = try readAccounts(db)
        let categories = try readCategories(db)
        // The twelve that have happened, then everything still waiting —
        // every row of the second list ranks after all of the first, so the
        // two end to end keep the order.
        let latest = try readSettled(db, limit: 12)
        let shown = Set(latest.map(\.id))
        let recent = try withRepaymentSplit(
            db, latest + (try readWaiting(db)).filter { !shown.contains($0.id) }
        )

        let gross = accounts
            .filter { $0.isIncludedInNetWorth && !$0.isLoan }
            .reduce(0) { $0 + $1.total }
        let liability = accounts
            .filter { $0.isIncludedInNetWorth && $0.isLoan }
            .reduce(0) { $0 + abs($1.debt ?? $1.total) }

        // Mesuré avant d'être dessiné : la série se sert de ce relevé, et le
        // jour en cours doit y être à sa valeur la plus fraîche.
        try recordBalances(db, accounts: accounts)
        let curves = try netWorthSeries(db, accounts: accounts)
        /*
         * A month ago by the calendar, not by counting backwards in the array.
         *
         * This took the second-to-last point, which was right when the series
         * held one point per month and became "yesterday" the moment it held
         * one per day — so the hero printed 0,00 EUR of monthly change under a
         * ledger that had plainly moved. The index means nothing; the date is
         * the only thing that does.
         */
        let monthAgo = try Self.netMonthAgo(db, currentNet: gross - liability)

        // Le rythme réutilise les revenus et les charges déjà établis ici :
        // deux dérivations du salaire feraient deux vérités, et celle-ci a
        // déjà coûté un correctif (voir `leftToSpend`).
        let lts = try leftToSpend(db)

        return Overview(
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            locale: short,
            strings: try strings(for: short),
            /*
             * The real date, not a hole.
             *
             * This was hardcoded nil, so the row that reports when the bank was
             * last reached never appeared on the device — the one build where
             * the sync is the phone's own job and the question is most likely
             * to be asked. The connection has recorded it all along.
             */
            lastSyncedAt: (try? db.scalar(
                "SELECT max(last_synced_at) FROM bank_connections WHERE status = 'active'"
            )?.string) ?? nil,
            // Hardcoded false, which disabled every sync control on the
            // device ledger — including the refresh button on Comptes, which
            // simply did nothing when tapped.
            bankSyncConfigured: BankingFlow.isConfigured,
            currency: "EUR",
            netWorth: NetWorth(
                gross: round2(gross),
                liability: round2(liability),
                net: round2(gross - liability),
                netMonthAgo: monthAgo.map(round2)
            ),
            monthlyTrend: round2((gross - liability) - (monthAgo ?? (gross - liability))),
            series: curves.net,
            grossSeries: curves.gross,
            netSeries: curves.net,
            leftToSpend: lts,
            purchasePace: try? LocalPace.thisMonth(db, lts: lts),
            burnThisMonth: try burn(db, monthsBack: 0),
            burnAvg6: try burnAverage(db, months: 6),
            savings: try savingsRates(db),
            allocation: allocation(accounts),
            goal: nil,
            reviewCount: try db.scalar(
                // Upcoming rows are not in the queue, so they are not in
                // its count either — a badge promising two decisions that
                // cannot be made is worse than no badge.
                """
                SELECT count(*) FROM transactions
                WHERE needs_review = 1 AND deleted_at IS NULL AND is_pending = 0
                  AND substr(occurred_at, 1, 10) <= date('now')
                """
            )?.int ?? 0,
            lateRefunds: try LocalWallet.lateRefundCount(db),
            incomeIsEstimated: false,
            accounts: accounts,
            categories: categories,
            recent: recent
        )
    }

    // MARK: - Accounts

    static func readAccounts(_ db: SQLiteDatabase) throws -> [Account] {
        try db.query(
            """
            SELECT a.id, a.name, a.kind, a.institution, a.current_balance, a.market_value,
                   a.opening_balance, a.is_included_in_net_worth, a.is_archived,
                   a.display_icon, a.display_color, a.sync_provider,
                   a.loan_original_principal, a.loan_interest_rate, a.loan_term_months,
                   a.loan_monthly_payment,
                   /*
                    * Instalments actually made, counted the way the server
                    * counts them: rows on the loan account that are half of a
                    * transfer pair. A repayment exists here only once its
                    * counterpart has been written, which is what makes
                    * validating one move the remaining debt.
                    */
                   (SELECT count(*) FROM transactions t
                    WHERE t.account_id = a.id AND t.transfer_pair_id IS NOT NULL
                      AND t.deleted_at IS NULL) AS payments_made
            FROM accounts a
            WHERE a.is_archived = 0
            ORDER BY a.display_order, a.name
            """
        ).map { row in
            let balance = row.double("current_balance") ?? 0
            let market = row.double("market_value") ?? 0
            let kind = row.string("kind") ?? "checking"
            /*
             * A broker is its holdings *plus* the cash sitting beside them.
             *
             * Taking the market value alone dropped the un-invested balance —
             * forty cents on the PEA, which is small until you are reconciling
             * against a server to the cent and cannot find it.
             */
            let total = kind == "broker_portfolio" ? balance + market : balance
            return Account(
                id: row.string("id") ?? UUID().uuidString,
                name: row.string("name") ?? "",
                kind: kind,
                institution: row.string("institution"),
                balance: round2(balance),
                marketValue: round2(market),
                total: round2(total),
                netContribution: round2(row.double("opening_balance") ?? 0),
                /*
                 * The capital still owed, not the money already handed over.
                 *
                 * This was `abs(balance)` — the sum of the repayment rows on
                 * the loan account, which is what has been paid. After
                 * twenty-six instalments it read 3 543 € and called it the
                 * debt, when the debt was everything that number is not. The
                 * schedule is the same one the server walks; see LocalLoan.
                 */
                debt: kind == "loan"
                    ? round2(LocalLoan.liability(
                        principal: row.double("loan_original_principal") ?? 0,
                        annualRate: row.double("loan_interest_rate") ?? 0,
                        termMonths: row.int("loan_term_months") ?? 0,
                        monthlyPayment: row.double("loan_monthly_payment") ?? 0,
                        paymentsMade: row.int("payments_made") ?? 0,
                        fallbackBalance: balance,
                        totalPaid: abs(balance)
                      ).remainingDebt)
                    : nil,
                isIncludedInNetWorth: row.bool("is_included_in_net_worth"),
                isArchived: row.bool("is_archived"),
                displayIcon: row.string("display_icon"),
                displayColor: row.string("display_color"),
                isSynced: row.string("sync_provider") == "enable_banking"
            )
        }
    }

    /*
     * The wealth change over the last COMPLETE calendar month.
     *
     * Comparing today against this date last month is arithmetically sound and,
     * on a real ledger, close to meaningless: a salary lands on a drifting date
     * — the 24th, the 26th, the 29th — so a fixed one-month window catches one
     * payday, two, or none. Measured day by day on this account the same figure
     * read +519 € on 25 July, −2 457 € on the 26th, +647 € on the 29th. Three
     * thousand euros of swing in four days, with nothing having happened. Today
     * it reads +4 073 € because the window happens to hold two salaries.
     *
     * A complete calendar month holds exactly one, whichever day it falls on.
     * The same ledger then reads +541, +672, +442, −20, +703, +482 — which is
     * what the month actually was.
     *
     * The same rule the savings rates already follow, for the same reason: the
     * month in progress has its spending but not yet its income.
     *
     * Adjustment rows stay out — a balance reconciliation moves an account
     * without being wealth earned or spent.
     *
     * Returns nil when the ledger does not reach back to that month, so the
     * hero says nothing rather than comparing against a month it never saw.
     */
    static func netMonthAgo(_ db: SQLiteDatabase, currentNet: Double) throws -> Double? {
        let month = Self.lastCompleteMonth()
        let oldest = try db.scalar(
            """
            SELECT min(substr(t.occurred_at, 1, 7))
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            WHERE t.deleted_at IS NULL AND t.transfer_pair_id IS NULL
              AND a.is_archived = 0 AND a.is_included_in_net_worth = 1
              AND a.kind <> 'loan' AND t.status = 'cleared'
            """
        )?.string
        guard let oldest, oldest <= month else { return nil }

        let delta = try db.scalar(
            """
            SELECT coalesce(sum(t.amount), 0)
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            LEFT JOIN categories c ON c.id = t.category_id
            LEFT JOIN category_groups g ON g.id = c.group_id
            WHERE t.deleted_at IS NULL AND t.transfer_pair_id IS NULL
              AND a.is_archived = 0 AND a.is_included_in_net_worth = 1
              AND a.kind <> 'loan' AND t.status = 'cleared'
              AND substr(t.occurred_at, 1, 7) = ?
              AND (g.kind IS NULL OR g.kind <> 'adjustment')
            """,
            [.text(month)]
        )?.double ?? 0

        return currentNet - delta
    }

    /// The month before this one, as `yyyy-MM`.
    static func lastCompleteMonth() -> String {
        let calendar = Calendar(identifier: .gregorian)
        let date = calendar.date(byAdding: .month, value: -1, to: Date()) ?? Date()
        return monthFormatter.string(from: date)
    }


    /// Spending with reimbursements deducted, optionally cut at a day.
    ///
    /// Même règle que `sum` sur l'attente : une carte présentée est partie.
    ///
    /// `includePending` ajoute les cartes en attente, comme dans `sum`, mais
    /// jamais un crédit en attente : un remboursement espéré n'est pas reçu.
    static func netBurn(
        _ db: SQLiteDatabase, month: String, upto: String?, includePending: Bool = false
    ) throws -> Double {
        let cut = upto.map { "AND substr(t.occurred_at, 1, 10) <= '\($0)'" } ?? ""
        let settled = includePending
            ? "(t.status = 'cleared' OR (t.status = 'scheduled' AND t.is_pending = 1 AND t.amount < 0))"
            : "t.status = 'cleared'"
        let raw = try db.scalar(
            """
            SELECT coalesce(sum(\(netBurnCase)), 0)
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            LEFT JOIN categories c ON c.id = t.category_id
            LEFT JOIN category_groups g ON g.id = c.group_id
            WHERE t.deleted_at IS NULL AND \(settled)
              AND substr(t.occurred_at, 1, 10) <= date('now')
              AND substr(t.occurred_at, 1, 7) = ? \(cut)
              AND t.transfer_pair_id IS NULL AND a.is_archived = 0
            """,
            [.text(month)]
        )?.double ?? 0
        return raw >= 0 ? 0 : abs(raw)
    }

    static func savedPrevMonthToDate(_ db: SQLiteDatabase, salaryId: String?) throws -> Double? {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        guard let prev = calendar.date(byAdding: .month, value: -1, to: now) else { return nil }
        let month = monthFormatter.string(from: prev)
        let lastDay = calendar.range(of: .day, in: .month, for: prev)?.count ?? 28
        // The 31st has no counterpart in a 30-day month; stop at its last day.
        let day = min(calendar.component(.day, from: now), lastDay)
        let cut = String(format: "%@-%02d", month, day)

        let spentRaw = try db.scalar(
            """
            SELECT coalesce(sum(\(netBurnCase)), 0)
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            LEFT JOIN categories c ON c.id = t.category_id
            LEFT JOIN category_groups g ON g.id = c.group_id
            WHERE t.deleted_at IS NULL AND t.status = 'cleared' AND t.is_pending = 0
              AND substr(t.occurred_at, 1, 7) = ?
              AND substr(t.occurred_at, 1, 10) <= ?
              AND t.transfer_pair_id IS NULL AND a.is_archived = 0
            """,
            [.text(month), .text(cut)]
        )?.double ?? 0
        let spent = spentRaw >= 0 ? 0 : abs(spentRaw)

        // The salary counts for its whole month; the rest only once received.
        let income = try db.scalar(
            """
            SELECT coalesce(sum(
              CASE WHEN t.category_id = ?1 THEN t.amount
                   WHEN substr(t.occurred_at, 1, 10) <= ?3 THEN t.amount
                   ELSE 0 END), 0)
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            JOIN categories c ON c.id = t.category_id
            JOIN category_groups g ON g.id = c.group_id
            WHERE t.deleted_at IS NULL AND t.status = 'cleared' AND t.is_pending = 0
              AND substr(t.occurred_at, 1, 7) = ?2
              AND g.kind = 'income' AND t.amount > 0
              AND t.transfer_pair_id IS NULL AND a.is_archived = 0
            """,
            [salaryId.map { SQLiteValue.text($0) } ?? .null, .text(month), .text(cut)]
        )?.double ?? 0

        guard income > 0 || spent > 0 else { return nil }
        return round2(income - spent)
    }

    /*
     * Money that left and never arrived anywhere.
     *
     * Only the current account is bank-synced, so a transfer to savings is
     * seen leaving and never seen landing: the balance falls, nothing rises,
     * and the net worth reports a loss that did not happen. The curve keeps
     * that step for good.
     *
     * The test is the app's own transfer heuristic, unchanged — a bank's own
     * wording for moving money, with no category on it. Reusing it rather than
     * inventing a second rule means the rows offered here are exactly the rows
     * already kept out of spending, so answering the question can only make
     * the ledger more true, never less.
     *
     * Outgoing only. An incoming "VIREMENT INSTANTANE DE PAYPAL" is a refund,
     * not a movement between accounts, and asking would be handing the user an
     * ambiguity the app invented.
     */
    /*
     * Les marchands déjà rencontrés, du plus fréquent au moins.
     *
     * Pour la saisie : on tape le nom qu'on a sous les yeux dans ses listes,
     * et une faute de frappe fabrique un marchand de plus — pas de tête, pas
     * d'historique, une ligne de plus dans l'analyse. Proposer ce qu'on a
     * déjà fait coûte un geste de moins qu'une correction après coup.
     *
     * Les noms, pas les libellés : c'est ce qu'on lit, donc ce qu'on
     * cherche. Deux libellés nommés pareil ne font donc qu'une proposition.
     * Les virements n'en sont pas : leur « bénéficiaire » est un compte à
     * soi, et le formulaire ne demande pas de nom dans ce cas-là.
     *
     * Rendu : (nom affiché, clé) — la clé est calculée ici une fois par
     * libellé distinct plutôt qu'à chaque frappe.
     */
    static func knownPayees(_ db: SQLiteDatabase, limit: Int = 400) throws -> [(name: String, key: String)] {
        let rows = try db.query(
            """
            SELECT payee, count(*) AS n FROM transactions
            WHERE deleted_at IS NULL AND transfer_pair_id IS NULL
              AND payee IS NOT NULL AND trim(payee) <> ''
            GROUP BY payee ORDER BY n DESC
            """
        )
        var seen = Set<String>()
        var out: [(name: String, key: String)] = []
        for row in rows {
            guard let payee = row.string("payee") else { continue }
            let name = MerchantNames.shared.name(for: payee) ?? MerchantNames.merchantWords(payee)
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            // La clé du NOM, pas celle du libellé : c'est elle que produira
            // le texte tapé, et c'est par elle que deux libellés nommés
            // pareil se confondent en une seule proposition.
            let key = MerchantNames.key(trimmed)
            guard !trimmed.isEmpty, !key.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            out.append((name: trimmed, key: key))
            if out.count >= limit { break }
        }
        return out
    }

    static func danglingTransfers(_ db: SQLiteDatabase) throws -> [Transaction] {
        try db.query(
            """
            SELECT t.id, t.occurred_at, t.amount, t.payee, t.memo,
                   NULL AS category_name, NULL AS category_emoji,
                   a.name AS account_name, t.transfer_pair_id,
                   t.needs_review, t.is_pending, t.status,
                   t.account_id, t.category_id, t.instalment_plan_id
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            WHERE t.deleted_at IS NULL AND t.amount < 0
              AND t.transfer_pair_id IS NULL AND t.category_id IS NULL
              AND a.sync_provider = 'enable_banking' AND a.is_archived = 0
              AND (upper(t.payee) LIKE 'VIREMENT %' OR upper(t.payee) LIKE 'VIR %'
                   OR upper(t.payee) LIKE 'SEPA %' OR upper(t.payee) LIKE 'TRANSFER %'
                   OR upper(t.payee) LIKE 'UEBERWEISUNG %' OR upper(t.payee) LIKE 'BONIFICO %'
                   OR upper(t.payee) LIKE 'TRANSFERENCIA %'
                   -- La Banque Postale writes an instant credit transfer as
                   -- "INSTANTANE A <name>" and never uses the word virement,
                   -- so the sweep to a broker read as an ordinary payment and
                   -- was never offered. Only added here, where the app *asks*
                   -- — not to the predicate that drops a row from spending on
                   -- its own, because an instant transfer to a friend is a
                   -- real expense and far more common than the classic kind.
                   OR upper(t.payee) LIKE 'INSTANTANE %')
              -- Money that came straight back. An account that is both the
              -- source and the stop on the way somewhere else shows the sum
              -- leaving and landing within days; nothing left the patrimoine,
              -- so there is nothing to ask about.
              AND NOT EXISTS (
                SELECT 1 FROM transactions r
                WHERE r.account_id = t.account_id AND r.deleted_at IS NULL
                  AND r.id <> t.id AND abs(r.amount + t.amount) < 0.005
                  AND abs(julianday(r.occurred_at) - julianday(t.occurred_at)) <= 5
              )
              -- Already recorded by hand. A bank can take days to deliver a
              -- movement the user entered themselves the moment they made it,
              -- and the paired rows they wrote are the same money. Asking
              -- again would book it twice.
              AND NOT EXISTS (
                SELECT 1 FROM transactions m
                WHERE m.deleted_at IS NULL AND m.transfer_pair_id IS NOT NULL
                  AND abs(m.amount - t.amount) < 0.005
                  AND abs(julianday(m.occurred_at) - julianday(t.occurred_at)) <= 5
              )
            ORDER BY t.occurred_at DESC LIMIT 20
            """
        ).map { LocalLedger.transaction(from: $0) }
    }

    /// The last runs, newest first, with their per-account lines.
    static func syncRuns(_ db: SQLiteDatabase?) throws -> [SyncRun] {
        guard let db else { return [] }
        let rows = try db.query(
            """
            SELECT id, started_at, trigger, status, accounts_total, accounts_ok,
                   tx_inserted, error_summary, duration_ms
            FROM bank_sync_runs ORDER BY started_at DESC LIMIT 30
            """
        )
        return try rows.map { row in
            let id = row.string("id") ?? ""
            let lines = try db.query(
                """
                SELECT id, account_uid, tx_fetched, tx_inserted, tx_error
                FROM bank_sync_account_results WHERE run_id = ?
                """,
                [.text(id)]
            ).map {
                SyncRunAccount(
                    id: $0.string("id") ?? UUID().uuidString,
                    uid: $0.string("account_uid") ?? "?",
                    fetched: $0.int("tx_fetched") ?? 0,
                    inserted: $0.int("tx_inserted") ?? 0,
                    error: $0.string("tx_error")
                )
            }
            return SyncRun(
                id: id,
                startedAt: row.string("started_at") ?? "",
                trigger: row.string("trigger") ?? "manual",
                status: row.string("status") ?? "ok",
                accountsTotal: row.int("accounts_total") ?? 0,
                accountsOk: row.int("accounts_ok") ?? 0,
                inserted: row.int("tx_inserted") ?? 0,
                errorSummary: row.string("error_summary"),
                durationMs: row.int("duration_ms"),
                accounts: lines
            )
        }
    }

    /*
     * The wrapper's own arithmetic, on the device.
     *
     * This is the server's `getPortfolioValuation`, ported: the phone had the
     * banner and no way to fill it — `PortfolioModel` asked over HTTP, and on a
     * device ledger the address is `florin-local://device`, which URLSession
     * cannot open. The request failed, the payload stayed nil, and an
     * investment account showed a total and a list of mechanical "Achat" rows.
     */
    static func portfolio(_ db: SQLiteDatabase, accountId: String) throws -> PortfolioPayload? {
        guard let account = try db.query(
            "SELECT kind, current_balance, market_value FROM accounts WHERE id = ?",
            [.text(accountId)]
        ).first, (account.string("kind") ?? "").hasPrefix("broker") else { return nil }

        let marketValue = account.double("market_value") ?? 0
        let cash = account.double("current_balance") ?? 0
        let costBasis = (try db.scalar(
            "SELECT coalesce(sum(cost_basis), 0) FROM holdings WHERE account_id = ?",
            [.text(accountId)]
        )?.double) ?? 0

        /*
         * Versé: the money moved in from outside, net.
         *
         * A leg counts when it is explicitly paired OR reads as a transfer and
         * carries no category — manual "Transfer from CCP" contributions are
         * routinely unpaired, because the counterpart arrives from the bank
         * days later, and requiring a pair silently dropped real money in.
         * Summing net rather than inbound-only cancels the sweep-backs.
         */
        let verse = (try db.scalar(
            """
            -- Aliased `t`, because the shared transfer predicate names it.
            SELECT coalesce(sum(t.amount), 0) FROM transactions t
            WHERE t.account_id = ? AND t.deleted_at IS NULL AND t.status = 'cleared'
              AND (t.transfer_pair_id IS NOT NULL OR (\(uncategorisedTransfer)))
            """,
            [.text(accountId)]
        )?.double) ?? 0

        let holdings = try db.query(
            """
            SELECT id, label, quantity, cost_basis, last_price, last_price_at,
                   quote_symbol
            FROM holdings WHERE account_id = ? ORDER BY created_at
            """,
            [.text(accountId)]
        ).map { row -> Holding in
            let quantity = row.double("quantity") ?? 0
            let basis = row.double("cost_basis") ?? 0
            let price = row.double("last_price")
            let value = quantity * (price ?? 0)
            let gain = value - basis
            // Two days: a quote older than that describes a market that has
            // opened and closed since, and the figure should say so.
            let pricedAt = Timestamp.parse(row.string("last_price_at"))
            return Holding(
                id: row.string("id") ?? UUID().uuidString,
                label: row.string("label") ?? "",
                quantity: quantity,
                costBasis: round2(basis),
                marketValue: round2(value),
                plusValue: round2(gain),
                plusValuePct: basis > 0 ? gain / basis * 100 : nil,
                lastPrice: price,
                isStale: pricedAt.map { Date().timeIntervalSince($0) > 48 * 3600 } ?? false,
                quoteSymbol: row.string("quote_symbol")
            )
        }

        return PortfolioPayload(
            valuation: PortfolioValuation(
                marketValue: round2(marketValue),
                costBasis: round2(costBasis),
                plusValue: round2(marketValue - costBasis),
                cash: round2(cash),
                verse: round2(verse),
                marche: round2(marketValue + cash - verse)
            ),
            holdings: holdings
        )
    }

    static func readCategories(_ db: SQLiteDatabase) throws -> [Category] {
        try db.query(
            """
            SELECT c.id, c.name, c.emoji, c.is_fixed, g.kind AS group_kind,
                   g.name AS group_name
            FROM categories c
            JOIN category_groups g ON g.id = c.group_id
            WHERE c.is_archived = 0
            ORDER BY g.display_order, c.display_order, c.name
            """
        ).map { row in
            Category(
                id: row.string("id") ?? "",
                name: row.string("name") ?? "",
                emoji: row.string("emoji"),
                groupName: row.string("group_name") ?? "",
                groupKind: row.string("group_kind"),
                isFixed: (row.int("is_fixed") ?? 0) == 1
            )
        }
    }

    // MARK: - Transactions

    /*
     * The day, then the moment Florin learned of the row.
     *
     * Sorting on the whole timestamp looked right and was not: a bank books
     * on a date and sends midnight, a row typed by hand is filed at noon, a
     * card payment carries the hour of the tap. Comparing those three against
     * each other ranks the ledger by how each row arrived rather than by when
     * the money moved — the refund typed in at four o'clock sat above the
     * payment made at seven, and the same afternoon's purchases came out
     * shuffled once the remaining tie fell to a comparison of random
     * identifiers.
     *
     * Within a day, `created_at` is the one honest clock: for a card payment
     * it is the tap, for a row typed in it is the typing, for a bank row it is
     * the sync that brought it. Ordered by it, the list reads like the card's
     * own list of payments. Aperçu and Activité share it — the first fix went
     * into one of them only.
     */
    static let newestFirst = "substr(t.occurred_at, 1, 10) DESC, t.created_at DESC, t.id DESC"

    static func readTransactions(
        _ db: SQLiteDatabase,
        limit: Int,
        offset: Int = 0
    ) throws -> [Transaction] {
        try readTransactions(db, where: "1", limit: limit, offset: offset)
    }

    /*
     * The last operations, not the last rows.
     *
     * "Dernières opérations" asked for the twelve newest rows by date — and a
     * row dated ahead is newer than anything that has actually happened. A
     * ledger with a dozen scheduled payments in it spent all twelve places on
     * things that have not occurred: the section folded them into its one
     * "en prévision" line, as it should, and then had nothing left to show. A
     * Monday morning with seventeen payments due looked like a month in which
     * nothing had been spent.
     *
     * So the list is drawn from what has settled — past, booked, and not
     * waiting on an answer — and the queues come from `readWaiting`, which
     * this filter is the exact complement of. Between them the two cover the
     * ledger once and only once.
     *
     * « Passé » se lit sur la date, plus sur l'attente. Une carte présentée
     * ce matin est une opération du jour : écartée d'ici, elle ne revenait
     * que par `readWaiting`, c'est-à-dire après les douze autres — donc hors
     * de l'écran, et absente du pli « en prévision » qui ne garde que les
     * dates à venir. Elle avait disparu des deux côtés.
     */
    static func readSettled(_ db: SQLiteDatabase, limit: Int) throws -> [Transaction] {
        try readTransactions(
            db,
            where: """
                t.status = 'cleared'
                AND substr(t.occurred_at, 1, 10) <= date('now')
                AND t.needs_review = 0
                """,
            limit: limit
        )
    }

    /*
     * Everything waiting, not only what is among the latest rows.
     *
     * Aperçu built its "en prévision" and "à vérifier" groups out of the
     * twelve most recent operations. The caption counted the whole queue
     * while the group held only the rows that happened to be recent, and its
     * total added up those few. Past twelve, Activité and Aperçu
     * disagreed about the same queue.
     *
     * Capped all the same: a first import can leave a thousand rows to check,
     * and the caption keeps counting them.
     */
    static func readWaiting(_ db: SQLiteDatabase, limit: Int = 200) throws -> [Transaction] {
        try readTransactions(
            db,
            where: """
                t.status <> 'cleared'
                OR substr(t.occurred_at, 1, 10) > date('now')
                OR (t.needs_review = 1 AND substr(t.occurred_at, 1, 10) <= date('now'))
                """,
            limit: limit
        )
    }

    /// Les remboursements attendus, quel que soit leur âge. Une attente vieille
    /// d'un mois est loin derrière la première page de l'Activité.
    static func readAwaitedRefunds(_ db: SQLiteDatabase) throws -> [Transaction] {
        try readTransactions(db, where: LocalWallet.awaitingRefund, limit: 200)
    }

    private static func readTransactions(
        _ db: SQLiteDatabase,
        where filter: String,
        limit: Int,
        offset: Int = 0
    ) throws -> [Transaction] {
        try db.query(
            """
            SELECT t.id, t.occurred_at, t.amount, t.payee, t.memo,
                   c.name AS category_name, c.emoji AS category_emoji,
                   a.name AS account_name, t.transfer_pair_id,
                   t.needs_review, t.is_pending, t.status,
                   t.account_id, t.category_id, t.instalment_plan_id,
                   /*
                    * Le `CASE` n'est pas de la coquetterie, il est la mesure.
                    *
                    * `r.instalment_plan_id = t.instalment_plan_id` ne peut
                    * rien trouver quand la ligne n'a pas d'echeancier — mais
                    * SQLite BALAIE quand meme la table entiere pour le
                    * decouvrir, et presque aucune ligne n'en a. Douze lignes
                    * rendues faisaient vingt-quatre balayages complets de
                    * trois mille cinq cents lignes : MESURE sur l'appareil,
                    * 2 300 ms pour les douze dernieres operations de
                    * l'Apercu, contre 1 ms pour ses voisines. Le `CASE`
                    * court-circuite, l'index fait le reste.
                    */
                   CASE WHEN t.instalment_plan_id IS NULL THEN NULL ELSE
                     (SELECT count(*) FROM transactions r
                       WHERE r.instalment_plan_id = t.instalment_plan_id
                         AND r.deleted_at IS NULL
                         AND r.occurred_at <= t.occurred_at) END AS instalment_rank,
                   CASE WHEN t.instalment_plan_id IS NULL THEN NULL ELSE
                     (SELECT count(*) FROM transactions r
                       WHERE r.instalment_plan_id = t.instalment_plan_id
                         AND r.deleted_at IS NULL) END AS instalment_count,
                   a.kind AS account_kind, t.bank_payee
            FROM transactions t
            LEFT JOIN categories c ON c.id = t.category_id
            LEFT JOIN accounts a ON a.id = t.account_id
            WHERE t.deleted_at IS NULL AND (\(filter))
            ORDER BY \(newestFirst)
            LIMIT ? OFFSET ?
            """,
            [.integer(Int64(limit)), .integer(Int64(offset))]
        ).map { row in
            Transaction(
                id: row.string("id") ?? "",
                date: row.string("occurred_at") ?? "",
                amount: round2(row.double("amount") ?? 0),
                payee: row.string("payee") ?? "",
                memo: row.string("memo"),
                categoryName: row.string("category_name"),
                categoryEmoji: row.string("category_emoji"),
                accountName: row.string("account_name") ?? "",
                isTransfer: !row["transfer_pair_id"].isNull,
                needsReview: row.bool("needs_review"),
                isPending: row.bool("is_pending"),
                isScheduled: row.string("status") == "scheduled",
                accountId: row.string("account_id"),
                categoryId: row.string("category_id"),
                instalmentPlanId: row.string("instalment_plan_id"),
                instalmentRank: row.int("instalment_rank"),
                instalmentCount: row.int("instalment_count"),
                accountKind: row.string("account_kind"),
                bankPayee: row.string("bank_payee"),
                transferPairId: row.string("transfer_pair_id")
            )
        }
    }

    // MARK: - Money over time

    /// Net worth at the end of each of the last twelve months.
    ///
    /*
     * Le patrimoine du jour, écrit plutôt que redéduit demain.
     *
     * Une seule lecture par compte et par jour, la dernière effaçant la
     * précédente : le solde d'un compte change plusieurs fois dans la journée
     * et c'est le dernier état connu qui vaut. Un compte retiré du patrimoine
     * n'est plus relevé, mais ce qu'il a pesé reste écrit — on ne réécrit pas
     * le passé parce qu'on a changé d'avis sur le présent.
     */
    static func recordBalances(_ db: SQLiteDatabase, accounts: [Account]) throws {
        let day = dayFormatter.string(from: Date())
        for account in accounts where account.isIncludedInNetWorth {
            let value = account.isLoan ? -abs(account.debt ?? account.total) : account.total
            try db.run(
                """
                INSERT INTO account_balances (account_id, day, balance) VALUES (?, ?, ?)
                ON CONFLICT(account_id, day) DO UPDATE SET balance = excluded.balance
                  -- Ne rien reecrire quand rien n'a bouge, et ce n'est pas une
                  -- economie d'ecriture : c'est une BOUCLE qu'on coupe.
                  --
                  -- `LedgerStamp` detecte « le grand livre a change » en lisant
                  -- `sqlite3_total_changes`. Ce releve-ci ecrivait un solde par
                  -- compte A CHAQUE lecture de l'Apercu, donc il faisait avancer
                  -- le compteur qui sert a decider s'il faut relire : chaque
                  -- changement d'onglet rechargeait tous les ecrans montes, et
                  -- chaque rechargement reecrivait, et ainsi de suite. Lire
                  -- modifiait la chose qui dit si quelque chose a ete modifie.
                  WHERE balance <> excluded.balance
                """,
                [.text(account.id), .text(day), .real(round2(value))]
            )
        }
    }

    /// Walked backwards from today's balances rather than forwards from zero:
    /// the opening balance a manual user typed is the truth about now, and
    /// history is what the transactions since then say about how we got here.
    /// Summing transactions forwards would show a ledger that starts at nothing
    /// and climbs, which is not what happened.
    /// Le patrimoine jour par jour — net et brut, chacun avec son année à venir.
    ///
    /// Deux séries, plus une seule. La dette est reconstruite à chaque date
    /// passée, donc le trait net plonge plus bas quand il restait davantage à
    /// rembourser, là où le trait brut — les actifs, qui n'ont jamais touché au
    /// prêt — garde son propre chemin. Le bouton de l'en-tête basculait jusqu'ici
    /// entre la même courbe et elle-même.
    static func netWorthSeries(
        _ db: SQLiteDatabase,
        accounts: [Account]
    ) throws -> (net: [PatrimonyPoint], gross: [PatrimonyPoint]) {
        let today = accounts
            .filter(\.isIncludedInNetWorth)
            .reduce(0) { $0 + ($1.isLoan ? -abs($1.debt ?? $1.total) : $1.total) }

        /*
         * A point a day, not a point a month.
         *
         * Twelve monthly points drew a smooth curve that hid every salary and
         * every rent — the shape of the year rather than the shape of the
         * money. The server returns four hundred daily points and the sawtooth
         * *is* the information: you can see the month being lived.
         *
         * Walked backwards from today's balances: what an account holds now is
         * the one figure that is certainly true, and the transactions say how
         * it got there. Summing forwards from zero would draw a ledger that
         * starts at nothing, which is not what happened.
         */
        let moves = try db.query(
            """
            SELECT substr(t.occurred_at, 1, 10) AS day, coalesce(sum(t.amount), 0) AS total
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            LEFT JOIN categories c ON c.id = t.category_id
            LEFT JOIN category_groups g ON g.id = c.group_id
            WHERE t.deleted_at IS NULL AND t.status = 'cleared'
              -- The same exclusions the server applies, for the same reason.
              -- Without them the line grew a vertical spike on 29 June: a 2700
              -- transfer to LIVRET A whose other leg is not a transaction here,
              -- so the day read as 2700 of wealth vanishing and returning. The
              -- server's own comment calls it a phantom step.
              AND t.transfer_pair_id IS NULL
              AND a.is_archived = 0 AND a.is_included_in_net_worth = 1
              AND a.kind <> 'loan'
              -- Pending rows are authorisations, not money that has moved:
              -- the amount can still change and the bank has not booked them.
              -- They stay visible in the lists, marked, and out of every total.
              AND t.is_pending = 0 AND substr(t.occurred_at, 1, 10) <= date('now')
              AND (g.kind IS NULL OR g.kind <> 'adjustment')
            GROUP BY 1 ORDER BY 1
            """
        )
        var byDay: [String: Double] = [:]
        for row in moves {
            guard let day = row.string("day") else { continue }
            byDay[day] = row.double("total") ?? 0
        }

        /*
         * Une ligne livrée, un solde qui ne la connaît pas encore.
         *
         * La banque écrit un virement entrant avant de le comptabiliser, et
         * elle le nomme alors d'après le compte d'arrivée : le libellé est le
         * numéro de compte lui-même. Le solde qu'elle rapporte le même jour,
         * lui, ne le contient pas.
         *
         * Défaire ce jour-là pour atteindre la veille retranchait donc une
         * somme qui n'avait jamais été ajoutée : toute l'histoire d'avant
         * descendait d'un salaire entier, et la courbe finissait sur une
         * falaise verticale le matin de la paie. Le dernier point était juste ;
         * c'est tout le reste qui était faux.
         *
         * ponytail: cinq jours de fenêtre, parce qu'un relevé se comptabilise
         * en un ou deux. Au-delà, un libellé resté en numéro de compte est une
         * vieille ligne que la banque a bel et bien comptée — en écarter une
         * décalerait l'histoire dans l'autre sens. Le jour où un solde dira
         * lui-même ce qu'il ignore, cette fenêtre n'aura plus lieu d'être.
         */
        let numbers = Set(
            try db.query("SELECT iban FROM accounts WHERE iban IS NOT NULL AND iban != ''")
                .compactMap { $0.string("iban") }
                .map(OwnAccounts.squeeze)
                .filter { $0.count >= 15 }
        )
        if !numbers.isEmpty {
            for row in try db.query(
                """
                SELECT substr(t.occurred_at, 1, 10) AS day, t.amount AS amount,
                       t.payee AS payee
                FROM transactions t
                JOIN accounts a ON a.id = t.account_id
                LEFT JOIN categories c ON c.id = t.category_id
                LEFT JOIN category_groups g ON g.id = c.group_id
                WHERE t.deleted_at IS NULL AND t.status = 'cleared'
                  AND t.transfer_pair_id IS NULL
                  AND a.is_archived = 0 AND a.is_included_in_net_worth = 1
                  AND a.kind <> 'loan'
                  AND t.is_pending = 0
                  AND substr(t.occurred_at, 1, 10) <= date('now')
                  AND substr(t.occurred_at, 1, 10) >= date('now', '-5 days')
                  AND (g.kind IS NULL OR g.kind <> 'adjustment')
                  AND length(t.payee) >= 15
                """
            ) {
                guard let day = row.string("day"), let payee = row.string("payee"),
                      OwnAccounts.named(by: payee, among: numbers)
                else { continue }
                byDay[day] = (byDay[day] ?? 0) - (row.double("amount") ?? 0)
            }
        }

        /*
         * Ce que le prêt a rendu, jour par jour.
         *
         * La requête d'au-dessus écarte les comptes de prêt — il le faut, sinon
         * chaque mensualité compterait deux fois dans les actifs. Mais la dette
         * fond pour de vrai, et le patrimoine net le sait : sans cette seconde
         * lecture, l'histoire portait une dette figée à sa valeur du jour et
         * l'année à venir ignorait qu'elle allait continuer de fondre.
         *
         * Les montants sont positifs ici : sur un compte de prêt, un
         * prélèvement de mensualité *réduit* le capital restant.
         *
         * Appariées seulement, comme les compte `readAccounts` : une ligne
         * seule sur un compte de prêt est un frais ou un ajustement, pas une
         * échéance, et le capital restant dû que l'app affiche ne la compte
         * pas. Les deux lectures doivent parler du même tableau.
         */
        let loanMoves = try db.query(
            """
            SELECT substr(t.occurred_at, 1, 10) AS day, coalesce(sum(t.amount), 0) AS total
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            LEFT JOIN categories c ON c.id = t.category_id
            LEFT JOIN category_groups g ON g.id = c.group_id
            WHERE t.deleted_at IS NULL AND t.status = 'cleared'
              AND a.is_archived = 0 AND a.is_included_in_net_worth = 1
              AND a.kind = 'loan' AND t.transfer_pair_id IS NOT NULL
              AND t.is_pending = 0
              AND (g.kind IS NULL OR g.kind <> 'adjustment')
            GROUP BY 1 ORDER BY 1
            """
        )
        var loanByDay: [String: Double] = [:]
        for row in loanMoves {
            guard let day = row.string("day") else { continue }
            loanByDay[day] = row.double("total") ?? 0
        }

        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        guard let earliestText = moves.first?.string("day"),
              let earliest = dayFormatter.date(from: earliestText)
        else {
            let only = [PatrimonyPoint(date: dayFormatter.string(from: now),
                                       balance: round2(today), projected: false)]
            return (net: only, gross: only)
        }

        // Two years at most: beyond that the line is a wall of pixels and the
        // chart has range buttons for the rest.
        let floor = calendar.date(byAdding: .day, value: -730, to: now) ?? earliest
        let start = max(earliest, floor)

        let first = calendar.startOfDay(for: start)

        /*
         * Les jours qu'on a mesurés, et ceux qu'il faut encore déduire.
         *
         * Défaire les opérations une à une suppose que le solde de la banque
         * contient déjà tout ce qu'elle a livré, et c'est faux le jour d'un
         * virement : la ligne arrive avant l'argent. Là où un relevé existe,
         * il remplace la déduction — il n'y a rien à supposer. Ailleurs, la
         * déduction reste la seule chose dont on dispose, et elle part du
         * relevé le plus ancien plutôt que d'aujourd'hui, pour qu'une erreur
         * du jour ne se propage plus à toute l'histoire.
         */
        let measured = try db.query(
            "SELECT day, sum(balance) AS total FROM account_balances GROUP BY day"
        ).reduce(into: [String: Double]()) { out, row in
            guard let day = row.string("day"), day >= dayFormatter.string(from: first),
                  let total = row.double("total") else { return }
            out[day] = total
        }

        let todayLabel = dayFormatter.string(from: now)
        let anchorLabel = measured.keys.min() ?? todayLabel
        let anchorValue = measured[anchorLabel] ?? today
        let anchorDay = calendar.startOfDay(
            for: dayFormatter.date(from: anchorLabel) ?? now
        )

        var earlier: [PatrimonyPoint] = []
        var running = anchorValue
        var cursor = anchorDay
        while cursor > first {
            // Undo this day to reach the one before it.
            running -= byDay[dayFormatter.string(from: cursor)] ?? 0
            guard let previous = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = previous
            earlier.append(PatrimonyPoint(
                date: dayFormatter.string(from: cursor), balance: round2(running), projected: false
            ))
        }

        var later = [PatrimonyPoint(
            date: anchorLabel, balance: round2(anchorValue), projected: false
        )]
        running = anchorValue
        cursor = anchorDay
        let lastDay = calendar.startOfDay(for: now)
        while let next = calendar.date(byAdding: .day, value: 1, to: cursor), next <= lastDay {
            cursor = next
            let label = dayFormatter.string(from: cursor)
            running += byDay[label] ?? 0
            if let known = measured[label] { running = known }
            later.append(PatrimonyPoint(date: label, balance: round2(running), projected: false))
        }

        let net = earlier.reversed() + later

        /*
         * La dette, remontée depuis celle d'aujourd'hui.
         *
         * Le capital restant est la seule valeur certaine, comme pour les
         * soldes : on remonte en lui rajoutant ce que chaque jour a remboursé.
         *
         * Mais une mensualité n'efface pas tout son montant : les intérêts du
         * mois en prennent leur part. Remonter par simple addition donnait donc
         * une dette passée trop lourde, d'autant plus qu'on remontait loin, et
         * le trait brut s'écartait du net d'autant. L'identité d'amortissement
         * remonte
         * d'un cran sans rien supposer : D(avant) × (1 + taux) − mensualité =
         * D(après), donc D(avant) = (D(après) + mensualité) / (1 + taux).
         */
        let debtToday = accounts
            .filter { $0.isIncludedInNetWorth && $0.isLoan }
            .reduce(0) { $0 + abs($1.debt ?? $1.total) }
        let monthlyRate = try loanMonthlyRate(db)
        var debtByDay: [String: Double] = [:]
        var debt = debtToday
        /*
         * On repart de la dernière échéance enregistrée, pas d'aujourd'hui.
         *
         * Le capital restant dû compte les échéances dont la contrepartie
         * existe, quelle que soit leur date — et la banque livre la ligne
         * avant d'être le jour. Partir d'aujourd'hui laissait donc une
         * échéance jamais défaite, et toute l'histoire était basse d'elle,
         * l'écart grossissant à chaque remontée. Les jours d'après aujourd'hui que
         * cette boucle écrit ne sont dessinés nulle part ; ils ne servent qu'à
         * ramener le compteur au bon endroit.
         */
        cursor = loanByDay.keys.max()
            .flatMap { dayFormatter.date(from: $0) }
            .map { max(calendar.startOfDay(for: $0), lastDay) } ?? lastDay
        while cursor >= first {
            let label = dayFormatter.string(from: cursor)
            debtByDay[label] = debt
            if let paid = loanByDay[label], paid != 0 {
                debt = (debt + paid) / (1 + monthlyRate)
            }
            guard let previous = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = previous
        }

        let gross = net.map {
            PatrimonyPoint(
                date: $0.date,
                balance: round2($0.balance + (debtByDay[$0.date] ?? debtToday)),
                projected: false
            )
        }

        let assets = monthlyAverage(of: byDay, now: now, calendar: calendar)
        /*
         * Ce qui fond de la dette compte dans le net, pas dans le brut.
         *
         * La prévision prenait sa pente sur `byDay`, qui écarte les comptes de
         * prêt, et l'accrochait au patrimoine *net* : elle projetait la
         * croissance des seuls actifs sur une grandeur qui contient aussi une
         * dette en train de disparaître, et sous-estimait l'année de toute une
         * mensualité par mois.
         *
         * Le tableau est déroulé mois par mois plutôt que figé sur la première
         * échéance : la part de capital grandit à mesure que les intérêts
         * diminuent, et un prêt qui se solde en cours d'année s'arrête de
         * lui-même au zéro. C'est aussi ce qui remplace un plafond à la main —
         * passé le dernier prélèvement, il n'y a plus rien à rendre.
         */
        let instalment = monthlyAverage(of: loanByDay, now: now, calendar: calendar)
        var remaining = max(0, debtToday)
        // Moyenné sur les mois qu'on dessine, pas sur douze : la pente du
        // trait doit être celle de la période qu'il couvre.
        for _ in 1...forecastMonths {
            remaining = max(0, remaining * (1 + monthlyRate) - instalment)
        }
        let repaid = (max(0, debtToday) - remaining) / Double(forecastMonths)

        /*
         * La tendance passe au milieu des dents, pas sur leur crête.
         *
         * Accrochée au dernier solde, elle héritait du jour qu'on était. Le
         * 28, le salaire vient de tomber : ce point-là est un sommet, et la
         * droite longeait les sommets sur toute la fenêtre — une tendance qui
         * ne décrivait qu'un jour du mois sur trente. Le 10, elle aurait rasé
         * les creux, et personne n'aurait reconnu la même courbe.
         *
         * Le niveau est donc celui qui annule l'erreur moyenne sur la fenêtre
         * dessinée : la droite de pente donnée qui passe par le centre de
         * gravité du nuage. La pente, elle, ne change pas — elle vient
         * toujours des mois complets, pas d'une régression qui ferait un coude
         * au présent.
         *
         * C'est aussi ce qui remplace l'ancien rattrapage des lignes livrées
         * et pas encore comptabilisées : une moyenne sur six mois ne se laisse
         * pas déplacer par le dernier point, quel qu'il soit.
         */
        return (
            net: net + projection(
                from: net.last, monthly: assets + repaid, over: net,
                now: now, calendar: calendar
            ),
            gross: gross + projection(
                from: gross.last, monthly: assets, over: gross,
                now: now, calendar: calendar
            )
        )
    }

    /*
     * Le taux mensuel des prêts, pondéré par le capital emprunté.
     *
     * Résolu depuis capital, mensualité et durée, et non lu dans la colonne :
     * une banque annonce un TAEG et amortit sur le taux débiteur, et les deux
     * ne sont pas le même nombre — la colonne porte le premier. `solveAnnualRate`
     * retrouve le second à quatre décimales, et c'est déjà la méthode de
     * `LocalLoan` pour la dette du jour, qui tombe ainsi au centime du tableau
     * d'amortissement de la banque, échéance après échéance.
     *
     * Avec un seul prêt, ce taux est le sien exactement ; avec plusieurs,
     * celui du portefeuille — approché, mais du bon ordre. Les séparer
     * demanderait une série de dette par compte, et aucune vue n'en montre une.
     */
    private static func loanMonthlyRate(_ db: SQLiteDatabase) throws -> Double {
        var weighted = 0.0
        var borrowed = 0.0
        for row in try db.query(
            """
            SELECT coalesce(loan_original_principal, 0) AS principal,
                   coalesce(loan_interest_rate, 0) AS rate,
                   coalesce(loan_term_months, 0) AS term,
                   coalesce(loan_monthly_payment, 0) AS payment
            FROM accounts
            WHERE kind = 'loan' AND is_archived = 0 AND is_included_in_net_worth = 1
            """
        ) {
            let principal = row.double("principal") ?? 0
            guard principal > 0 else { continue }
            let solved = LocalLoan.solveAnnualRate(
                principal: principal,
                monthlyPayment: row.double("payment") ?? 0,
                termMonths: row.int("term") ?? 0
            )
            weighted += max(0, solved ?? (row.double("rate") ?? 0)) * principal
            borrowed += principal
        }
        guard borrowed > 0 else { return 0 }
        return weighted / borrowed / 12
    }

    /*
     * Ce qu'une mensualité coûte vraiment, posé sur ses deux jambes.
     *
     * Le bandeau « en prévision » somme des montants, et une mensualité y
     * pesait son prélèvement entier, comme une dépense. Elle n'en est pas une :
     * le capital change de poche, seuls les intérêts s'en vont. Le total reste
     * celui du cash — c'est lui qui dit si le compte passe à découvert — et la
     * ligne porte désormais la part réellement perdue.
     *
     * L'échéance se lit à son rang dans l'historique du prêt, pas à sa date :
     * le tableau d'amortissement ne se lit que dans l'ordre, et un mois sans
     * prélèvement suivi d'un mois à deux ne décale rien si l'on compte les
     * lignes. Le taux est résolu depuis le trio capital/mensualité/durée, parce
     * que la colonne du compte porte le TAEG et que le tableau amortit sur le
     * taux débiteur.
     */
    static func withRepaymentSplit(
        _ db: SQLiteDatabase, _ txs: [Transaction]
    ) throws -> [Transaction] {
        let wanted = Set(txs.compactMap {
            $0.isPairedRepayment || $0.isDebtRepayment ? $0.transferPairId : nil
        })
        guard !wanted.isEmpty else { return txs }

        var schedules: [String: [LocalLoan.Row]] = [:]
        var interest: [String: Double] = [:]
        // ponytail: un sous-select par échéance, donc O(n²) sur les seules
        // lignes de prêt — quelques dizaines. À passer en fonction de fenêtre
        // si un prêt sur trente ans s'en plaint.
        for row in try db.query(
            """
            SELECT t.transfer_pair_id AS pair, a.id AS acct,
                   coalesce(a.loan_original_principal, 0) AS principal,
                   coalesce(a.loan_interest_rate, 0) AS rate,
                   coalesce(a.loan_term_months, 0) AS term,
                   coalesce(a.loan_monthly_payment, 0) AS payment,
                   /*
                    * Le rang d'une échéance : les lignes jusqu'à elle, elle
                    * comprise.
                    *
                    * Deux prélèvements du même jour se comptaient l'un
                    * l'autre et prenaient donc le même rang : un mois de
                    * rattrapage — mai sans rien, juin deux fois — voyait la
                    * deuxième échéance porter les intérêts de la troisième,
                    * la ligne de l'échéancier qui lui revenait n'être lue par
                    * personne, et la même part d'intérêts s'afficher deux
                    * fois. L'identifiant tranche l'égalité : il ne dit pas
                    * laquelle des deux fut prélevée la première, mais il
                    * leur donne deux rangs, et c'est tout ce que
                    * l'échéancier demande.
                    */
                   (SELECT count(*) FROM transactions x
                    WHERE x.account_id = t.account_id
                      AND x.transfer_pair_id IS NOT NULL AND x.deleted_at IS NULL
                      AND (x.occurred_at < t.occurred_at
                           OR (x.occurred_at = t.occurred_at AND x.id <= t.id))) AS rank
            FROM transactions t JOIN accounts a ON a.id = t.account_id
            WHERE a.kind = 'loan' AND t.transfer_pair_id IS NOT NULL
              AND t.deleted_at IS NULL
            """
        ) {
            guard let pair = row.string("pair"), wanted.contains(pair),
                  let acct = row.string("acct"),
                  let rank = row.int("rank"), rank > 0
            else { continue }
            let principal = row.double("principal") ?? 0
            let payment = row.double("payment") ?? 0
            let term = row.int("term") ?? 0
            guard principal > 0, payment > 0 else { continue }
            if schedules[acct] == nil {
                let annual = LocalLoan.solveAnnualRate(
                    principal: principal, monthlyPayment: payment, termMonths: term
                ) ?? (row.double("rate") ?? 0)
                schedules[acct] = LocalLoan.schedule(
                    LocalLoan.Inputs(
                        principal: principal, annualRate: annual,
                        termMonths: term, monthlyPayment: payment
                    ),
                    finalMonth: term
                )
            }
            guard let schedule = schedules[acct], rank <= schedule.count else { continue }
            interest[pair] = schedule[rank - 1].interest
        }

        return txs.map { tx in
            guard let pair = tx.transferPairId, let share = interest[pair] else { return tx }
            var out = tx
            out.repaymentInterest = share
            return out
        }
    }

    /*
     * La marge d'un mois moyen, sur les mois complets que le trait couvre.
     *
     * Mois complets seulement : le mois en cours a ses dépenses passées et son
     * salaire à venir, et le compter tirerait la moyenne vers le bas pour la
     * seule raison qu'on est le 28.
     *
     * Autant de mois derrière que la prévision en montre devant, et pas douze :
     * une pente moyennée sur un an prétendait décrire six mois qu'elle n'avait
     * pas regardés. Qu'on ait économisé plus au premier semestre qu'au second
     * suffit à ce que la droite parte au-dessus de la courbe qu'elle prolonge
     * — et le graphique les montre côte à côte, donc l'écart se voit.
     *
     * Les mois creux comptent pour zéro, mais seulement à partir du premier qui
     * porte un mouvement. Un mois d'avant l'historique diluerait la moyenne
     * autant de fois qu'il manque de mois ; un mois vide *dans* l'historique est
     * un vrai mois à zéro, et l'écarter fait l'erreur inverse. La mensualité de
     * prêt le montre en clair : juin porte deux prélèvements parce que mai n'en
     * a reçu aucun, et ne moyenner que les mois servis donnait cent quarante-huit
     * euros par mois là où le prêt en rend cent trente-cinq quatre-vingt-onze.
     */
    private static func monthlyAverage(
        of byDay: [String: Double], now: Date, calendar: Calendar
    ) -> Double {
        var totals: [Double] = []
        var started = false
        // Du plus ancien au plus récent, pour savoir où l'histoire commence.
        for offset in (1...forecastMonths).reversed() {
            guard let date = calendar.date(byAdding: .month, value: -offset, to: now)
            else { continue }
            let label = monthFormatter.string(from: date)
            let moved = byDay.filter { $0.key.hasPrefix(label) }
            if moved.isEmpty, !started { continue }
            started = true
            totals.append(moved.values.reduce(0, +))
        }
        guard !totals.isEmpty else { return 0 }
        return totals.reduce(0, +) / Double(totals.count)
    }

    /*
     * L'année à venir, à ce rythme-là.
     *
     * Étalée jour par jour, pas en marches mensuelles : la moyenne ne sait pas
     * quel jour tombe le loyer, et dessiner un escalier donnerait à une moyenne
     * la précision d'un calendrier qu'elle n'a pas. Le trait qui en sort est
     * donc une droite, et c'est honnête — une droite dit « voilà le rythme »
     * sans prétendre connaître les secousses.
     */
    /// Six mois devant, autant que la fenêtre de gauche en montre derrière.
    /// Une droite tirée sur un an disait surtout la confiance qu'on lui
    /// accordait ; à six mois, les deux moitiés du graphique se répondent.
    static let forecastMonths = 6

    /// Les jours que la prévision dessine. Une seule définition, pour
    /// que l'horizon ne se dise pas différemment au test et au tracé —
    /// il est passé de douze mois à six sans que personne le voie.
    static var forecastDays: Int { forecastMonths * 61 / 2 }  // 30,5 jours par mois

    /*
     * Le niveau d'aujourd'hui selon la tendance, pas selon le jour qu'on est.
     *
     * Pente imposée, ordonnée ajustée : exactement l'ordonnée des moindres
     * carrés quand la pente est fixée, c'est-à-dire la droite qui passe par la
     * moyenne de la fenêtre. Les dents de scie s'annulent, et la droite dit le
     * rythme au lieu de dire un jour du mois.
     *
     * La fenêtre est celle que la prévision couvre devant, pour que les deux
     * moitiés du graphique parlent de la même période.
     */
    private static func centred(
        _ measured: [PatrimonyPoint], slopePerDay: Double, now: Date, calendar: Calendar
    ) -> Double? {
        guard let start = calendar.date(byAdding: .month, value: -forecastMonths, to: now)
        else { return nil }
        let today = calendar.startOfDay(for: now)
        let window = measured.filter { $0.day >= start }
        guard window.count >= 2 else { return nil }
        let count = Double(window.count)
        let meanBalance = window.reduce(0) { $0 + $1.balance } / count
        // Comptés depuis aujourd'hui : la moyenne est négative, et la remonter
        // à zéro donne le niveau d'aujourd'hui.
        let meanOffset = window.reduce(0.0) {
            $0 + $1.day.timeIntervalSince(today) / 86_400
        } / count
        return round2(meanBalance - slopePerDay * meanOffset)
    }

    private static func projection(
        from anchor: PatrimonyPoint?, monthly: Double, over measured: [PatrimonyPoint],
        now: Date, calendar: Calendar
    ) -> [PatrimonyPoint] {
        guard let anchor, monthly != 0 else { return [] }
        let daily = monthly / 30.44
        var value = centred(measured, slopePerDay: daily, now: now, calendar: calendar)
            ?? anchor.balance
        var day = calendar.startOfDay(for: now)
        var points: [PatrimonyPoint] = []
        for _ in 1...forecastDays {
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
            value += daily
            points.append(PatrimonyPoint(
                date: dayFormatter.string(from: day), balance: round2(value), projected: true
            ))
        }
        return points
    }

    // MARK: - This month

    /// Anything smaller than this is not somebody's salary.
    private static let salaryMinAmount = 500.0

    /*
     * The ceiling is the salary, and the salary is the *recurring* one.
     *
     * This ranking is not a detail. On the server it once picked the category
     * of the single most recent income over 500, which let a one-off 500 EUR
     * cheque booked to a side-income category outrank the monthly wage
     * and collapse the whole month's margin. Distinct months with a hit is the
     * discriminator; the total is the tie-break for someone with one month of
     * history. Only income-kind categories qualify, or a large inbound
     * transfer booked as an adjustment becomes "salary" and fakes the month.
     */
    static func salaryCategory(_ db: SQLiteDatabase) throws -> (id: String, name: String)? {
        let since = Self.dayFormatter.string(
            from: Calendar(identifier: .gregorian)
                .date(byAdding: .day, value: -90, to: Date()) ?? Date()
        )
        let rows = try db.query(
            """
            SELECT t.category_id AS id, c.name AS name
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            JOIN categories c ON c.id = t.category_id
            JOIN category_groups g ON g.id = c.group_id
            WHERE t.deleted_at IS NULL AND t.status = 'cleared'
              AND t.occurred_at >= ? AND t.amount >= ?
              AND t.transfer_pair_id IS NULL
              AND a.is_archived = 0 AND g.kind = 'income'
            GROUP BY t.category_id, c.name
            ORDER BY count(DISTINCT substr(t.occurred_at, 1, 7)) DESC,
                     coalesce(sum(t.amount), 0) DESC,
                     max(t.occurred_at) DESC
            LIMIT 1
            """,
            [.text(since), .real(salaryMinAmount)]
        )
        guard let row = rows.first, let id = row.string("id"), let name = row.string("name")
        else { return nil }
        return (id, name)
    }

    static func leftToSpend(_ db: SQLiteDatabase) throws -> LeftToSpend {
        let month = Self.monthFormatter.string(from: Date())
        let salary = try salaryCategory(db)

        var income = 0.0
        if let salary {
            /*
             * This month's salary, or the last month that saw one.
             *
             * Early in the month nothing has landed yet — wages arrive on the
             * 25th to 28th — and a ceiling of zero would tell someone they have
             * nothing to spend on the 3rd. Falling back to the most recent
             * month that did see a hit keeps the figure meaningful.
             */
            let rows = try db.query(
                """
                SELECT substr(t.occurred_at, 1, 7) AS month,
                       coalesce(sum(t.amount), 0) AS total
                FROM transactions t
                JOIN accounts a ON a.id = t.account_id
                WHERE t.deleted_at IS NULL AND t.status = 'cleared'
                  AND t.category_id = ? AND t.amount > 0
                  AND t.transfer_pair_id IS NULL AND a.is_archived = 0
                GROUP BY 1 ORDER BY 1 DESC
                """,
                [.text(salary.id)]
            )
            let current = rows.first { $0.string("month") == month }
            income = (current ?? rows.first)?.double("total") ?? 0
        }

        /*
         * Everything that came in, not only the paycheck.
         *
         * The ceiling was the salary category alone, so a month's other income
         * — a refund, a gift, side work, anything filed under a second income
         * category — did not exist for "left to spend" or the projected
         * margin. On this ledger that discarded 1 176 € across six months and
         * made every month read poorer than it was.
         *
         * The salary keeps its own treatment because of when it lands: early
         * in the month, with the payslip still a fortnight away, a ceiling of
         * zero would say there is nothing to spend, so it falls back to the
         * last month that saw one. The rest is simply this month's.
         */
        income += try db.scalar(
            """
            SELECT coalesce(sum(t.amount), 0)
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            JOIN categories c ON c.id = t.category_id
            JOIN category_groups g ON g.id = c.group_id
            WHERE t.deleted_at IS NULL AND t.status = 'cleared' AND t.is_pending = 0
              AND substr(t.occurred_at, 1, 10) <= date('now')
              AND substr(t.occurred_at, 1, 7) = ?
              AND g.kind = 'income' AND t.amount > 0
              AND t.transfer_pair_id IS NULL AND a.is_archived = 0
              AND (? IS NULL OR t.category_id <> ?)
            """,
            [
                .text(month),
                salary.map { SQLiteValue.text($0.id) } ?? .null,
                salary.map { SQLiteValue.text($0.id) } ?? .null,
            ]
        )?.double ?? 0

        // Gross, so "spent so far" reads what actually went out and a single
        // reimbursement cannot zero it early in the month.
        let spent = try sum(db, month: month, kind: "expense", includePending: true)
        let fixed = try sum(db, month: month, kind: "expense", fixedOnly: true, includePending: true)

        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        let days = calendar.range(of: .day, in: .month, for: now)?.count ?? 30
        let elapsed = calendar.component(.day, from: now)
        let remaining = max(0, days - elapsed)
        // Net des remboursements reçus : sinon le mois affiche −14 € à côté
        // d'une marge projetée de +594 €, et le rouge est faux.
        let netWithPending = try netBurn(db, month: month, upto: nil, includePending: true)
        let left = income - netWithPending

        /*
         * The same figure, one month back, cut at the same day.
         *
         * Comparing two months at the same date is the obvious way to ask "am
         * I saving more than last month", and doing it naively is wrong: the
         * salary lands on a drifting date, so on the 28th one month has been
         * paid and the other has not. Measured that way this ledger read
         * +298 € for August against −2 656 € for July, whose payslip came on
         * the 29th.
         *
         * Counting the month's salary whether or not it had landed by that day
         * removes the artefact: +499, +451, +226, +106, +415, +343, +298 over
         * seven months, every one of them a figure worth reading.
         */
        let previous = try Self.savedPrevMonthToDate(db, salaryId: salary?.id)
        // Saving is income minus spending NET of reimbursements — a refund
        // really does put money back.
        let netSpent = try netBurn(db, month: month, upto: nil)
        let kept = round2(income - netSpent)

        return LeftToSpend(
            salaryCategoryName: salary?.name,
            monthIncome: round2(income),
            monthSpent: round2(spent),
            monthSpentFixed: round2(fixed),
            expectedMonthlySpend: try burnAverage(db, months: 6),
            expectedMonthlyFixed: try burnAverage(db, months: 6, fixedOnly: true),
            // What a usual month gives back. Gross minus net over the same six
            // months is exactly the reimbursements; the forecast projects them
            // instead of counting only the ones already banked.
            expectedMonthlyRefunds: try refundAverage(db, months: 6),
            monthRefunds: round2(max(0, spent - netWithPending)),
            savedThisMonthToDate: kept,
            savedPrevMonthToDate: previous,
            leftToSpend: round2(left),
            dailyAvgSpent: elapsed > 0 ? round2(spent / Double(elapsed)) : 0,
            dailyBudgetRemaining: salary != nil && remaining > 0
                ? round2(left / Double(remaining))
                : nil,
            daysElapsed: elapsed,
            daysRemaining: remaining
        )
    }

    /*
     * Complete calendar months only.
     *
     * The month in progress skews the ratio hard in whichever direction payday
     * falls: its spending is already booked while a salary paid on the 25th is
     * not. On real data that read −3% over three months against +6% and +17%
     * over six and twelve, where the same broken month is diluted.
     */
    static func savingsRates(_ db: SQLiteDatabase) throws -> SavingsRates {
        func rate(months: Int) throws -> Double? {
            let calendar = Calendar(identifier: .gregorian)
            let now = Date()
            guard let firstDay = calendar.date(byAdding: .month, value: -months, to: now),
                  let start = calendar.date(
                      from: calendar.dateComponents([.year, .month], from: firstDay)
                  ),
                  let lastMonth = calendar.date(byAdding: .month, value: -1, to: now),
                  let end = endOfMonth(lastMonth, calendar: calendar)
            else { return nil }

            let rows = try db.query(
                """
                SELECT
                  coalesce(sum(CASE WHEN g.kind = 'income' THEN t.amount ELSE 0 END), 0) AS income,
                  coalesce(sum(CASE WHEN g.kind = 'expense' THEN t.amount ELSE 0 END), 0) AS net
                FROM transactions t
                JOIN accounts a ON a.id = t.account_id
                LEFT JOIN categories c ON c.id = t.category_id
                LEFT JOIN category_groups g ON g.id = c.group_id
                WHERE t.deleted_at IS NULL AND t.status = 'cleared' AND t.is_pending = 0 AND substr(t.occurred_at, 1, 10) <= date('now')
                  AND t.occurred_at >= ? AND t.occurred_at <= ?
                  AND t.transfer_pair_id IS NULL AND a.is_archived = 0
                """,
                [
                    .text(Self.dayFormatter.string(from: start)),
                    .text(Self.dayFormatter.string(from: end) + "T23:59:59Z"),
                ]
            )
            let income = rows.first?.double("income") ?? 0
            // Net the categorised expense groups rather than only the negatives:
            // a positive booked into an expense category — a friend repaying
            // their share — offsets that category's outflow. Counting only
            // negatives inflated expenses and crushed the rate.
            let net = rows.first?.double("net") ?? 0
            guard income > 0 else { return nil }
            return round2(((income + net) / income) * 100)
        }

        return SavingsRates(
            threeMonth: try rate(months: 3),
            sixMonth: try rate(months: 6),
            twelveMonth: try rate(months: 12)
        )
    }

    static func burn(
        _ db: SQLiteDatabase, monthsBack: Int, fixedOnly: Bool = false
    ) throws -> Double {
        let calendar = Calendar(identifier: .gregorian)
        guard let date = calendar.date(byAdding: .month, value: -monthsBack, to: Date())
        else { return 0 }
        return round2(try sum(
            db, month: Self.monthFormatter.string(from: date),
            kind: "expense", fixedOnly: fixedOnly
        ))
    }

    /// Complete months only — the month in progress has its spending booked but
    /// not its income, and averaging it in drags the figure down for no reason
    /// other than the date.
    /// Complete months only — the current one is the thing this average
    /// exists to stand in for.
    /// The average monthly reimbursement over complete months: what a month
    /// spends gross, less what it costs net.
    static func refundAverage(_ db: SQLiteDatabase, months: Int) throws -> Double {
        let calendar = Calendar(identifier: .gregorian)
        var total = 0.0
        for offset in 1...months {
            guard let date = calendar.date(byAdding: .month, value: -offset, to: Date())
            else { continue }
            let month = Self.monthFormatter.string(from: date)
            let gross = try sum(db, month: month, kind: "expense")
            let net = try netBurn(db, month: month, upto: nil)
            total += max(0, gross - net)
        }
        return round2(total / Double(months))
    }

    static func burnAverage(
        _ db: SQLiteDatabase, months: Int, fixedOnly: Bool = false
    ) throws -> Double {
        var total = 0.0
        for offset in 1...months {
            total += try burn(db, monthsBack: offset, fixedOnly: fixedOnly)
        }
        return round2(total / Double(months))
    }

    /*
     * What went out this month, the way the server counts it.
     *
     * This joined categories INNER and summed every amount, which quietly
     * changed the figure in two ways the comment above it claimed it did not.
     *
     * Uncategorised debits vanished entirely — an inner join drops them —
     * although they are money that left. And positive rows inside expense
     * categories netted off the total, so a refund erased the spending it was
     * refunding: on a real month the phone read 1 974 € where the server read
     * 2 400 €, and every figure built on it — the forecast, the projected
     * margin, what is left to spend — was 426 € too kind.
     *
     * Gross means outflows only. Refunds show up where they belong, in the
     * net figures, not by rewriting what a month cost.
     *
     * `fixedOnly` keeps the net convention the server uses for it, since only
     * a categorised row can be marked fixed and refunds against a bill really
     * do reduce that bill.
     *
     * Une carte en attente compte. Le filtre « comptabilisé » la mettait
     * dehors, et le mois paraissait moins dépensier qu'il ne l'était tant que
     * la banque n'avait pas écrit la ligne — alors que la somme, elle, est
     * déjà retenue sur le compte. C'est aussi ce que fait le calendrier
     * depuis toujours (`LocalDay.spent`), et les deux écrans se
     * contredisaient. `status = 'cleared'` reste : une prévision saisie à la
     * main ou devinée du Wallet n'est pas une dépense, et la date du jour
     * borne toujours ce qui est passé.
     */
    /*
     * `includePending` : compter aussi ce que la carte a déjà payé et que la
     * banque n'a pas encore comptabilisé.
     *
     * Le 2 novembre l'écran disait « Quotidien 0 € » alors que quatre
     * paiements du mois étaient faits : la banque comptabilise une carte en
     * un à trois jours ouvrés, et un pont de Toussaint allonge ça à cinq. Le
     * mois en cours lisait donc zéro pendant que l'argent était parti, et le
     * « reste à vivre » annonçait plus qu'il n'en restait — la mauvaise
     * direction pour un chiffre sur lequel on décide quoi dépenser.
     *
     * Seulement les lignes DATÉES AU PASSÉ, et seulement pour le mois en
     * cours. Les échéances à venir du mois (un abonnement du 29) sont déjà
     * écartées par la clause de date et appartiennent à « Fin de mois ». Les
     * mois complets gardent leur lecture stricte : les moyennes et la
     * comparaison avec le mois dernier ne doivent pas changer de définition
     * en cours de route.
     *
     * Le double compte, lui, est tenu ailleurs : quand la banque comptabilise,
     * `LocalWallet.settle` retire la tape. Vérifié sur ce grand livre — aucune
     * ligne bancaire ne faisait face à une tape en attente.
     */
    private static func sum(
        _ db: SQLiteDatabase,
        month: String,
        kind: String,
        fixedOnly: Bool = false,
        includePending: Bool = false
    ) throws -> Double {
        guard kind == "expense" else {
            let value = try db.scalar(
                """
                SELECT coalesce(sum(t.amount), 0)
                FROM transactions t
                JOIN accounts a ON a.id = t.account_id
                JOIN categories c ON c.id = t.category_id
                JOIN category_groups g ON g.id = c.group_id
                WHERE t.deleted_at IS NULL AND t.status = 'cleared' AND t.is_pending = 0
                  AND substr(t.occurred_at, 1, 10) <= date('now')
                  AND substr(t.occurred_at, 1, 7) = ? AND g.kind = ?
                  AND t.transfer_pair_id IS NULL AND a.is_archived = 0
                """,
                [.text(month), .text(kind)]
            )?.double ?? 0
            return value
        }

        let amount = fixedOnly ? Self.netBurnCase : Self.grossBurnCase
        let fixedClause = fixedOnly ? "AND c.is_fixed = 1" : ""
        let settled = includePending
            ? "(t.status = 'cleared' OR (t.status = 'scheduled' AND t.is_pending = 1))"
            : "t.status = 'cleared'"
        let value = try db.scalar(
            """
            SELECT coalesce(sum(\(amount)), 0)
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            LEFT JOIN categories c ON c.id = t.category_id
            LEFT JOIN category_groups g ON g.id = c.group_id
            WHERE t.deleted_at IS NULL AND \(settled)
              AND substr(t.occurred_at, 1, 10) <= date('now')
              AND substr(t.occurred_at, 1, 7) = ?
              AND t.transfer_pair_id IS NULL AND a.is_archived = 0 \(fixedClause)
            """,
            [.text(month)]
        )?.double ?? 0
        // A month that took in more than it spent has burnt nothing, not a
        // negative amount.
        return value >= 0 ? 0 : abs(value)
    }

    /*
     * Money that left, ignoring refunds. An uncategorised debit still counts —
     * it is money gone, whatever it was for — unless it looks like a transfer
     * between the user's own accounts, which is money moved, not spent.
     */
    private static let grossBurnCase = """
        CASE
          WHEN \(uncategorisedTransfer) THEN 0
          WHEN t.amount < 0 AND (g.kind IS NULL OR g.kind = 'expense') THEN t.amount
          ELSE 0
        END
        """

    /// The same, with refunds inside expense categories netted back off.
    private static let netBurnCase = """
        CASE
          WHEN \(uncategorisedTransfer) THEN 0
          WHEN t.amount < 0 AND (g.kind IS NULL OR g.kind = 'expense') THEN t.amount
          WHEN t.amount > 0 AND g.kind = 'expense' THEN t.amount
          ELSE 0
        END
        """

    /*
     * An outgoing transfer nobody has classified.
     *
     * Banks label a self-transfer differently per country and language, so the
     * server matches a list of prefixes; the same list, kept in step. Only
     * uncategorised rows are caught — filing one under a real category is the
     * user overriding the guess, and that has to win.
     */
    private static let uncategorisedTransfer = """
        ((upper(t.payee) LIKE 'VIREMENT %' OR upper(t.payee) LIKE 'VIR %'
          OR upper(t.payee) LIKE 'UBERWEISUNG %' OR upper(t.payee) LIKE 'UEBERWEISUNG %'
          OR upper(t.payee) LIKE 'TRANSFER %' OR upper(t.payee) LIKE 'TRANSFERENCIA %'
          OR upper(t.payee) LIKE 'BONIFICO %' OR upper(t.payee) LIKE 'SEPA %')
         AND t.category_id IS NULL)
        """

    static func allocation(_ accounts: [Account]) -> Allocation {
        var cash = 0.0
        var invested = 0.0
        var loans = 0.0
        for account in accounts where account.isIncludedInNetWorth {
            switch account.kind {
            case "loan": loans += abs(account.debt ?? account.total)
            case "broker_portfolio": invested += account.total
            default: cash += account.total
            }
        }
        return Allocation(cash: round2(cash), invested: round2(invested), loans: round2(loans))
    }

    // MARK: - Bits

    static func strings(for locale: String) throws -> [String: String] {
        guard let url = Bundle.main.url(forResource: "Strings", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let all = try? JSONDecoder().decode([String: [String: String]].self, from: data)
        else { return [:] }
        return all[locale] ?? all["en"] ?? [:]
    }

    static func shortLocale(_ locale: String) -> String {
        let lower = locale.lowercased()
        for candidate in ["fr", "nl", "it", "es", "ca", "de", "pt", "tr"] where lower.hasPrefix(candidate) { return candidate }
        return "en"
    }

    /// The last point on or before `daysBack` days ago — the series can have
    /// gaps, and the nearest earlier day is the honest comparison.
    static func point(in series: [PatrimonyPoint], daysBack: Int) -> PatrimonyPoint? {
        let calendar = Calendar(identifier: .gregorian)
        guard let target = calendar.date(byAdding: .day, value: -daysBack, to: Date())
        else { return series.first }
        let label = dayFormatter.string(from: target)
        return series.last { $0.date <= label } ?? series.first
    }

    private static func endOfMonth(_ date: Date, calendar: Calendar) -> Date? {
        guard let start = calendar.date(
            from: calendar.dateComponents([.year, .month], from: date)
        ) else { return nil }
        return calendar.date(byAdding: DateComponents(month: 1, day: -1), to: start)
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }

    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}
