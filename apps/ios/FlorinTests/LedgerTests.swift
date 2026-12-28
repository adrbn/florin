import Foundation
import Testing
import UIKit
@testable import Florin

/*
 * The device's own arithmetic, tested where it runs.
 *
 * 266 tests cover the web and the desktop; the phone had none, and the phone is
 * where the ledger actually lives. Two things shipped broken this week for
 * exactly that reason — an export no reader could open, and a recursive
 * initialiser that took the process down on the first import — and both were
 * found by hand-built harnesses that were thrown away afterwards. These are
 * those harnesses, kept.
 */

// MARK: - Reading statements

@Suite("Import")
struct ImportTests {
    private func rows(_ text: String, _ file: String = "releve.csv") throws -> [LocalImport.Row] {
        try LocalImport.parse(data: Data(text.utf8), fileName: file).rows
    }

    @Test("a French export: semicolons, comma decimals, spaced thousands")
    func french() throws {
        let parsed = try rows("""
        Date;Libellé;Montant
        28/08/2026;VIREMENT INSTANTANE CREDIT;13,00
        27/08/2026;ACHAT CB BOULANGERIE DU PARC;-4,50
        27/08/2026;VIREMENT SALAIRE EMPLOYEUR;2 500,00
        """)
        #expect(parsed.count == 3)
        #expect(parsed[0].day == "2026-08-28")
        #expect(parsed[0].amount == 13.00)
        #expect(parsed[2].amount == 2500.00)
    }

    @Test("separate debit and credit columns become one signed amount")
    func debitCredit() throws {
        let parsed = try rows("""
        Date opération;Libellé;Débit;Crédit
        15/07/2026;VERSEMENT LEP;;2 000,00
        02/08/2026;RETRAIT;150,50;
        """)
        #expect(parsed.map(\.amount) == [2000.00, -150.50])
    }

    @Test("a label containing the delimiter survives its quotes")
    func quoted() throws {
        let parsed = try rows("""
        Date;Libellé;Montant
        16/08/2026;"CARREFOUR MARKET; PARIS 11";-42,49
        """)
        #expect(parsed.count == 1)
        #expect(parsed[0].payee == "CARREFOUR MARKET; PARIS 11")
    }

    @Test("OFX in the unclosed-tag dialect most French banks emit")
    func ofx() throws {
        let parsed = try rows("""
        <OFX><BANKTRANLIST>
        <STMTTRN><TRNTYPE>DEBIT<DTPOSTED>20260817<TRNAMT>-33.98<NAME>DECATHLON
        <STMTTRN><TRNTYPE>CREDIT<DTPOSTED>20260828<TRNAMT>13.00<NAME>VIREMENT RECU
        </BANKTRANLIST></OFX>
        """, "releve.ofx")
        #expect(parsed.count == 2)
        #expect(parsed[0].day == "2026-08-17")
        #expect(parsed[1].amount == 13.00)
    }

    @Test("a lone date is read day-first, and an impossible one is refused")
    func dates() {
        #expect(LocalImport.date(from: "03/04/2026") == "2026-04-03")
        #expect(LocalImport.date(from: "13/04/2026") == "2026-04-13")
        #expect(LocalImport.date(from: "04/13/2026") == nil)
        #expect(LocalImport.date(from: "2026-08-28") == "2026-08-28")
        #expect(LocalImport.date(from: "20260828") == "2026-08-28")
    }

    @Test("the file decides which way round its dates are")
    func dateOrder() {
        #expect(LocalImport.order(of: ["03/04/2026", "28/08/2026"]) == .dayFirst)
        #expect(LocalImport.order(of: ["04/13/2026", "01/02/2026"]) == .monthFirst)
        // Everything under thirteen: nothing can tell, and it says so.
        #expect(LocalImport.order(of: ["03/04/2026", "01/02/2026"]) == .ambiguous)
        // The calendar refutes what the ">12" test alone would accept: there is
        // no thirty-first of February either way round.
        #expect(LocalImport.order(of: ["31/02/2026"]) == .inconsistent)
        // A statement reopened in Excel: some rows swapped, some left alone.
        #expect(LocalImport.order(of: ["28/08/2026", "04/13/2026"]) == .inconsistent)
    }

    @Test("two digits are a year in the past, not in 2099")
    func century() {
        #expect(LocalImport.century(26) == 2026)
        #expect(LocalImport.century(99) == 1999)
        #expect(LocalImport.century(2026) == 2026)
    }

    @Test("a row whose date will not read is counted, not quietly dropped")
    func rejected() throws {
        let parsed = try LocalImport.parse(
            data: Data("""
            Date;Libellé;Montant
            28/08/2026;VIREMENT;13,00
            pas-une-date;QUELQUE CHOSE;-4,50
            """.utf8),
            fileName: "releve.csv"
        )
        #expect(parsed.rows.count == 1)
        #expect(parsed.rejected == 1)
    }

    @Test("an American export is read the American way, not silently reversed")
    func american() throws {
        let parsed = try LocalImport.parse(
            data: Data("""
            Date,Description,Amount
            04/13/2026,Whole Foods,-52.10
            04/02/2026,Paycheck,2100.00
            """.utf8),
            fileName: "export.csv"
        )
        #expect(parsed.order == .monthFirst)
        // Without the file-wide decision this second row became 4 February.
        #expect(parsed.rows.map(\.day) == ["2026-04-13", "2026-04-02"])
    }

    @Test("a statement that opens with its account number still reads")
    func preamble() throws {
        // What a French bank actually sends: three lines that are not a table.
        let parsed = try rows("""
        Compte;N°0000000X000
        Solde au 28/08/2026;1 234,56
        Période;du 01/08/2026 au 28/08/2026

        Date;Libellé;Montant
        28/08/2026;VIREMENT INSTANTANE CREDIT;13,00
        27/08/2026;ACHAT CB BOULANGERIE DU PARC;-4,50
        """)
        #expect(parsed.count == 2)
        #expect(parsed[0].payee == "VIREMENT INSTANTANE CREDIT")
    }

    @Test("French numbers, including a trailing minus and a thin space")
    func numbers() {
        #expect(LocalImport.number("1 234,56") == 1234.56)
        #expect(LocalImport.number("-1.234,56") == -1234.56)
        #expect(LocalImport.number("42,49-") == -42.49)
        #expect(LocalImport.number("\u{202F}2 500,00") == 2500.00)
        #expect(LocalImport.number("") == nil)
    }

    @Test("an English number is not divided by a thousand")
    func englishNumbers() {
        // The first rule read the comma as decimal wherever it appeared, so
        // 1,234.56 came back as 1.23456 — every amount in a British or American
        // statement silently a thousandth of itself.
        #expect(LocalImport.number("1,234.56") == 1234.56)
        #expect(LocalImport.number("12,345.67") == 12345.67)
        #expect(LocalImport.number("-1,234.56") == -1234.56)
        // Three digits after the separator group thousands; one or two divide.
        #expect(LocalImport.number("1,234") == 1234)
        #expect(LocalImport.number("1.234") == 1234)
        #expect(LocalImport.number("1,23") == 1.23)
        #expect(LocalImport.number("1.23") == 1.23)
        // And the continental forms still read the continental way.
        #expect(LocalImport.number("1.234,56") == 1234.56)
        #expect(LocalImport.number("1 234,56") == 1234.56)
    }

    /*
     * Real header rows, taken from real exports.
     *
     * Four of the biggest French banks open a statement with an account number,
     * a balance and a period before the columns start, and La Banque Postale's
     * preamble contains a line that itself begins "Date" — which is why finding
     * the table takes two roles and not one.
     */
    @Test("La Banque Postale, whose preamble names a date three lines early")
    func banquePostale() throws {
        let parsed = try rows("""
        Numéro Compte    ;05345678900
        Type             ;CCP
        Compte tenu en   ;EUROS
        Date             ;01/01/2015
        Solde (EUROS)    ;1 234,56
        Solde (FRANCS)   ;8 098,45

        Date;Libellé;Montant(EUROS);Montant(FRANCS)
        28/08/2026;VIREMENT INSTANTANE CREDIT;13,00;85,27
        27/08/2026;ACHAT CB BOULANGERIE DU PARC;-4,50;-29,52
        """)
        #expect(parsed.count == 2)
        #expect(parsed[0].amount == 13.00)
    }

    @Test("Crédit Agricole: a download line, then débit and crédit columns")
    func creditAgricole() throws {
        let parsed = try rows("""
        Téléchargement du  19/03/2026;
        Date;Date valeur;Libellé;Débit Euros;Crédit Euros;
        15/03/2026;15/03/2026;VIREMENT SALAIRE;;2 500,00;
        16/03/2026;16/03/2026;CARTE INTERMARCHE;77,77;;
        """)
        #expect(parsed.map(\.amount) == [2500.00, -77.77])
    }

    @Test("Société Générale, whose amount column is not called montant alone")
    func societeGenerale() throws {
        let parsed = try rows("""
        ="0201900016400270";17/05/2026;16/11/2026;
        date_comptabilisation;libellé_complet_operation;montant_operation;devise;
        12/08/2026;CARTE X1234 DECATHLON;-33,98;EUR;
        """)
        #expect(parsed.count == 1)
        #expect(parsed[0].amount == -33.98)
    }

    @Test("N26 in French: Bénéficiaire, and Montant (EUR)")
    func n26() throws {
        let parsed = try rows("""
        Date,Bénéficiaire,Numéro de compte,Type de transaction,Montant (EUR),Montant (Devise étrangère)
        2026-08-16,Amazon Marketplace,DE123,Presentment,-49.99,
        """)
        #expect(parsed.count == 1)
        #expect(parsed[0].payee == "Amazon Marketplace")
        #expect(parsed[0].amount == -49.99)
    }

    @Test("a file with no date column is refused rather than half-read")
    func noDate() {
        #expect(throws: (any Error).self) {
            try rows("Libellé;Montant\nACHAT;-4,50")
        }
    }
}

// MARK: - Timestamps

@Suite("Timestamps")
struct TimestampTests {
    @Test("both shapes a row can be written in are readable")
    func bothShapes() {
        // What SQLite's own datetime('now') writes, and what every parser here
        // used to reject — silently, which is how the background refresh
        // stopped skipping.
        #expect(Timestamp.parse("2026-08-29 07:15:00") != nil)
        #expect(Timestamp.parse("2026-08-29T07:15:00Z") != nil)
        #expect(Timestamp.parse("2026-08-29T07:15:00.123Z") != nil)
        #expect(Timestamp.parse(nil) == nil)
        #expect(Timestamp.parse("") == nil)
    }

    @Test("what it writes, it can read")
    func roundTrip() {
        #expect(Timestamp.parse(Timestamp.now()) != nil)
    }
}

// MARK: - What is still owed

/*
 * An invented loan, and a reference worked out away from the code it checks:
 * 12 000 € over 84 months at 4,20 %, instalment 165,13 €, first payment
 * 31 March 2024. The remaining balance below comes from the closed-form
 * amortisation, computed outside this target — so a bug in `LocalLoan` cannot
 * quietly define its own expected answer.
 *
 * The phone reported this loan's debt as the sum of the repayments sitting on
 * the loan account — 3 543 € after twenty-six instalments, which is the money
 * already paid. The bank's capital restant dû at that point is a little over
 * seven thousand.
 */
@Suite("Loan")
struct LoanTests {
    private let principal = 12_000.0
    private let rate = 0.042
    private let term = 84
    private let payment = 165.13

    private func debt(after payments: Int) -> Double {
        LocalLoan.liability(
            principal: principal, annualRate: rate, termMonths: term,
            monthlyPayment: payment, paymentsMade: payments
        ).remainingDebt
    }

    @Test("the periodic rate is recovered from principal, payment and term")
    func calibration() {
        // The instalment was built from this rate, so the solver has to
        // hand it back — that round trip is the whole point of the method.
        let solved = LocalLoan.solveAnnualRate(
            principal: principal, monthlyPayment: payment, termMonths: term
        )
        #expect(solved != nil)
        #expect(abs((solved ?? 0) - 0.0420) < 0.0005)
        // And it reproduces the instalment it was solved from.
        let check = LocalLoan.monthlyPayment(
            principal: principal, annualRate: solved ?? 0, termMonths: term
        )
        #expect(abs(check - payment) < 0.01)
    }

    @Test("capital restant dû lands within a euro of the amortisation table")
    func matchesTheBank() {
        // 8 788,93 € after twenty-five instalments, by the closed form
        // B(k) = P(1+i)^k − m((1+i)^k − 1)/i, computed outside this target.
        // The server asserts the same figure, so the two builds agree by
        // construction rather than by coincidence.
        #expect(abs(debt(after: 25) - 8788.93) < 1)
    }

    @Test("what is owed is not what has been paid")
    func notTheAmountPaid() {
        // Twenty-six instalments of 165,13 € is 4 293,38 € handed over — the
        // number the phone used to print as the debt. The debt is more than
        // twice that.
        let paid = 26.0 * payment
        #expect(debt(after: 26) > 8_000)
        #expect(abs(debt(after: 26) - paid) > 3_500)
    }

    @Test("each instalment moves it, which is what validating one is for")
    func eachPaymentCounts() {
        let before = debt(after: 25)
        let after = debt(after: 26)
        #expect(after < before)
        // Early in a loan most of the instalment is interest, so the debt
        // falls by less than the 165,13 € paid.
        let step = before - after
        #expect(step > 100 && step < payment)
    }

    @Test("the loan closes on its contractual term")
    func closes() {
        #expect(debt(after: term) < 1)
    }

    @Test("a zero-interest loan solves to zero, an impossible one to nothing")
    func edges() {
        #expect(LocalLoan.solveAnnualRate(principal: 1200, monthlyPayment: 100, termMonths: 12) == 0)
        #expect(LocalLoan.solveAnnualRate(principal: 10_000, monthlyPayment: 50, termMonths: 12) == nil)
    }

    @Test("an unconfigured loan falls back rather than reporting zero owed")
    func unconfigured() {
        let l = LocalLoan.liability(
            principal: 0, annualRate: 0, termMonths: 0, monthlyPayment: 0,
            paymentsMade: 0, fallbackBalance: -2_400
        )
        #expect(l.remainingDebt == 2_400)
        #expect(!l.fromSchedule)
    }
}

// MARK: - Une page périmée

/*
 * Ce qui dit à un onglet qu'il a raté quelque chose.
 *
 * Les onglets ne se rechargent pas en y revenant, exprès. Il faut donc un
 * signal, et il doit être juste dans les deux sens : bouger à chaque
 * écriture, d'où qu'elle vienne, et ne pas bouger pour une simple lecture —
 * sinon chaque aller-retour recharge tout et on a troqué une liste périmée
 * contre une liste qui saute.
 */
@Suite("Le compteur d'écritures")
struct LedgerStampTests {
    private func store() throws -> LocalStore {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-stamp-\(UUID().uuidString).db")
        return try LocalStore(url: url)
    }

    @Test("une écriture le fait avancer, une lecture non")
    func writesMoveItAndReadsDoNot() throws {
        let store = try store()
        let account = UUID().uuidString
        try store.database.run(
            "INSERT INTO accounts (id, name, kind, currency) VALUES (?, 'CCP', 'checking', 'EUR')",
            [.text(account)]
        )

        let before = store.database.changes
        _ = try store.database.query("SELECT count(*) AS n FROM transactions")
        #expect(store.database.changes == before, "lire n'écrit rien")

        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review)
            VALUES (?, ?, '2026-10-08', -19.91, 'EUR', 'Boutique', 'boutique',
                    'manual', 'scheduled', 0)
            """,
            [.text(UUID().uuidString), .text(account)]
        )
        #expect(store.database.changes > before, "une ligne écrite se voit")
    }
}

/*
 * Ce qui decide de se joindre a une lecture deja partie.
 *
 * Le piege n'est pas « deux lectures en meme temps », c'est « une lecture
 * trop vieille ». Un appelant qui vient d'ecrire et qui rejoint la lecture
 * d'avant son ecriture referme sa sheet sur une liste ou sa ligne n'est pas.
 */
@Suite("Qui attend la lecture en vol")
struct OverviewFlightTests {
    @Test("deux lecteurs du meme instant partagent une seule lecture")
    func sameStampShares() {
        var flight = OverviewFlight()
        #expect(!flight.joinable(at: 12), "rien en vol, personne n'attend")
        flight.begin(at: 12)
        #expect(flight.joinable(at: 12), "meme instant : une lecture suffit")
    }

    @Test("celui qui vient d'ecrire ne rejoint pas la lecture d'avant")
    func aWriterNeverJoinsAnOlderRead() {
        var flight = OverviewFlight()
        flight.begin(at: 12)
        #expect(!flight.joinable(at: 13), "l'ecriture est posterieure a la lecture")
        flight.end()
        #expect(!flight.joinable(at: 12), "finie, elle n'est plus a rejoindre")
    }
}

// MARK: - Filing a repayment

@Suite("Loan mirror", .serialized)
struct LoanMirrorTests {
    /// A current account, a loan, and the category that mirrors it.
    private func ledger() throws -> (LocalStore, ccp: String, loan: String, category: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-loan-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let ccp = UUID().uuidString, loan = UUID().uuidString
        let group = UUID().uuidString, category = UUID().uuidString
        try store.database.exec("""
        INSERT INTO category_groups (id, name, kind) VALUES ('\(group)', 'Charges', 'expense');
        INSERT INTO accounts (id, name, kind, currency) VALUES ('\(ccp)', 'CCP', 'checking', 'EUR');
        INSERT INTO accounts (id, name, kind, currency, loan_original_principal,
                              loan_interest_rate, loan_term_months, loan_monthly_payment,
                              loan_start_date)
          VALUES ('\(loan)', 'Prêt', 'loan', 'EUR', 12000, 0.042, 84, 165.13, '2024-03-31');
        INSERT INTO categories (id, group_id, name, linked_loan_account_id)
          VALUES ('\(category)', '\(group)', 'Remboursement du prêt', '\(loan)');
        """)
        return (store, ccp, loan, category)
    }

    private func payment(_ store: LocalStore, on account: String) throws -> String {
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review)
            VALUES (?, ?, '2026-08-05', -165.13, 'EUR', 'PRELEVEMENT CREDIT MAISON', 'prelevement credit maison',
                    'enable_banking', 'cleared', 1)
            """,
            [.text(id), .text(account)]
        )
        return id
    }

    @discardableResult
    private func instalment(
        _ store: LocalStore, on account: String, day: String, category: String? = nil
    ) throws -> String {
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 category_id, source, status, needs_review)
            VALUES (?, ?, ?, -165.13, 'EUR', 'PRELEVEMENT CREDIT MAISON',
                    'prelevement credit maison', ?, 'enable_banking', 'cleared', 1)
            """,
            [.text(id), .text(account), .text(day), category.map { .text($0) } ?? .null]
        )
        return id
    }

    private func counterpart(_ store: LocalStore, on loan: String, day: String) throws {
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, transfer_pair_id)
            VALUES (?, ?, ?, 165.13, 'EUR', '\u{21B3} PRELEVEMENT CREDIT MAISON',
                    'prelevement credit maison', 'server', 'cleared', 0, ?)
            """,
            [.text(UUID().uuidString), .text(loan), .text(day), .text(UUID().uuidString)]
        )
    }

    private func mirrors(_ store: LocalStore, on loan: String) -> Int {
        (try? store.database.scalar(
            "SELECT count(*) FROM transactions WHERE account_id = ? AND deleted_at IS NULL",
            [.text(loan)]
        )?.int) ?? -1
    }

    @Test("filing the instalment writes the other half on the loan")
    func writesTheMirror() throws {
        let (store, ccp, loan, category) = try ledger()
        let id = try payment(store, on: ccp)
        #expect(mirrors(store, on: loan) == 0)

        try LocalLedger.patch(store: store, id: id, TxPatch(categoryId: .some(category)))

        #expect(mirrors(store, on: loan) == 1)
        // Opposite sign, no category of its own — the plan sums spending by
        // category across accounts, so a categorised mirror would cancel the
        // instalment it represents.
        let row = try store.database.query(
            "SELECT amount, category_id, transfer_pair_id FROM transactions WHERE account_id = ?",
            [.text(loan)]
        ).first
        #expect(row?.double("amount") == 165.13)
        #expect(row?.string("category_id") == nil)
        #expect(row?.string("transfer_pair_id") != nil)
    }

    @Test("the remaining debt goes down, by the principal and not by the payment")
    func debtMoves() throws {
        let (store, ccp, loan, category) = try ledger()
        func debt() throws -> Double {
            try LocalQueries.readAccounts(store.database)
                .first { $0.id == loan }?.debt ?? -1
        }
        let before = try debt()
        try LocalLedger.patch(
            store: store, id: try payment(store, on: ccp), TxPatch(categoryId: .some(category))
        )
        let after = try debt()
        #expect(after < before)
        // Early in a loan most of the instalment is interest; the debt falls by
        // less than the 165,13 € handed over.
        #expect(before - after < 165.13)
        #expect(before - after > 90)
    }

    @Test("saying it was something else takes the step back")
    func undo() throws {
        let (store, ccp, loan, category) = try ledger()
        // Another category, so the ledger is being told plainly that this debit
        // is not the loan.
        let other = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO categories (id, group_id, name)
            VALUES (?, (SELECT id FROM category_groups LIMIT 1), 'Courses')
            """,
            [.text(other)]
        )
        let id = try payment(store, on: ccp)
        try LocalLedger.patch(store: store, id: id, TxPatch(categoryId: .some(category)))
        #expect(mirrors(store, on: loan) == 1)

        try LocalLedger.patch(store: store, id: id, TxPatch(categoryId: .some(other)))
        #expect(mirrors(store, on: loan) == 0)
    }

    @Test("clearing the category leaves the amount to speak")
    func clearedStaysDetected() throws {
        let (store, ccp, loan, category) = try ledger()
        let id = try payment(store, on: ccp)
        try LocalLedger.patch(store: store, id: id, TxPatch(categoryId: .some(category)))
        // Unfiled is not "not the loan": the debit still matches the contract
        // to the cent, and the money still went there.
        try LocalLedger.patch(store: store, id: id, TxPatch(categoryId: .some(nil)))
        #expect(mirrors(store, on: loan) == 1)
    }

    @Test("a repayment filed before the mirror existed gets its counterpart")
    func reconcile() throws {
        let (store, ccp, loan, category) = try ledger()
        // Filed the way the categoriser files: straight into the column, with
        // no mirror — which is how every automatic repayment landed.
        let id = try payment(store, on: ccp)
        try store.database.run(
            "UPDATE transactions SET category_id = ? WHERE id = ?",
            [.text(category), .text(id)]
        )
        #expect(mirrors(store, on: loan) == 0)

        #expect(try LocalLedger.reconcileLoanMirrors(store: store) == 1)
        #expect(mirrors(store, on: loan) == 1)
        // And it does not do it again on the next launch.
        #expect(try LocalLedger.reconcileLoanMirrors(store: store) == 0)
    }

    @Test("the categoriser writes the mirror when it files a repayment itself")
    func categoriserMirrors() throws {
        let (store, ccp, loan, category) = try ledger()
        // A payee the ledger has filed before, so the categoriser is certain.
        for _ in 0..<6 {
            let past = try payment(store, on: ccp)
            try store.database.run(
                "UPDATE transactions SET category_id = ?, needs_review = 0 WHERE id = ?",
                [.text(category), .text(past)]
            )
        }
        _ = try LocalLedger.reconcileLoanMirrors(store: store)
        let fresh = try payment(store, on: ccp)
        _ = try LocalCategoriser.backfill(store: store)

        let filed = try store.database.scalar(
            "SELECT category_id FROM transactions WHERE id = ?", [.text(fresh)]
        )?.string
        #expect(filed == category)
        // Seven repayments, seven counterparts.
        #expect(mirrors(store, on: loan) == 7)
        // Et aucune contrepartie rangée : le classeur ne touche pas aux
        // comptes de prêt. Rangée, elle se faisait écrire la sienne.
        #expect(try store.database.scalar(
            """
            SELECT count(*) FROM transactions
            WHERE account_id = ? AND deleted_at IS NULL AND category_id IS NOT NULL
            """,
            [.text(loan)]
        )?.int == 0)
    }

    @Test("an instalment is recognised by its amount, with no category at all")
    func detectedByAmount() throws {
        let (store, ccp, loan, _) = try ledger()
        // Never categorised, never linked — just a debit matching the contract.
        _ = try payment(store, on: ccp)
        #expect(mirrors(store, on: loan) == 0)

        #expect(try LocalLedger.reconcileLoanMirrors(store: store) == 1)
        #expect(mirrors(store, on: loan) == 1)
    }

    @Test("a second debit in the same month is not a second instalment")
    func onePerMonth() throws {
        let (store, ccp, loan, _) = try ledger()
        _ = try payment(store, on: ccp)
        _ = try LocalLedger.reconcileLoanMirrors(store: store)
        // A coincidence — same amount, same month. The loan is already paid
        // for August and must not be paid twice.
        _ = try payment(store, on: ccp)
        _ = try LocalLedger.reconcileLoanMirrors(store: store)
        #expect(mirrors(store, on: loan) == 1)
    }

    /*
     * Le trou qui ne se voyait pas.
     *
     * La banque prélève le 30 ; le 30 février n'existe pas, donc l'échéance
     * tombe le 2 mars. Le rapprochement automatique tolère cinq jours pour ne
     * jamais payer deux fois la même mensualité — et prend donc le miroir du
     * 28 février pour celui du 2 mars. La mensualité manque, le capital
     * restant dû garde une marche de capital, et rien ne le dit.
     *
     * On ne touche pas à cette tolérance : c'est elle qui empêche les
     * doublons. On compare le journal au calendrier du contrat.
     */
    @Test("une mensualité manquante se compte, même quand le rapprochement l'a ratée")
    func aMissedInstalmentIsCounted() throws {
        let calendar = Calendar(identifier: .gregorian)
        var parts = DateComponents()
        parts.year = 2024; parts.month = 6; parts.day = 30
        let first = try #require(calendar.date(from: parts))
        func asOf(_ y: Int, _ m: Int, _ d: Int) throws -> Date {
            var p = DateComponents()
            p.year = y; p.month = m; p.day = d
            return try #require(calendar.date(from: p))
        }
        // Du 30 juin 2024 au 1er octobre 2026 : 28 échéances prélevées.
        #expect(
            LocalLoan.expectedPayments(
                firstPayment: first, termMonths: 84, asOf: try asOf(2026, 10, 1),
                calendar: calendar
            ) == 28
        )
        // La veille de la première : aucune.
        #expect(
            LocalLoan.expectedPayments(
                firstPayment: first, termMonths: 84, asOf: try asOf(2024, 6, 29),
                calendar: calendar
            ) == 0
        )
        // Le jour même : la première est tombée.
        #expect(
            LocalLoan.expectedPayments(
                firstPayment: first, termMonths: 84, asOf: try asOf(2024, 6, 30),
                calendar: calendar
            ) == 1
        )
        // Un prêt soldé n'en compte pas davantage que sa durée.
        #expect(
            LocalLoan.expectedPayments(
                firstPayment: first, termMonths: 84, asOf: try asOf(2040, 1, 1),
                calendar: calendar
            ) == 84
        )
    }

    /// Une mensualité qui manque coûte une marche de CAPITAL, pas une
    /// mensualité : c'est pour ça que l'écart ne saute pas aux yeux.
    @Test("une mensualité de moins surestime la dette d'une marche de capital")
    func oneMissedInstalmentOverstatesTheDebt() throws {
        func debt(_ payments: Int) -> Double {
            LocalLoan.liability(
                principal: 10_000, annualRate: 0.039, termMonths: 84,
                monthlyPayment: 135.91, paymentsMade: payments
            ).remainingDebt
        }
        let short = debt(27)
        let right = debt(28)
        #expect(short > right)
        // L'écart est la part de capital d'une mensualité, pas son montant.
        let step = short - right
        #expect(step > 100 && step < 135.91)
    }

    /*
     * Le scénario vécu, rejoué.
     *
     * Vingt-sept mensualités au journal, vingt-huit prélevées — celle du mois
     * où la banque a débité deux jours plus tard. Le trou doit se compter ;
     * une fois la ligne rattachée, il doit se taire.
     */
    @Test("le trou se compte, et se tait une fois comblé")
    func theGapIsCountedThenSilent() throws {
        let calendar = Calendar(identifier: .gregorian)
        let (store, _, loan, _) = try ledger()
        func at(_ y: Int, _ m: Int, _ d: Int) throws -> Date {
            var p = DateComponents()
            p.year = y; p.month = m; p.day = d
            return try #require(calendar.date(from: p))
        }
        try store.database.run(
            """
            UPDATE accounts SET loan_original_principal = 10000, loan_interest_rate = 0.039,
                loan_term_months = 84, loan_monthly_payment = 135.91,
                loan_start_date = '2024-06-30 00:00:00'
            WHERE id = ?
            """,
            [.text(loan)]
        )
        func mirror(_ day: String) throws {
            try store.database.run(
                """
                INSERT INTO transactions
                    (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                     source, status, needs_review, transfer_pair_id)
                VALUES (?, ?, ?, 135.91, 'EUR', 'Mensualite', 'mensualite',
                        'manual', 'cleared', 0, ?)
                """,
                [.text(UUID().uuidString), .text(loan), .text(day + "T12:00:00Z"),
                 .text(UUID().uuidString)]
            )
        }
        // Vingt-sept mensualités de juin 2024 à août 2026, mars manquant,
        // plus celle de septembre qui vient de tomber.
        var y = 2024, m = 6, posed = 0
        while (y, m) <= (2026, 8) {
            if !(y == 2026 && m == 3) { try mirror(String(format: "%04d-%02d-28", y, m)); posed += 1 }
            m += 1
            if m == 13 { y += 1; m = 1 }
        }
        #expect(posed == 26)
        try mirror("2026-09-30")

        let now = try at(2026, 10, 1)
        // Septembre est trop récent pour compter d'un côté comme de l'autre :
        // sans cette symétrie il comblerait le trou de mars.
        #expect(try LocalLoan.missingPayments(
            store.database, accountId: loan, asOf: now, calendar: calendar) == 1)

        try mirror("2026-03-02")
        #expect(try LocalLoan.missingPayments(
            store.database, accountId: loan, asOf: now, calendar: calendar) == 0)
    }

    /// Le jour du prélèvement n'est pas un retard : la banque dit « le 30 »
    /// et tient parole le 30, le 2, ou le lundi suivant.
    @Test("une échéance toute fraîche ne déclenche pas l'alerte")
    func afreshDueDateIsNotAGap() throws {
        let calendar = Calendar(identifier: .gregorian)
        let (store, _, loan, _) = try ledger()
        try store.database.run(
            """
            UPDATE accounts SET loan_original_principal = 10000, loan_term_months = 84,
                loan_monthly_payment = 135.91, loan_start_date = '2024-06-30 00:00:00'
            WHERE id = ?
            """,
            [.text(loan)]
        )
        // Rien n'est enregistré du tout, mais on se place le jour même de la
        // première échéance : elle n'a pas encore eu le temps d'être prélevée.
        var p = DateComponents()
        p.year = 2024; p.month = 6; p.day = 30
        let firstDay = try #require(calendar.date(from: p))
        #expect(try LocalLoan.missingPayments(
            store.database, accountId: loan, asOf: firstDay, calendar: calendar) == 0)
    }

    @Test("a nearby amount is not the instalment")
    func exactToTheCent() throws {
        let (store, ccp, loan, _) = try ledger()
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review)
            VALUES (?, ?, '2026-08-05', -135.90, 'EUR', 'AUTRE CHOSE', 'autre chose',
                    'enable_banking', 'cleared', 1)
            """,
            [.text(id), .text(ccp)]
        )
        #expect(try LocalLedger.reconcileLoanMirrors(store: store) == 0)
        #expect(mirrors(store, on: loan) == 0)
    }

    @Test("a ledger whose pair ids do not match is not paid twice")
    func importedPairsAreNotDoubled() throws {
        let (store, ccp, loan, category) = try ledger()
        // What a server import leaves behind: both legs present, each with its
        // own pair id, so nothing links them. The catch-up used to read that
        // as "no counterpart" and write a second one.
        let id = try payment(store, on: ccp)
        try store.database.run(
            "UPDATE transactions SET category_id = ?, transfer_pair_id = ? WHERE id = ?",
            [.text(category), .text("imported:a"), .text(id)]
        )
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, transfer_pair_id)
            VALUES (?, ?, '2026-08-05', 165.13, 'EUR', '↳ PRELEVEMENT CREDIT MAISON', 'prelevement credit maison',
                    'server', 'cleared', 0, 'imported:b')
            """,
            [.text(UUID().uuidString), .text(loan)]
        )
        #expect(mirrors(store, on: loan) == 1)

        #expect(try LocalLedger.reconcileLoanMirrors(store: store) == 0)
        #expect(mirrors(store, on: loan) == 1)
    }

    @Test("the two legs of an imported transfer find each other again")
    func importedPairsAreStitched() throws {
        let (store, ccp, loan, category) = try ledger()
        // Chaque jambe arrive avec un marqueur tiré de son propre identifiant,
        // donc les deux moitiés d'un seul mouvement ne se désignent pas. Le
        // Plan demande ce qu'il y a en face : sans réponse, une mensualité
        // prélevée chaque mois disparaissait de son enveloppe.
        let out = try payment(store, on: ccp)
        try store.database.run(
            "UPDATE transactions SET category_id = ?, transfer_pair_id = ? WHERE id = ?",
            [.text(category), .text("imported:a"), .text(out)]
        )
        let back = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, transfer_pair_id)
            VALUES (?, ?, '2026-08-05', 165.13, 'EUR', '↳ x', 'x', 'server', 'cleared', 0, 'imported:b')
            """,
            [.text(back), .text(loan)]
        )

        try ServerImport.pairImportedTransfers(store.database)

        let left = try store.database.scalar(
            "SELECT transfer_pair_id FROM transactions WHERE id = ?", [.text(out)])?.string
        let right = try store.database.scalar(
            "SELECT transfer_pair_id FROM transactions WHERE id = ?", [.text(back)])?.string
        #expect(left != nil && left == right)
        #expect(left?.hasPrefix("imported:") == false)
    }

    @Test("a leg with no counterpart keeps its marker")
    func importedLonerKeepsItsMarker() throws {
        let (store, ccp, _, _) = try ledger()
        // Une sortie dont la réplique est datée du lendemain : le lien reste
        // introuvable, et c'est exactement ce qui se passait avant — rien de
        // ce qui tenait déjà ne doit bouger.
        let out = try payment(store, on: ccp)
        try store.database.run(
            "UPDATE transactions SET transfer_pair_id = 'imported:seul' WHERE id = ?",
            [.text(out)]
        )

        try ServerImport.pairImportedTransfers(store.database)

        #expect(try store.database.scalar(
            "SELECT transfer_pair_id FROM transactions WHERE id = ?", [.text(out)]
        )?.string == "imported:seul")
    }

    @Test("a payment on the 30th is not a second instalment for the 1st")
    func acrossAMonthBoundary() throws {
        let (store, ccp, loan, _) = try ledger()
        // The bank takes it on the 30th of one month and posts the counterpart
        // on the 1st of the next. Keyed on the calendar month those look like
        // two different instalments; they are one.
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, transfer_pair_id)
            VALUES (?, ?, '2026-09-01', 165.13, 'EUR', '↳ x', 'x', 'server', 'cleared', 0, ?)
            """,
            [.text(UUID().uuidString), .text(loan), .text(UUID().uuidString)]
        )
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review)
            VALUES (?, ?, '2026-08-30', -165.13, 'EUR', 'PRELEVEMENT CREDIT MAISON', 'prelevement credit maison',
                    'enable_banking', 'cleared', 1)
            """,
            [.text(id), .text(ccp)]
        )
        #expect(try LocalLedger.reconcileLoanMirrors(store: store) == 0)
        #expect(mirrors(store, on: loan) == 1)
    }

    @Test("une mensualité à deux jours de la précédente garde la sienne")
    func consecutiveInstalmentsAcrossAMonthEnd() throws {
        let (store, ccp, loan, category) = try ledger()
        // Le 28 février et le 2 mars sont deux échéances, à deux jours l'une de
        // l'autre. Demander « existe-t-il une contrepartie à cinq jours » répondait
        // oui pour mars en lui montrant celle de février, qui appartient au
        // prélèvement du 28 : la mensualité de mars s'écrivait quand on reposait la
        // catégorie, puis repartait comme doublon au lancement suivant.
        try instalment(store, on: ccp, day: "2026-02-28", category: category)
        try counterpart(store, on: loan, day: "2026-02-28")
        try instalment(store, on: ccp, day: "2026-03-02", category: category)

        #expect(try LocalLedger.reconcileLoanMirrors(store: store) == 1)
        #expect(mirrors(store, on: loan) == 2)
        // Et elle tient : le lancement suivant ne la reprend pas.
        #expect(try LocalLedger.dropDuplicateLoanMirrors(store: store) == 0)
        #expect(try LocalLedger.reconcileLoanMirrors(store: store) == 0)
        #expect(mirrors(store, on: loan) == 2)
    }

    @Test("un ajustement de solde du même montant n'est pas une échéance")
    func adjustmentIsNotAnInstalment() throws {
        let (store, ccp, loan, _) = try ledger()
        let other = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO categories (id, group_id, name)
            VALUES (?, (SELECT id FROM category_groups LIMIT 1), 'Ajustement')
            """,
            [.text(other)]
        )
        // Un ajustement de solde du montant de la mensualité reste un ajustement :
        // une ligne déjà rangée ailleurs est une décision, pas une échéance.
        let id = try payment(store, on: ccp)
        try store.database.run(
            "UPDATE transactions SET category_id = ? WHERE id = ?",
            [.text(other), .text(id)]
        )
        #expect(try LocalLedger.reconcileLoanMirrors(store: store) == 0)
        #expect(mirrors(store, on: loan) == 0)

        // Et une correction posée sur le prêt n'est pas une contrepartie orpheline :
        // elle ne prétend pas être l'autre face de quoi que ce soit, donc elle reste.
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review)
            VALUES (?, ?, '2026-08-05', 9.40, 'EUR', 'Correction de solde',
                    'correction de solde', 'manual', 'cleared', 0)
            """,
            [.text(UUID().uuidString), .text(loan)]
        )
        #expect(try LocalLedger.dropDuplicateLoanMirrors(store: store) == 0)
        #expect(mirrors(store, on: loan) == 1)
    }

    @Test("counterparts written twice are taken back")
    func dropsDuplicates() throws {
        let (store, ccp, loan, _) = try ledger()
        _ = try payment(store, on: ccp)
        for _ in 0..<2 {
            try store.database.run(
                """
                INSERT INTO transactions
                    (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                     source, status, needs_review, transfer_pair_id)
                VALUES (?, ?, '2026-08-05', 165.13, 'EUR', '↳ x', 'x', 'manual', 'cleared', 0, ?)
                """,
                [.text(UUID().uuidString), .text(loan), .text(UUID().uuidString)]
            )
        }
        #expect(mirrors(store, on: loan) == 2)
        #expect(try LocalLedger.dropDuplicateLoanMirrors(store: store) == 1)
        #expect(mirrors(store, on: loan) == 1)
    }

    /*
     * La contrepartie que le classeur avait rangée.
     *
     * Elle est datée du 30, elle n'a pas de catégorie — par construction — et
     * `backfill` ne cherche rien d'autre que ça. Rangée sous le prêt, elle
     * repassait par `syncLoanMirror` comme une mensualité de plus et se
     * voyait écrire sa propre contrepartie : une ligne « ↳ ↳ » de signe
     * opposé sur le prêt, un remboursement qui n'a jamais eu lieu, compté
     * dans la prévision du mois.
     */
    @Test("a counterpart filed under the loan gets no counterpart of its own")
    func mirrorOfAMirrorIsRefused() throws {
        let (store, ccp, loan, category) = try ledger()
        let id = try payment(store, on: ccp)
        try LocalLedger.patch(store: store, id: id, TxPatch(categoryId: .some(category)))
        #expect(mirrors(store, on: loan) == 1)

        let mirror = try #require(try store.database.scalar(
            "SELECT id FROM transactions WHERE account_id = ? AND deleted_at IS NULL",
            [.text(loan)]
        )?.string)
        try store.database.run(
            "UPDATE transactions SET category_id = ? WHERE id = ?",
            [.text(category), .text(mirror)]
        )
        try LocalLedger.syncLoanMirror(store, transactionId: mirror)
        #expect(mirrors(store, on: loan) == 1)
    }

    /// Ce qui est déjà écrit se défait : la ligne doublement marquée s'en va,
    /// et la catégorie posée sur une contrepartie se retire.
    @Test("a counterpart's counterpart is taken back, and its filing undone")
    func repairsTheMirrorOfAMirror() throws {
        let (store, ccp, loan, category) = try ledger()
        let id = try payment(store, on: ccp)
        try LocalLedger.patch(store: store, id: id, TxPatch(categoryId: .some(category)))
        let pair = try #require(try store.database.scalar(
            "SELECT transfer_pair_id FROM transactions WHERE id = ?", [.text(id)]
        )?.string)
        try store.database.run(
            """
            UPDATE transactions SET category_id = ?
            WHERE account_id = ? AND deleted_at IS NULL
            """,
            [.text(category), .text(loan)]
        )
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 category_id, source, status, needs_review, transfer_pair_id)
            VALUES (?, ?, '2026-08-05', -165.13, 'EUR',
                    '\u{21B3} \u{21B3} PRELEVEMENT CREDIT MAISON',
                    'prelevement credit maison', ?, 'manual', 'cleared', 0, ?)
            """,
            [.text(UUID().uuidString), .text(loan), .text(category), .text(pair)]
        )
        #expect(mirrors(store, on: loan) == 2)

        #expect(try LocalLedger.dropDuplicateLoanMirrors(store: store) == 1)
        #expect(mirrors(store, on: loan) == 1)
        // La contrepartie qui reste ne porte plus de catégorie : le budget
        // somme les catégories sur tous les comptes, elle annulerait la
        // dépense qu'elle reflète.
        #expect(try store.database.scalar(
            """
            SELECT count(*) FROM transactions
            WHERE account_id = ? AND deleted_at IS NULL AND category_id IS NOT NULL
            """,
            [.text(loan)]
        )?.int == 0)
    }

    @Test("filing the same payment twice does not pay the loan twice")
    func idempotent() throws {
        let (store, ccp, loan, category) = try ledger()
        let id = try payment(store, on: ccp)
        try LocalLedger.patch(store: store, id: id, TxPatch(categoryId: .some(category)))
        try LocalLedger.patch(store: store, id: id, TxPatch(categoryId: .some(category)))
        #expect(mirrors(store, on: loan) == 1)
    }
}

// MARK: - When the phone asks the bank

@Suite("Background")
struct BackgroundTests {
    private func at(_ iso: String) -> Date {
        ISO8601DateFormatter.florinNoFraction.date(from: iso)!
    }

    private func hourAndMinute(_ date: Date) -> (Int, Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? -1, c.minute ?? -1)
    }

    @Test("the wake-up is aimed at the morning after the bank posts")
    func morning() {
        // Whatever the hour, the next request lands at 07:15.
        for iso in ["2026-08-29T09:00:00Z", "2026-08-29T23:30:00Z", "2026-08-29T03:00:00Z"] {
            let next = BackgroundRefresh.nextMorning(from: at(iso))
            #expect(hourAndMinute(next) == (7, 15))
            #expect(next > at(iso))
        }
    }

    @Test("a run at seven does not ask to be woken again at a quarter past")
    func notImmediately() {
        // The hour of clearance: otherwise the task fires, reschedules for
        // fifteen minutes later, and spends the day waking up.
        let justBefore = BackgroundRefresh.nextMorning(from: at("2026-08-29T05:10:00Z"))
        #expect(justBefore.timeIntervalSince(at("2026-08-29T05:10:00Z")) >= 3600)
    }
}

// MARK: - Backup

// Serialised: these share the Documents folder, where an export prunes the
// copies before it — run in parallel they delete each other's files.
@Suite("Backup", .serialized)
struct BackupTests {
    /// A ledger with the shapes that broke the first attempt: an account
    /// pointing at a bank connection the copy does not carry, and a category
    /// pointing back at an account.
    private func seeded() throws -> LocalStore {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-test-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let conn = UUID().uuidString, ccp = UUID().uuidString
        let loan = UUID().uuidString, group = UUID().uuidString
        try store.database.exec("""
        INSERT INTO bank_connections
            (id, provider, session_id, status, aspsp_name, aspsp_country, valid_until)
          VALUES ('\(conn)', 'enable_banking', 's-\(conn)', 'active', 'BANQUE EXEMPLE', 'FR', '2026-12-01');
        INSERT INTO category_groups (id, name, kind) VALUES ('\(group)', 'Dépenses', 'expense');
        INSERT INTO accounts (id, name, kind, currency, bank_connection_id)
          VALUES ('\(ccp)', 'CCP', 'checking', 'EUR', '\(conn)');
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(loan)', 'Prêt', 'loan', 'EUR');
        INSERT INTO categories (id, group_id, name, linked_loan_account_id)
          VALUES ('\(UUID().uuidString)', '\(group)', 'Remboursement', '\(loan)');
        INSERT INTO transactions (id, account_id, occurred_at, amount, currency, payee, source)
          VALUES ('\(UUID().uuidString)', '\(ccp)', '2026-08-27', -4.50, 'EUR', 'Le Pétrin', 'manual');
        """)
        return store
    }

    private func count(_ store: LocalStore, _ table: String) -> Int {
        (try? store.database.scalar("SELECT count(*) FROM \(table)")?.int) ?? -1
    }

    @Test("an exported file can actually be opened again")
    func exportIsReadable() throws {
        // It could not. The copy carried WAL mode in its header, and a WAL
        // database cannot be opened read-only without writing beside it, so the
        // app could not count the rows in its own backup.
        let store = try seeded()
        let file = try LocalBackup.export(from: store)
        let summary = LocalBackup.inspect(file)
        #expect(summary != nil)
        #expect(summary?.transactions == 1)
        #expect(summary?.accounts == 2)
    }

    @Test("a restore reproduces the ledger on a phone that never saw it")
    func restore() throws {
        let old = try seeded()
        let file = try LocalBackup.export(from: old)

        let new = try seeded()          // its own accounts, its own ids
        _ = try LocalBackup.restore(from: file, into: new)

        #expect(count(new, "accounts") == count(old, "accounts"))
        #expect(count(new, "transactions") == count(old, "transactions"))
        #expect(count(new, "categories") == count(old, "categories"))
    }

    @Test("restoring twice lands in the same place")
    func idempotent() throws {
        let old = try seeded()
        let file = try LocalBackup.export(from: old)
        let new = try seeded()
        let first = try LocalBackup.restore(from: file, into: new)
        let second = try LocalBackup.restore(from: file, into: new)
        #expect(first == second)
    }

    @Test("a file that is not a ledger is refused")
    func notALedger() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("not-a-ledger-\(UUID().uuidString).txt")
        try Data("bonjour".utf8).write(to: url)
        #expect(LocalBackup.inspect(url) == nil)
    }
}

/*
 * The same debit, arriving twice under two different names.
 *
 * La Banque Postale numbers entries by their rank in the day — "2026-08-31.0"
 * means "the first row of the 31st" and nothing more — so a second fetch of a
 * month already written renames every row in it. The ledger took the new names
 * for new transactions and the plan showed two mensualités for a month with
 * one.
 */
@Suite("Relabelled bank rows", .serialized)
struct RelabelledDuplicateTests {
    private func ledger() throws -> (LocalStore, account: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-relabel-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        """)
        return (store, account)
    }

    @discardableResult
    private func row(
        _ store: LocalStore, on account: String, amount: Double, payee: String,
        externalId: String, pair: String? = nil, day: String = "2026-08-31",
        bank: String? = nil, link: String? = nil
    ) throws -> String {
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 bank_payee, source, external_id, status, needs_review, transfer_pair_id,
                 reimburses_tx_id)
            VALUES (?, ?, ?, ?, 'EUR', ?, ?, ?, 'enable_banking', ?, 'cleared', 0, ?, ?)
            """,
            [
                .text(id), .text(account), .text(day), .real(amount), .text(payee),
                .text(payee.lowercased()), .text(bank ?? payee), .text(externalId),
                pair.map { SQLiteValue.text($0) } ?? .null,
                link.map { SQLiteValue.text($0) } ?? .null,
            ]
        )
        return id
    }

    private func live(_ store: LocalStore, on account: String) -> Int {
        (try? store.database.scalar(
            "SELECT count(*) FROM transactions WHERE account_id = ? AND deleted_at IS NULL",
            [.text(account)]
        )?.int) ?? -1
    }

    @Test("a positional reference is not an identity")
    func recognisesPositionalReferences() {
        #expect(BankTransaction.isPositional("2026-08-31.0"))
        #expect(BankTransaction.isPositional("2026-08-31.12"))
        // A real identifier that merely contains a dot is not positional.
        #expect(!BankTransaction.isPositional("TRX-2026-08-31.PAYPAL"))
        #expect(!BankTransaction.isPositional("9c27f562-06ab-4d28-9914-f9064d8f4715"))
        #expect(!BankTransaction.isPositional("2026-08-31"))
    }

    @Test("the row renamed by the bank is taken back, the first one kept")
    func collapsesTheRelabelledTwin() throws {
        let (store, account) = try ledger()
        let kept = try row(
            store, on: account, amount: -165.13, payee: "PREL DE CREDIT MAISON",
            externalId: "uid:2026-08-31T00:00:00Z:-165.13:PREL DE CREDIT MAISON"
        )
        let stale = try row(
            store, on: account, amount: -165.13, payee: "PRELEVEMENT DE CREDIT MAISON",
            externalId: "uid:2026-08-31.0"
        )

        #expect(try BankingSync.collapseRelabelledDuplicates(store: store) == 1)
        #expect(live(store, on: account) == 1)

        let gone = try store.database.scalar(
            "SELECT deleted_at FROM transactions WHERE id = ?", [.text(stale)]
        )?.string
        #expect(gone != nil)
        let survivor = try store.database.scalar(
            "SELECT deleted_at FROM transactions WHERE id = ?", [.text(kept)]
        )?.string
        #expect(survivor == nil)
    }

    @Test("the survivor inherits the pairing that has a counterpart")
    func movesTheLivePairing() throws {
        let (store, account) = try ledger()
        let loan = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(loan)', 'Prêt', 'loan', 'EUR');
        """)
        // The row kept carries a pair id whose other half was never written;
        // the row discarded is the one the mirror is actually attached to.
        let kept = try row(
            store, on: account, amount: -165.13, payee: "PREL DE CREDIT MAISON",
            externalId: "uid:2026-08-31T00:00:00Z:-165.13:PREL", pair: "orphan"
        )
        try row(
            store, on: account, amount: -165.13, payee: "PRELEVEMENT DE CREDIT MAISON",
            externalId: "uid:2026-08-31.0", pair: "real"
        )
        try row(
            store, on: loan, amount: 165.13, payee: "↳ PRELEVEMENT",
            externalId: "uid:mirror", pair: "real"
        )

        #expect(try BankingSync.collapseRelabelledDuplicates(store: store) == 1)

        let pair = try store.database.scalar(
            "SELECT transfer_pair_id FROM transactions WHERE id = ?", [.text(kept)]
        )?.string
        #expect(pair == "real")
    }

    @Test("two genuine purchases of the same amount on one day are both kept")
    func leavesGenuineTwinsAlone() throws {
        let (store, account) = try ledger()
        // Two train tickets, same price, same day — written under the same
        // scheme, which is what says they are two transactions and not one
        // renamed.
        try row(
            store, on: account, amount: -3.60, payee: "TRAINLINE",
            externalId: "uid:2026-08-31.0"
        )
        try row(
            store, on: account, amount: -3.60, payee: "TRAINLINE",
            externalId: "uid:2026-08-31.1"
        )

        #expect(try BankingSync.collapseRelabelledDuplicates(store: store) == 0)
        #expect(live(store, on: account) == 2)
    }

    @Test("a different day is a different transaction")
    func leavesOtherDaysAlone() throws {
        let (store, account) = try ledger()
        try row(
            store, on: account, amount: -9.99, payee: "PayPal",
            externalId: "uid:2026-08-30T00:00:00Z:-9.99:PayPal", day: "2026-08-30"
        )
        try row(
            store, on: account, amount: -9.99, payee: "PayPal",
            externalId: "uid:2026-08-31.0", day: "2026-08-31"
        )

        #expect(try BankingSync.collapseRelabelledDuplicates(store: store) == 0)
        #expect(live(store, on: account) == 2)
    }

    @Test("un libellé qui n'est que les mots du rail ne nomme personne")
    func recognisesAnAnnouncement() {
        #expect(LocalLedger.saysNothing("VIREMENT INSTANTANE CREDIT"))
        #expect(LocalLedger.saysNothing("VIREMENT INSTANTANE DEBIT"))
        #expect(LocalLedger.saysNothing("PRELEVEMENT SEPA"))
        // Une enseigne de trois lettres ne produit aucun mot significatif et
        // n'est pourtant pas une annonce : il reste le numéro de carte, la
        // date, le montant. Un achat dit toujours quelque chose.
        #expect(!LocalLedger.saysNothing(
            "ACHAT CB XYZ S.R.L.     01.01.26 EUR          5,00 CARTE NO  000"
        ))
        #expect(!LocalLedger.saysNothing("VIREMENT INSTANTANE WERO DE MME CAMILLE"))
        #expect(!LocalLedger.saysNothing(""))
    }

    @Test("l'annonce reste, et prend le libellé qui nomme enfin quelqu'un")
    func collapsesTheAnnouncedTwin() throws {
        let (store, account) = try ledger()
        let ghost = try row(
            store, on: account, amount: 25.30, payee: "VIREMENT INSTANTANE CREDIT",
            externalId: "uid:2026-08-31T00:00:00Z:25.3:VIREMENT INSTANTANE CREDIT",
            day: "2026-08-31", bank: "VIREMENT INSTANTANE CREDIT"
        )
        let detail = try row(
            store, on: account, amount: 25.30,
            payee: "VIREMENT INSTANTANE WERO DE MME CAMILLE",
            externalId: "uid:2026-09-01T00:00:00Z:25.3:WERO CAMILLE",
            day: "2026-09-01", bank: "VIREMENT INSTANTANE WERO DE MME CAMILLE"
        )

        #expect(try BankingSync.collapseAnnouncedTransfers(store: store) == 1)
        #expect(live(store, on: account) == 1)

        let kept = try store.database.query(
            "SELECT payee, external_id, deleted_at FROM transactions WHERE id = ?",
            [.text(ghost)]
        ).first
        #expect(kept?.string("deleted_at") == nil)
        #expect(kept?.string("payee") == "VIREMENT INSTANTANE WERO DE MME CAMILLE")

        // Chaque clé bancaire reste sur sa ligne : la supprimée garde la
        // sienne, et c'est ce qui empêche le relevé suivant de la réécrire.
        #expect(kept?.string("external_id")
            == "uid:2026-08-31T00:00:00Z:25.3:VIREMENT INSTANTANE CREDIT")
        let gone = try store.database.query(
            """
            SELECT external_id, deleted_at, merge_suggested_tx_id
            FROM transactions WHERE id = ?
            """,
            [.text(detail)]
        ).first
        #expect(gone?.string("deleted_at") != nil)
        #expect(gone?.string("merge_suggested_tx_id") == ghost)
        #expect(gone?.string("external_id") == "uid:2026-09-01T00:00:00Z:25.3:WERO CAMILLE")
    }

    @Test("une annonce déjà nommée à la main garde son nom et son lien")
    func keepsTheHandGivenName() throws {
        let (store, account) = try ledger()
        let expense = try row(
            store, on: account, amount: -58.70, payee: "Le Comptoir",
            externalId: "uid:dinner", day: "2026-08-30"
        )
        let ghost = try row(
            store, on: account, amount: 25.30, payee: "Camille",
            externalId: "uid:annonce", day: "2026-08-31",
            bank: "VIREMENT INSTANTANE CREDIT", link: expense
        )
        try row(
            store, on: account, amount: 25.30,
            payee: "VIREMENT INSTANTANE WERO DE MME CAMILLE",
            externalId: "uid:detail", day: "2026-09-01",
            bank: "VIREMENT INSTANTANE WERO DE MME CAMILLE"
        )

        #expect(try BankingSync.collapseAnnouncedTransfers(store: store) == 1)
        let kept = try store.database.query(
            "SELECT payee, bank_payee, reimburses_tx_id FROM transactions WHERE id = ?",
            [.text(ghost)]
        ).first
        #expect(kept?.string("payee") == "Camille")
        #expect(kept?.string("reimburses_tx_id") == expense)
        // Le libellé de la banque, lui, est repris : c'est sa vérité à elle.
        #expect(kept?.string("bank_payee") == "VIREMENT INSTANTANE WERO DE MME CAMILLE")
    }

    @Test("deux virements nommés du même montant restent deux virements")
    func leavesNamedTransfersAlone() throws {
        let (store, account) = try ledger()
        try row(
            store, on: account, amount: 22.00, payee: "VIREMENT INSTANTANE DE CAMILLE",
            externalId: "uid:un", day: "2026-08-31",
            bank: "VIREMENT INSTANTANE DE CAMILLE"
        )
        try row(
            store, on: account, amount: 22.00, payee: "VIREMENT INSTANTANE DE CAMILLE",
            externalId: "uid:deux", day: "2026-09-01",
            bank: "VIREMENT INSTANTANE DE CAMILLE"
        )
        // Et deux cafés italiens du même prix, dont le libellé ne produit
        // aucun mot significatif, ne sont pas une annonce suivie d'une ligne.
        try row(
            store, on: account, amount: -5.00, payee: "ACHAT CB XYZ S.R.L.",
            externalId: "uid:cafe-un", day: "2026-08-31",
            bank: "ACHAT CB XYZ S.R.L. 01.01.26 EUR 5,00 CARTE NO 000"
        )
        try row(
            store, on: account, amount: -5.00, payee: "ACHAT CB AB 12 S.R.L.",
            externalId: "uid:cafe-deux", day: "2026-09-01",
            bank: "ACHAT CB AB 12 S.R.L. 02.01.26 EUR 5,00 CARTE NO 000"
        )

        #expect(try BankingSync.collapseAnnouncedTransfers(store: store) == 0)
        #expect(live(store, on: account) == 4)
    }

    @Test("un virement fusionné ne revient pas par une autre session bancaire")
    func aMergedTransferStaysMerged() throws {
        let (store, account) = try ledger()
        let label = "VIREMENT INSTANTANE DE PAYPAL 26010100000000000"
        let ghost = try row(
            store, on: account, amount: 8.37, payee: "Boutique",
            externalId: "uid-a:2026-08-28T00:00:00Z:8.37:VIREMENT INSTANTANE CREDIT",
            day: "2026-08-28", bank: "VIREMENT INSTANTANE CREDIT"
        )
        try row(
            store, on: account, amount: 8.37, payee: label,
            externalId: "uid-a:2026-08-31T00:00:00Z:8.37:\(label)",
            day: "2026-08-31", bank: label
        )
        #expect(try BankingSync.collapseAnnouncedTransfers(store: store) == 1)

        // L'autre session rend la même ligne : elle ne rentre pas.
        var adopted: Set<String> = []
        var repeats: [String: Int] = [:]
        let written = try BankingSync.insert(
            BankTransaction(
                transactionId: nil, entryReference: nil,
                transactionAmount: BalancesResponse.Amount(amount: "8.37", currency: "EUR"),
                creditDebitIndicator: "CRDT", bookingDate: "2026-08-31",
                valueDate: nil, transactionDate: nil,
                creditorName: nil, debtorName: label,
                remittanceInformation: nil, status: "BOOK"
            ),
            store: store, accountId: account, uid: "uid-b",
            adopted: &adopted, repeats: &repeats
        )
        #expect(!written)
        #expect(live(store, on: account) == 1)

        // Et celle qu'une version d'avant avait laissée rentrer s'en va.
        try row(
            store, on: account, amount: 8.37, payee: label,
            externalId: "uid-b:2026-08-31T00:00:00Z:8.37:\(label)",
            day: "2026-08-31", bank: label
        )
        #expect(try BankingSync.collapseReturnedDuplicates(store: store) == 1)
        #expect(try BankingSync.collapseReturnedDuplicates(store: store) == 0)
        let kept = try store.database.query(
            "SELECT id, payee FROM transactions WHERE account_id = ? AND deleted_at IS NULL",
            [.text(account)]
        )
        #expect(kept.map { $0.string("id") } == [ghost])
        #expect(kept.first?.string("payee") == "Boutique")
    }

    @Test("même numéro d'opération, même prélèvement ; un créancier commun ne suffit pas")
    func recognisesARewrittenReference() {
        let short = "PREL DE OPERATEUR fmit-90000001"
        #expect(BankingSync.sharesReference(
            short, "PRELEVEMENT DE OPERATEUR REF : fmit-90000001 IDENT : IT00ZZZ0000000000000001"
        ))
        #expect(!BankingSync.sharesReference(
            "OPERATEUR fmit-90000002 IT00ZZZ0000000000000001",
            "OPERATEUR fmit-90000001 IT00ZZZ0000000000000001"
        ))
        #expect(!BankingSync.sharesReference(
            "ACHAT CB CAFE 10.12.26 EUR 6,50 CARTE NO 000",
            "ACHAT CB CAFE 11.12.26 EUR 6,50 CARTE NO 000"
        ))
    }

    @Test("une annonce arrivée après la ligne détaillée n'en efface pas le nom")
    func refusesTheWrongDirection() throws {
        let (store, account) = try ledger()
        try row(
            store, on: account, amount: 25.30,
            payee: "VIREMENT INSTANTANE WERO DE MME CAMILLE",
            externalId: "uid:detail", day: "2026-08-31",
            bank: "VIREMENT INSTANTANE WERO DE MME CAMILLE"
        )
        try row(
            store, on: account, amount: 25.30, payee: "VIREMENT INSTANTANE CREDIT",
            externalId: "uid:annonce", day: "2026-09-01",
            bank: "VIREMENT INSTANTANE CREDIT"
        )

        #expect(try BankingSync.collapseAnnouncedTransfers(store: store) == 0)
        #expect(live(store, on: account) == 2)
    }
}


/*
 * Ce que le propriétaire a corrigé lui appartient.
 *
 * La banque annonce un virement pendant qu'il est en attente, puis le comptabilise
 * sous une autre référence et parfois sous un autre libellé. Entre les deux,
 * la ligne annoncée a été renommée et catégorisée à la main — et c'est
 * justement ce renommage qui la rendait méconnaissable à sa propre banque :
 * l'appariement comparait le libellé qui arrive au nom que le propriétaire
 * avait écrit. La ligne comptabilisée entrait donc en étrangère, et la version
 * corrigée était effacée comme un doublon, sans rien transmettre.
 */
@Suite("Corrected bank rows", .serialized)
struct CorrectedBankRowTests {
    private func ledger() throws -> (LocalStore, account: String, category: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-corrected-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        let group = UUID().uuidString
        let category = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        INSERT INTO category_groups (id, name, kind) VALUES ('\(group)', 'Vie courante', 'expense');
        INSERT INTO categories (id, group_id, name) VALUES ('\(category)', '\(group)', 'Restaurants');
        """)
        return (store, account, category)
    }

    /// The row a bank writes when it announces a transfer it has not booked yet.
    @discardableResult
    private func announced(
        _ store: LocalStore, on account: String, amount: Double, label: String,
        day: String, key: String
    ) throws -> String {
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 bank_payee, source, external_id, status, needs_review, is_pending)
            VALUES (?, ?, ?, ?, 'EUR', ?, ?, ?, 'enable_banking', ?, 'cleared', 0, 1)
            """,
            [
                .text(id), .text(account), .text("\(day)T00:00:00Z"), .real(amount),
                .text(label), .text(LocalLedger.normalize(label)), .text(label), .text(key),
            ]
        )
        return id
    }

    private func correct(
        _ store: LocalStore, _ id: String, payee: String, category: String
    ) throws {
        try store.database.run(
            """
            UPDATE transactions
            SET payee = ?, normalized_payee = ?, category_id = ? WHERE id = ?
            """,
            [.text(payee), .text(LocalLedger.normalize(payee)), .text(category), .text(id)]
        )
    }

    private func booking(
        reference: String, amount: Double, day: String, label: String
    ) -> BankTransaction {
        BankTransaction(
            transactionId: reference,
            entryReference: nil,
            transactionAmount: BalancesResponse.Amount(
                amount: String(abs(amount)), currency: "EUR"
            ),
            creditDebitIndicator: amount < 0 ? "DBIT" : "CRDT",
            bookingDate: day,
            valueDate: nil,
            transactionDate: nil,
            creditorName: amount < 0 ? label : nil,
            debtorName: amount < 0 ? nil : label,
            remittanceInformation: nil,
            status: "BOOK"
        )
    }

    private func live(_ store: LocalStore, on account: String) -> Int {
        (try? store.database.scalar(
            "SELECT count(*) FROM transactions WHERE account_id = ? AND deleted_at IS NULL",
            [.text(account)]
        )?.int) ?? -1
    }

    private func read(_ store: LocalStore, _ id: String, _ column: String) throws -> String? {
        try store.database.scalar(
            "SELECT \(column) FROM transactions WHERE id = ?", [.text(id)]
        )?.string
    }

    /*
     * Le renommage ne doit pas rendre la ligne méconnaissable.
     *
     * L'appariement demandait « ce libellé ressemble-t-il au nom de cette
     * ligne ? » — alors que le nom de la ligne est celui que le propriétaire a
     * tapé. Il demande maintenant « ressemble-t-il à ce que la banque avait
     * appelé cette ligne ? », ce que la ligne retient désormais à part.
     */
    @Test("a transfer the owner renamed is still recognised when the bank books it")
    func adoptsTheRowItRenamed() throws {
        let (store, account, category) = try ledger()
        let id = try announced(
            store, on: account, amount: -820, label: "VIREMENT SEPA SARL LE COMPTOIR",
            day: "2026-09-20",
            key: "uid:2026-09-20T00:00:00Z:-820.0:VIREMENT SEPA SARL LE COMPTOIR"
        )
        try correct(store, id, payee: "Chez Rosa", category: category)

        var adopted: Set<String> = []
        var repeats: [String: Int] = [:]
        let written = try BankingSync.insert(
            booking(
                reference: "TRX-90210", amount: -820, day: "2026-09-20",
                label: "SARL LE COMPTOIR"
            ),
            store: store, accountId: account, uid: "uid", adopted: &adopted, repeats: &repeats
        )

        #expect(!written)
        #expect(live(store, on: account) == 1)
        #expect(try read(store, id, "payee") == "Chez Rosa")
        #expect(try read(store, id, "category_id") == category)
        #expect(try read(store, id, "external_id") == "uid:TRX-90210")
        // And it now remembers the bank's newest word for itself.
        #expect(try read(store, id, "bank_payee") == "SARL LE COMPTOIR")
    }

    /// Un vrai homonyme reste refusé : c'est la raison d'être du test de nom.
    @Test("a purchase still cannot take the place of a debit of the same amount")
    func refusesAStranger() throws {
        let (store, account, _) = try ledger()
        try announced(
            store, on: account, amount: -12, label: "PRELEVEMENT TELECOM SA",
            day: "2026-09-20", key: "uid:2026-09-20T00:00:00Z:-12.0:PRELEVEMENT TELECOM SA"
        )

        var adopted: Set<String> = []
        var repeats: [String: Int] = [:]
        let written = try BankingSync.insert(
            booking(
                reference: "TRX-77", amount: -12, day: "2026-09-20", label: "CHEZ ROSA"
            ),
            store: store, accountId: account, uid: "uid", adopted: &adopted, repeats: &repeats
        )

        #expect(written)
        #expect(live(store, on: account) == 2)
    }

    /*
     * Deux fois le même café, le même jour.
     *
     * Sans identifiant stable, la clé est le contenu : même jour, même
     * montant, même libellé. Deux achats réellement distincts la produisent à
     * l'identique, et le second passait pour un doublon — l'argent sortait du
     * compte sans entrer dans le grand livre.
     */
    @Test("two identical purchases on one day are two rows, and a replay adds none")
    func keepsTheSecondOfTwoIdenticalPurchases() throws {
        let (store, account, _) = try ledger()
        // Une banque qui numérote par position : aucun identifiant utilisable.
        func unnumbered() -> BankTransaction {
            BankTransaction(
                transactionId: nil, entryReference: "2026-09-20.3",
                transactionAmount: BalancesResponse.Amount(amount: "1.8", currency: "EUR"),
                creditDebitIndicator: "DBIT", bookingDate: "2026-09-20",
                valueDate: nil, transactionDate: nil,
                creditorName: "ACHAT CB CAFE DU COIN", debtorName: nil,
                remittanceInformation: nil, status: "BOOK"
            )
        }

        var adopted: Set<String> = []
        var repeats: [String: Int] = [:]
        for _ in 0..<2 {
            _ = try BankingSync.insert(
                unnumbered(), store: store, accountId: account, uid: "uid",
                adopted: &adopted, repeats: &repeats
            )
        }
        #expect(live(store, on: account) == 2)

        // Le relevé est rendu entier à chaque synchro : rejoué, il n'ajoute rien.
        var again: Set<String> = []
        var againRepeats: [String: Int] = [:]
        for _ in 0..<2 {
            _ = try BankingSync.insert(
                unnumbered(), store: store, accountId: account, uid: "uid",
                adopted: &again, repeats: &againRepeats
            )
        }
        #expect(live(store, on: account) == 2)
    }

    /*
     * Et pour celles qui sont déjà là en double.
     *
     * L'annonce écartée est la même opération que la ligne comptabilisée :
     * le nom écrit à la main, la catégorie, la note et l'appariement lui
     * survivent au lieu de partir avec elle.
     */
    @Test("the discarded announcement hands over what the owner wrote on it")
    func theGhostHandsOverItsCorrections() throws {
        let (store, account, category) = try ledger()
        let ghost = try announced(
            store, on: account, amount: -820, label: "VIREMENT SEPA SARL LE COMPTOIR",
            day: "2026-09-20", key: "uid:old"
        )
        try correct(store, ghost, payee: "Chez Rosa", category: category)
        let booked = try announced(
            store, on: account, amount: -820, label: "SARL LE COMPTOIR",
            day: "2026-09-20", key: "uid:TRX-90210"
        )
        try store.database.run(
            "UPDATE transactions SET is_pending = 0, occurred_at = '2000-01-02T00:00:00Z' WHERE id = ?",
            [.text(booked)]
        )
        try store.database.run(
            "UPDATE transactions SET occurred_at = '2000-01-01T00:00:00Z' WHERE id = ?",
            [.text(ghost)]
        )

        #expect(try BankingSync.collapseSettledDuplicates(store: store) == 1)
        #expect(live(store, on: account) == 1)
        #expect(try read(store, ghost, "deleted_at") != nil)
        #expect(try read(store, booked, "payee") == "Chez Rosa")
        #expect(try read(store, booked, "category_id") == category)
        // The bank's own word for the surviving row is untouched by the handover.
        #expect(try read(store, booked, "bank_payee") == "SARL LE COMPTOIR")
    }

    /// Une annonce que personne n'a touchée n'a rien à transmettre.
    @Test("an untouched announcement leaves the booked label alone")
    func theUntouchedGhostChangesNothing() throws {
        let (store, account, _) = try ledger()
        let ghost = try announced(
            store, on: account, amount: -820, label: "VIREMENT SEPA SARL LE COMPTOIR",
            day: "2026-09-20", key: "uid:old"
        )
        let booked = try announced(
            store, on: account, amount: -820, label: "SARL LE COMPTOIR",
            day: "2026-09-20", key: "uid:TRX-90210"
        )
        try store.database.run(
            "UPDATE transactions SET is_pending = 0, occurred_at = '2000-01-02T00:00:00Z' WHERE id = ?",
            [.text(booked)]
        )
        try store.database.run(
            "UPDATE transactions SET occurred_at = '2000-01-01T00:00:00Z' WHERE id = ?",
            [.text(ghost)]
        )

        #expect(try BankingSync.collapseSettledDuplicates(store: store) == 1)
        #expect(try read(store, booked, "payee") == "SARL LE COMPTOIR")
    }

    /// Une ligne écrite à la main : une prévision, un revenu noté d'avance.
    @discardableResult
    private func planned(
        _ store: LocalStore, on account: String, amount: Double, label: String,
        day: String, category: String? = nil
    ) throws -> String {
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, is_pending, category_id)
            VALUES (?, ?, ?, ?, 'EUR', ?, ?, 'manual', 'cleared', 0, 0, ?)
            """,
            [
                .text(id), .text(account), .text("\(day)T00:00:00Z"), .real(amount),
                .text(label), .text(LocalLedger.normalize(label)),
                category.map { SQLiteValue.text($0) } ?? .null,
            ]
        )
        return id
    }

    /*
     * Le centime que la banque retient.
     *
     * Un revenu noté 7,30 d'après le service qui paie, crédité 7,29 par la
     * banque : le montant était exigé à l'identique, donc l'arrivée n'avait
     * aucun candidat et s'écrivait à côté. Corriger le montant après coup ne
     * rejoue rien — la clé bancaire existe, la recherche est court-circuitée.
     */
    @Test("a credit a cent short of the figure written by hand lands on it")
    func adoptsDespiteOneCent() throws {
        let (store, account, category) = try ledger()
        let id = try planned(
            store, on: account, amount: 7.30, label: "PayPal", day: "2026-09-20",
            category: category
        )

        var adopted: Set<String> = []
        var repeats: [String: Int] = [:]
        let written = try BankingSync.insert(
            booking(
                reference: "TRX-7", amount: 7.29, day: "2026-09-20", label: "PAYPAL EUROPE"
            ),
            store: store, accountId: account, uid: "uid", adopted: &adopted, repeats: &repeats
        )

        #expect(!written)
        #expect(live(store, on: account) == 1)
        #expect(try read(store, id, "payee") == "PayPal")
        #expect(try read(store, id, "category_id") == category)
        #expect(try read(store, id, "external_id") == "uid:TRX-7")
        // Et c'est le chiffre de la banque qui fait foi.
        let amount = try store.database.scalar(
            "SELECT amount FROM transactions WHERE id = ?", [.text(id)]
        )?.double
        #expect(amount == 7.29)
    }

    /// Et le libellé du rail, la veille, ne contredit pas un nom écrit à la main.
    @Test("a credit the bank has not named yet still lands on the row that named it")
    func adoptsAcrossADayWhenTheLabelSaysNothing() throws {
        let (store, account, category) = try ledger()
        let id = try planned(
            store, on: account, amount: 7.30, label: "PayPal", day: "2026-09-20",
            category: category
        )

        var adopted: Set<String> = []
        var repeats: [String: Int] = [:]
        let written = try BankingSync.insert(
            booking(
                reference: "TRX-8", amount: 7.29, day: "2026-09-21",
                label: "VIREMENT INSTANTANE CREDIT"
            ),
            store: store, accountId: account, uid: "uid", adopted: &adopted, repeats: &repeats
        )

        #expect(!written)
        #expect(live(store, on: account) == 1)
        #expect(try read(store, id, "payee") == "PayPal")
        #expect(try read(store, id, "category_id") == category)
    }

    /*
     * Mais la banque n'arrondit pas ses propres chiffres deux fois.
     *
     * Le jeu d'un centime ne vaut que contre un montant écrit par une main ou
     * par une prévision. Deux lignes bancaires à un centime l'une de l'autre
     * sont deux opérations, et le rester est la raison d'être de la garde.
     */
    @Test("two bank rows a cent apart stay two rows")
    func keepsTwoBankRowsACentApart() throws {
        let (store, account, _) = try ledger()
        try announced(
            store, on: account, amount: -7.30, label: "CHEZ ROSA", day: "2026-09-20",
            key: "uid:TRX-1"
        )

        var adopted: Set<String> = []
        var repeats: [String: Int] = [:]
        let written = try BankingSync.insert(
            booking(reference: "TRX-2", amount: -7.29, day: "2026-09-20", label: "CHEZ ROSA"),
            store: store, accountId: account, uid: "uid", adopted: &adopted, repeats: &repeats
        )

        #expect(written)
        #expect(live(store, on: account) == 2)
    }

}
// MARK: - Naming merchants

@Suite("Merchant names")
struct MerchantNameTests {
    /*
     * La Banque Postale's label format, with made-up merchants. The key has to survive everything that
     * changes from one visit to the next — the date, the amount, "APPLE PAY",
     * a mandate reference — and nothing else, or a rename would stick to one
     * row, or spill onto another merchant.
     */
    @Test("a card merchant keeps one key across dates, amounts and Apple Pay", arguments: [
        "ACHAT CB SARL LE COMPTOIR 07.09.26 EUR          4,10 CARTE NO  123 OC",
        "ACHAT CB SARL LE COMPTOIR 02.09.26 EUR          6,20 CARTE NO  123 OC",
        "ACHAT CB SARL LE COMPTOIR 06.07.26 EUR          6,20 CARTE NO  123 OC APPLE PAY",
    ])
    func card(_ payee: String) {
        #expect(MerchantNames.key(payee) == "sarl le comptoir")
    }

    @Test("a direct debit is cut at its reference")
    func directDebit() {
        #expect(MerchantNames.key(
            "PRELEVEMENT DE TELECOM SA REF : 9876543210987654321012345 0 Votre abonnement mobile: 06XXXXX"
        ) == "telecom")
        #expect(MerchantNames.key(
            "PRELEVEMENT DE BOX INTERNET REF : abcd-12345678 IDENT : FR00ZZZ000000 MANDAT : BOX-ABCDEF-1"
        ) == "box internet")
    }

    @Test("an instant transfer is cut at its transaction number")
    func instantTransfer() {
        #expect(MerchantNames.key(
            "VIREMENT INSTANTANE DE PAYPAL 12345678901234567 INSTANT TRANSFER"
        ) == "paypal")
        #expect(MerchantNames.key(
            "VIREMENT INSTANTANE DE PAYPAL 76543210987654321 INSTANT TRANSFER"
        ) == "paypal")
    }

    /// Un libellé qui ne nomme personne n'a pas de clé : sans ça, renommer un
    /// virement reçu renommait TOUS les virements reçus, qui portent le même
    /// libellé au mot près.
    @Test("a label that names nobody has no key", arguments: [
        "VIREMENT INSTANTANE CREDIT",
        "VIREMENT CREDIT",
        "PRELEVEMENT SEPA",
        "REMBOURSEMENT RECU",
    ])
    func railOnly(_ payee: String) {
        #expect(MerchantNames.key(payee).isEmpty)
    }

    /// Et un mot de rail dans le nom n'enlève pas le nom.
    @Test("one rail word beside a real name keeps the key")
    func railBesideName() {
        #expect(MerchantNames.key("VIREMENT INSTANTANE DE CREDIT MUTUEL") == "credit mutuel")
        #expect(MerchantNames.key("PRELEVEMENT DE ASSURANCE CREDIT") == "assurance credit")
    }

    /*
     * Ce que le registre du commerce ajoute au nom n'est pas le nom.
     *
     * Ces libellés sont inventés, mais la forme est celle de la banque : la
     * forme juridique derrière le nom, le numéro de caisse, le masque de la
     * carte collé au nom.
     */
    @Test("the paperwork around a name is not the name", arguments: [
        ("ACHAT CB LE COMPTOIR SRL 07.09.26 EUR          4,10 CARTE NO  123", "le comptoir"),
        ("PREL DE LE COMPTOIR SA, 1234567890123, 1234567890123", "le comptoir"),
        ("ACHAT CB LE COMPTOIR S.a, l. et Cie S.c.a, 07.09.26 EUR 4,10", "le comptoir"),
        ("ACHAT CB LE COMPTOIR GRENIER S, LE COMPTOIR, 07.09.26", "le comptoir grenier"),
        ("ACHAT CB SUPERMARCHE 1357 07.09.26 EUR         12,00 CARTE NO  123", "supermarche"),
        ("ACHAT CB CARTEPAY**4321* 07.09.26 EUR         10,00 CARTE NO  123", "cartepay"),
    ])
    func paperwork(_ payee: String, _ key: String) {
        #expect(MerchantNames.key(payee) == key)
    }

    /// Chaque coupe est bornée, parce qu'un nom perdu ne se voit pas.
    @Test("what may belong to the name is kept", arguments: [
        ("ACHAT CB LE COMPTOIR 87 07.09.26 EUR           4,10", "le comptoir 87"),
        ("ACHAT CB LE COMPTOIR 1971 07.09.26 EUR          4,10", "le comptoir 1971"),
        ("ACHAT CB SA MAJESTE 07.09.26 EUR          4,10", "sa majeste"),
        // La virgule part de la clé, pas le bénéficiaire qu'elle sépare.
        ("VIREMENT INSTANTANE A, JEANNE D", "a jeanne d"),
        ("VIREMENT INSTANTANE DE PAYPARTAGE A, JEANNE D", "paypartage a jeanne d"),
    ])
    func bounded(_ payee: String, _ key: String) {
        #expect(MerchantNames.key(payee) == key)
    }

    /*
     * La clé d'une clé est elle-même.
     *
     * C'est ce qui rend la remise à niveau des renommages (`rekeyMerchantNames`)
     * sûre : elle recalcule les clés à chaque lancement, donc elle ne doit rien
     * faire aux clés déjà à jour. Sans ce point fixe, chaque lancement rognerait
     * un peu plus le nom rangé en base.
     */
    @Test("the key of a key is itself, so the rekeying may run on every launch")
    func fixpoint() {
        for payee in [
            "ACHAT CB LE COMPTOIR SRL 07.09.26 EUR          4,10 CARTE NO  123",
            "PRELEVEMENT DE TELECOM SA REF : 9876543210987654321012345",
            "ACHAT CB SUPERMARCHE 1357 07.09.26 EUR         12,00",
            "ACHAT CB CARTEPAY**4321* 07.09.26 EUR         10,00",
            "VIREMENT INSTANTANE DE PAYPARTAGE A, JEANNE D",
        ] {
            let key = MerchantNames.key(payee)
            #expect(MerchantNames.key(key) == key)
        }
    }

    @Test("two merchants never share a key")
    func distinct() {
        #expect(MerchantNames.key("ACHAT CB SARL LE COMPTOIR 07.09.26 EUR 4,10")
            != MerchantNames.key("ACHAT CB BOULANGERIE DU PARC 27.08.26 EUR 4,50"))
    }

    @Test("case and accents do not split a merchant")
    func folding() {
        #expect(MerchantNames.key("ACHAT CB CAFÉ DU PARC 01.09.26")
            == MerchantNames.key("ACHAT CB Cafe du Parc 02.09.26"))
    }

    @Test("a name made only of a reference still has a key")
    func neverEmpty() {
        #expect(!MerchantNames.key("VIREMENT 12345678901234567").isEmpty)
    }

    /*
     * Le miroir d'un prêt n'est pas un autre commerçant.
     *
     * Il est écrit « ↳ » + le libellé de la ligne qu'il reflète, et la flèche
     * entrait dans la clé : la jambe débit trouvait le nom donné au prêt,
     * son miroir gardait le libellé brut de la banque. Une même échéance
     * s'affichait donc sous deux noms, dont un illisible.
     */
    @Test("a mirror shares the key of the row it mirrors")
    func mirror() {
        let paid = "PRELEVEMENT DE PRET ETUDIANT REF : 12345678901234"
        #expect(MerchantNames.key("↳ " + paid) == MerchantNames.key(paid))
        #expect(MerchantNames.key("↳ " + paid) == "pret etudiant")
    }
}

// MARK: - Annoncée, ou vraiment passée

/*
 * Une date promise n'est pas une date tenue.
 *
 * Le salaire annoncé pour le 28 quittait « en prévision » à 00:00 ce jour-là ;
 * la banque ne l'a comptabilisé qu'à 23:31. Vingt-trois heures durant
 * lesquelles l'app affirmait un mouvement qui n'avait pas eu lieu, sur la
 * seule foi du calendrier.
 */
@Suite("Announced, or actually settled")
struct AnnouncedTests {
    private let mine: Set<String> = ["FR7612345678901234567890123"]

    private func row(
        _ payee: String, on day: String, pending: Bool = false, amount: Double = 2_400
    ) -> Transaction {
        Transaction(
            id: UUID().uuidString, date: day, amount: amount, payee: payee, memo: nil,
            categoryName: nil, categoryEmoji: nil, accountName: "Compte courant",
            isTransfer: false, needsReview: false, isPending: pending, isScheduled: false
        )
    }

    private var today: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f.string(from: Date())
    }

    @Test("a row still named after one's own account has not been settled")
    func announced() {
        let announced = row("FR76 1234 5678 9012 3456 7890 123 DUPONT", on: today)
        #expect(announced.isAnnounced(among: mine))
        #expect(announced.isUpcoming(among: mine))
    }

    @Test("the day it is booked the bank names the payer, and it settles")
    func booked() {
        let booked = row("VIREMENT DE EMPLOYEUR EXEMPLE SA", on: today)
        #expect(!booked.isAnnounced(among: mine))
        #expect(!booked.isUpcoming(among: mine))
    }

    /// Les deux se lisent sur la même ligne, à une heure d'intervalle : c'est
    /// le libellé qui bascule, pas la date.
    @Test("the same date, two labels, two answers")
    func theLabelDecides() {
        #expect(row("FR76 1234 5678 9012 3456 7890 123 DUPONT", on: today).isUpcoming(among: mine))
        #expect(!row("VIREMENT DE EMPLOYEUR EXEMPLE SA", on: today).isUpcoming(among: mine))
    }

    /// Un virement écrit à la main nomme un compte par son nom, pas par son
    /// numéro — il ne doit pas passer pour une annonce.
    @Test("a hand-written transfer to one's own account is not an announcement")
    func handWritten() {
        #expect(!row("Transfer to Livret A", on: today).isAnnounced(among: mine))
    }

    @Test("a future date is still enough on its own")
    func future() {
        #expect(row("ACHAT CB BOULANGERIE DU PARC", on: "2099-01-01").isUpcoming(among: mine))
    }

    @Test("a ledger that knows no account number accuses nothing")
    func noAccounts() {
        #expect(!row("FR76 1234 5678 9012 3456 7890 123 DUPONT", on: today).isAnnounced(among: []))
    }

    /*
     * Ce qui reste à venir, et ce qui est déjà dépensé.
     *
     * Une carte en attente datée d'aujourd'hui était pliée sous « en
     * prévision », donc hors du groupe de sa journée et hors de son total :
     * la journée n'affichait que ses achats déjà comptabilisés. L'argent est
     * parti, seule l'écriture manque.
     */
    @Test("a card still pending today has already been spent")
    func pendingTodayIsSpent() {
        let charge = row("ACHAT CB SUPERETTE EXEMPLE", on: today, pending: true, amount: -24)
        #expect(charge.isUpcoming(among: mine))
        #expect(!charge.isToCome(among: mine))
    }

    @Test("the same charge dated tomorrow is still to come")
    func pendingTomorrowIsToCome() {
        #expect(row("ACHAT CB SUPERETTE EXEMPLE", on: "2099-01-01", pending: true, amount: -24)
            .isToCome(among: mine))
    }

    /*
     * Une entrée en prévision n'a rien apporté.
     *
     * Une attente de remboursement porte la date du jour où l'on s'est mis à
     * attendre. Comptée dans la journée, elle y ajoutait un argent que
     * personne n'a reçu — et le total du jour passait au vert un jour où
     * l'on n'avait fait que dépenser.
     */
    @Test("an incoming amount still pending today has not arrived")
    func pendingCreditTodayIsToCome() {
        let refund = row("Boutique", on: today, pending: true, amount: 89.64)
        #expect(refund.isUpcoming(among: mine))
        #expect(refund.isToCome(among: mine))
    }

    /// L'annonce garde son exception : la date est arrivée, le mouvement non.
    @Test("an announcement stays to come on the day it is promised")
    func announcedTodayIsToCome() {
        #expect(row("FR76 1234 5678 9012 3456 7890 123 DUPONT", on: today).isToCome(among: mine))
    }

    /*
     * Mais elle s'assied quand même dans sa journée.
     *
     * Hors du total, oui ; hors de l'écran, non. On saisit un remboursement
     * daté d'aujourd'hui et il disparaissait de la journée où on venait de
     * l'écrire, pendant que la dépense qu'il rembourse, en attente elle
     * aussi, s'affichait et se comptait.
     */
    @Test("an incoming amount awaited today keeps its day")
    func awaitedCreditKeepsItsDay() {
        #expect(row("Boutique", on: today, pending: true, amount: 89.64).isAwaited)
        // Une sortie en attente n'a jamais eu besoin de cette mention : elle
        // est comptée, c'est son total qui le dit.
        #expect(!row("Boutique", on: today, pending: true, amount: -24).isAwaited)
        // Comptabilisée, il n'y a plus rien à attendre.
        #expect(!row("Boutique", on: today, pending: false, amount: 89.64).isAwaited)
    }

    /// Une date encore devant n'a pas de journée où s'asseoir : l'ouvrir
    /// mettrait un « 1er janvier 2099 » au-dessus d'aujourd'hui.
    @Test("an incoming amount dated ahead stays folded away")
    func awaitedTomorrowStaysFolded() {
        #expect(!row("Boutique", on: "2099-01-01", pending: true, amount: 89.64).isAwaited)
    }
}

// MARK: - Ce qu'une ligne dit sous son nom

@Suite("Row subtitle")
struct RowSubtitleTests {
    /*
     * Un virement ne manque pas de catégorie : il n'en a pas.
     *
     * Les deux jambes portaient « Sans catégorie », le même mot que porte une
     * dépense qu'on a oublié de classer — donc une invitation à réparer
     * quelque chose qui n'est pas cassé. Et comme elles portent désormais le
     * même nom, c'est le compte qui les distingue, pas la date.
     */
    @Test("a transfer says what it is and which side it is")
    func transfer() {
        #expect(RowText.subtitle(
            title: "Mensualité prêt étudiant", category: nil,
            account: "Compte courant", when: "mer. 30 sept.", isTransfer: true
        ) == "Virement · Compte courant")
        #expect(RowText.subtitle(
            title: "Mensualité prêt étudiant", category: nil,
            account: "Prêt étudiant", when: "mer. 30 sept.", isTransfer: true
        ) == "Virement · Prêt étudiant")
    }

    @Test("an unfiled expense still asks to be filed")
    func unfiled() {
        #expect(RowText.subtitle(
            title: "Boulangerie du Parc", category: nil,
            account: "Compte courant", when: "lun. 5 oct.", isTransfer: false
        ) == "Sans catégorie · lun. 5 oct.")
    }

    @Test("a filed row shows its category")
    func filed() {
        #expect(RowText.subtitle(
            title: "Boulangerie du Parc", category: "Food / Courses",
            account: "Compte courant", when: "lun. 5 oct.", isTransfer: false
        ) == "Food / Courses · lun. 5 oct.")
    }

    /// Le titre vaut déjà la catégorie quand le libellé ne nomme personne.
    @Test("a category already in the title is not repeated")
    func noEcho() {
        #expect(RowText.subtitle(
            title: "Salaires", category: "Salaires",
            account: "Compte courant", when: "mar. 28 sept.", isTransfer: false
        ) == "mar. 28 sept.")
    }

    @Test("nothing to say on either side says nothing")
    func empty() {
        #expect(RowText.subtitle(
            title: "Virement", category: nil,
            account: "", when: "", isTransfer: true
        ) == "Virement")
    }
}

// MARK: - Demo ledger

@Suite("Demo ledger", .serialized)
struct DemoLedgerTests {
    private func freshStore(locale: String) throws -> LocalStore {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-demo-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        _ = try LocalBootstrap.run(on: store, locale: locale)
        return store
    }

    private func count(_ store: LocalStore, _ sql: String) throws -> Int {
        try store.database.scalar(sql)?.int ?? 0
    }

    /*
     * What App Review lands on after "Explore with sample data": four
     * accounts, a year of history filed into categories, a plan and a
     * portfolio — in whatever language the categories were seeded in.
     */
    @Test("fills a fresh ledger in every language", arguments: ["fr_FR", "en_US", "it_IT", "es_ES", "nl_NL", "ca_ES", "de_DE", "pt_PT"])
    func fills(_ locale: String) throws {
        let store = try freshStore(locale: locale)
        try LocalDemo.seed(into: store)

        #expect(try count(store, "SELECT count(*) FROM accounts") == 4)
        #expect(try count(store, "SELECT count(*) FROM transactions") > 150)
        #expect(try count(store, "SELECT count(*) FROM holdings") == 2)
        #expect(try count(store, "SELECT count(*) FROM monthly_budgets") == 10)
        // Every row but the two left for the review queue has a category —
        // transfers aside, which have none by design.
        #expect(try count(store, "SELECT count(*) FROM transactions WHERE category_id IS NULL AND transfer_pair_id IS NULL") == 2)
        // The loan's instalments are paired, so its remaining capital moves.
        #expect(try count(store, "SELECT count(*) FROM transactions t JOIN accounts a ON a.id = t.account_id WHERE a.kind = 'loan' AND t.transfer_pair_id IS NOT NULL") >= 12)
        #expect(try count(store, "SELECT count(*) FROM transactions WHERE substr(occurred_at, 1, 10) > date('now')") == 0)
        #expect(LocalDemo.isActive(in: store))
    }

    @Test("keeps the balance invariant every write relies on")
    func invariant() throws {
        let store = try freshStore(locale: "fr_FR")
        try LocalDemo.seed(into: store)
        let broken = try count(store, """
            SELECT count(*) FROM accounts a
            WHERE a.kind IN ('checking', 'savings')
              AND abs(a.opening_balance + coalesce((SELECT sum(amount) FROM transactions t
                     WHERE t.account_id = a.id AND t.deleted_at IS NULL), 0) - a.current_balance) > 0.005
            """)
        #expect(broken == 0)
        /*
         * Un solde qui ressemble à un vrai compte : c'est ce que l'App Review
         * n'avait pas vu, et la raison d'être de cette ligne.
         *
         * Le chiffre exact, lui, bouge dès qu'on ajoute un marchand à la
         * démo. Figé au centime, il faisait échouer l'épreuve pour la
         * présentation et non pour le solde — et l'égalité qui compte est
         * au-dessus : elle se dérive, elle ne se recopie pas.
         */
        let checking = try store.database.scalar(
            "SELECT current_balance FROM accounts WHERE kind = 'checking'"
        )?.double ?? 0
        #expect(checking > 500 && checking < 10_000, "solde de demo : \(checking)")
    }

    @Test("leaving the demo empties the ledger and keeps the categories")
    func erase() throws {
        let store = try freshStore(locale: "fr_FR")
        let categories = try count(store, "SELECT count(*) FROM categories")
        try LocalDemo.seed(into: store)
        try LocalDemo.erase(from: store)

        #expect(try count(store, "SELECT count(*) FROM accounts") == 0)
        #expect(try count(store, "SELECT count(*) FROM transactions") == 0)
        #expect(try count(store, "SELECT count(*) FROM categories") == categories)
        #expect(!LocalDemo.isActive(in: store))
    }

    /*
     * Payer pendant une démonstration n'écrit pas dans la démonstration.
     *
     * Un vrai paiement s'est retrouvé parmi les fausses lignes : les chemins
     * de Wallet prenaient `LocalStore.shared`, qui est le fichier AFFICHÉ.
     * C'est le seul endroit de l'app où le fichier à ouvrir ne suit pas ce
     * qu'on regarde, donc le seul à vérifier.
     */
    @Test("un paiement de Wallet va dans le vrai fichier, pas dans la démonstration")
    func walletKeepsToTheRealLedger() throws {
        let key = "florin.demoLedger"
        let was = UserDefaults.standard.bool(forKey: key)
        defer {
            UserDefaults.standard.set(was, forKey: key)
            LocalStore.forget()
        }

        UserDefaults.standard.set(true, forKey: key)
        LocalStore.forget()
        #expect(LocalStore.shared?.url.lastPathComponent == "florin-demo.db")
        #expect(LocalStore.realLedger?.url.lastPathComponent == "florin.db")

        UserDefaults.standard.set(false, forKey: key)
        LocalStore.forget()
        // Hors démonstration, c'est la même connexion : rien n'est ouvert deux fois.
        #expect(LocalStore.realLedger === LocalStore.shared)
    }
}

// MARK: - Month names

@Suite("Month names")
struct MonthNameTests {
    /*
     * The plan's month reads in the app's language. The overview's locale tag
     * once knew only French and Dutch, so every other language got English
     * months — "September 2026" on a Catalan screen.
     */
    @Test("September, in every language the app ships", arguments: [
        ("fr", "septembre"), ("en", "September"), ("nl", "september"),
        ("it", "settembre"), ("es", "septiembre"), ("ca", "setembre"),
        ("de", "September"), ("pt", "setembro"), ("tr", "Eylül"),
    ])
    func september(_ language: String, _ expected: String) {
        let label = MonthLabel.long("2026-09", locale: Strings.tag(for: language))
        #expect(label.lowercased().contains(expected.lowercased()), "\(language): \(label)")
    }
}

// MARK: - Filing a refund

/*
 * A shop's credit belongs with the shop, not with a month's earnings.
 *
 * The sign guard read both ways: money out could not be earnings, and money
 * in could not be spending. The second half made the ledger's own answer
 * unreachable for a refund — the only categories left were the income ones,
 * so a shirt sent back arrived as income and the shirt stayed at full price.
 */
@Suite("Refunds")
struct RefundTests {
    private func ledger() throws -> (LocalStore, account: String, clothes: String, extra: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-refund-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        let spending = UUID().uuidString, earning = UUID().uuidString
        let clothes = UUID().uuidString, extra = UUID().uuidString
        try store.database.exec("""
        INSERT INTO category_groups (id, name, kind) VALUES ('\(spending)', 'Envies', 'expense');
        INSERT INTO category_groups (id, name, kind) VALUES ('\(earning)', 'Revenus', 'income');
        INSERT INTO categories (id, group_id, name) VALUES ('\(clothes)', '\(spending)', 'Vêtements');
        INSERT INTO categories (id, group_id, name) VALUES ('\(extra)', '\(earning)', 'Gains');
        INSERT INTO accounts (id, name, kind, currency) VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        """)
        return (store, account, clothes, extra)
    }

    @discardableResult
    private func row(
        _ store: LocalStore, _ account: String, _ payee: String, _ amount: Double,
        category: String?, review: Int = 0
    ) throws -> String {
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, category_id)
            VALUES (?, ?, '2026-08-05', ?, 'EUR', ?, ?, 'enable_banking', 'cleared', ?, ?)
            """,
            [.text(id), .text(account), .real(amount), .text(payee),
             .text(payee.lowercased()), .integer(Int64(review)),
             category.map { SQLiteValue.text($0) } ?? .null]
        )
        return id
    }

    /*
     * Un centime porte une direction que zéro n'a pas.
     *
     * La feuille de saisie interroge le catégoriseur dès trois lettres du
     * bénéficiaire, souvent avant le montant. À zéro, `fits` laisse passer
     * les catégories de recettes — `-0.0 >= 0` est vrai — donc une dépense
     * pouvait se faire proposer « Gains ». D'où le centime signé plutôt que
     * le silence : la direction est dite, la taille ne l'est pas encore.
     */
    @Test("a signed penny rules out earnings where zero cannot")
    func aPennyCarriesTheDirection() throws {
        let (store, account, _, extra) = try ledger()
        for _ in 0..<3 { try row(store, account, "Boutique Centre", 24.90, category: extra) }

        let memory = try LocalCategoriser.remember(store: store)
        // Sans direction, la seule réponse du grand livre est une recette.
        #expect(LocalCategoriser.suggest(
            memory, payee: "Boutique Centre", amount: 0, accountId: account
        )?.categoryId == extra)
        // Avec elle, cette réponse n'est plus recevable.
        #expect(LocalCategoriser.suggest(
            memory, payee: "Boutique Centre", amount: -0.01, accountId: account
        ) == nil)
    }

    /*
     * Le total pèse ce que le compte compte.
     *
     * La liste se pagine : additionner les lignes rendues donnerait le total
     * de la première page, faux et invisible. La somme sort donc de la même
     * requête et du même filtre que le compte.
     */
    @Test("the page's total weighs every matching row, not the page")
    func pageSumCoversTheWholeFilter() throws {
        let (store, account, clothes, _) = try ledger()
        try row(store, account, "Boutique Centre", -10, category: clothes)
        try row(store, account, "Boutique Centre", -5.50, category: clothes)
        try row(store, account, "Pressing du coin", -3, category: clothes)

        var filter = TxFilter()
        filter.search = "Boutique"
        let page = try LocalLedger.page(store: store, filter: filter, offset: 0, limit: 1)
        #expect(page.transactions.count == 1)
        #expect(page.total == 2)
        #expect(page.sum == -15.50)
    }

    /// Six purchases at one shop, then the shop pays one of them back.
    ///
    /// The suggestion is what is asserted, not the write: a credit whose label
    /// shares only the merchant's words sits below the apply threshold and
    /// goes to review, where this is the category offered.
    @Test("a shop's credit is matched to the shop, not to income")
    func creditGoesToTheShop() throws {
        let (store, account, clothes, extra) = try ledger()
        for _ in 0..<6 {
            try row(store, account, "ACHAT CB LE COMPTOIR VIA ROMA", -39.90, category: clothes)
        }
        try row(store, account, "VIREMENT INSTANTANE CREDIT", 50, category: extra)

        let memory = try LocalCategoriser.remember(store: store)
        let hit = LocalCategoriser.suggest(
            memory, payee: "CREDIT CARTE BANCAIRE LE COMPTOIR VIA ROMA",
            amount: 39.90, accountId: account
        )
        #expect(hit?.categoryId == clothes)
    }

    /// The same shop, the same label it always sends: the ledger has answered
    /// this one before, so the refund is filed unattended.
    @Test("a credit whose label the ledger knows is filed without asking")
    func knownCreditIsFiled() throws {
        let (store, account, clothes, _) = try ledger()
        for _ in 0..<4 {
            try row(store, account, "LE COMPTOIR VIA ROMA", -39.90, category: clothes)
        }
        let refund = try row(
            store, account, "LE COMPTOIR VIA ROMA", 39.90, category: nil, review: 1
        )
        _ = try LocalCategoriser.backfill(store: store)

        let filed = try store.database.scalar(
            "SELECT category_id FROM transactions WHERE id = ?", [.text(refund)]
        )?.string
        #expect(filed == clothes)
    }

    /// The half of the guard that was there for a reason: a transfer out
    /// carrying the owner's own name used to match the salary rows. With only
    /// earnings in the past, money leaving has no candidate at all.
    @Test("money leaving is never matched to income")
    func debitIsNeverIncome() throws {
        let (store, account, _, extra) = try ledger()
        for _ in 0..<6 {
            try row(store, account, "VIREMENT INSTANTANE DE JEAN MARTIN", 500, category: extra)
        }

        let memory = try LocalCategoriser.remember(store: store)
        let hit = LocalCategoriser.suggest(
            memory, payee: "VIREMENT INSTANTANE A JEAN MARTIN",
            amount: -500, accountId: account
        )
        #expect(hit == nil)
    }
}

// MARK: - The radar for what repeats

/*
 * A subscription is recognised by its words, not by its label.
 *
 * The grouping was the bank's own label with the case taken off, and a card
 * label carries the date of the charge and the number of the card — so every
 * instalment of one subscription arrived under a different name and the radar
 * found nothing at all.
 */
@Suite("Category hints")
struct CategoryHintTests {
    private func ledger() throws -> (LocalStore, account: String, food: String, gifts: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-hint-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        let spending = UUID().uuidString
        let food = UUID().uuidString, gifts = UUID().uuidString
        try store.database.exec("""
        INSERT INTO category_groups (id, name, kind) VALUES ('\(spending)', 'Besoins', 'expense');
        INSERT INTO categories (id, group_id, name) VALUES ('\(food)', '\(spending)', 'Courses');
        INSERT INTO categories (id, group_id, name) VALUES ('\(gifts)', '\(spending)', 'Cadeaux');
        INSERT INTO accounts (id, name, kind, currency) VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        """)
        return (store, account, food, gifts)
    }

    private func row(
        _ store: LocalStore, _ account: String, _ payee: String, _ amount: Double, category: String?
    ) throws {
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, payee, normalized_payee, source, category_id)
            VALUES (?, ?, '2026-05-04T10:00:00Z', ?, ?, ?, 'enable_banking', ?)
            """,
            [
                .text(UUID().uuidString), .text(account), .real(amount),
                .text(payee), .text(LocalLedger.normalize(payee)),
                category.map { .text($0) } ?? .null,
            ]
        )
    }

    /// Le cas qui a motivé la proposition : le moteur tient la bonne réponse et
    /// se tait, parce qu'il ne classe qu'au-dessus de 0,80. Un mot venu d'une
    /// autre catégorie suffit à diviser le score sans rendre le candidat faux.
    @Test("a candidate too weak to file is still worth offering")
    func weakCandidateIsOffered() throws {
        let (store, account, food, gifts) = try ledger()
        for _ in 0..<3 { try row(store, account, "ACHAT CB PANETTERIA AURORA", -4.20, category: food) }
        try row(store, account, "BOUTIQUE GIRASOLE", -22.00, category: gifts)

        let memory = try LocalCategoriser.remember(store: store)
        // L'ordre des mots ne change rien au chemin par les mots, qui ne lit
        // que des ensembles — mais « Panetteria Aurora » suivi d'autre chose
        // serait le même marchand écrit plus long, et le chemin par l'identité
        // trancherait avant d'en arriver là. Voir `prefixedLabelIsTheSameMerchant`.
        let hit = CategoryHint.suggest(
            memory, payee: "Panetteria Girasole Aurora", amount: -3.80, accountId: account
        )
        #expect(hit?.categoryId == food)
        #expect((hit?.confidence ?? 1) < LocalCategoriser.applyThreshold)
        #expect((hit?.confidence ?? 0) >= CategoryHint.floor)
    }

    /*
     * Un mot vu une seule fois pèse autant qu'une habitude.
     *
     * La concentration d'un mot se mesure sur ses occurrences : vu une fois,
     * il est par construction « concentré à 100 % » sur la catégorie où on l'a
     * vu, et son poids écrase des mots vus dix fois. C'est ainsi qu'une
     * boulangerie connue de longue date s'est fait proposer « Cadeaux » par un
     * mot emprunté à un fleuriste. Amortir la concentration corrige ce cas-là
     * et en casse autant d'autres — mesuré, c'est un jeu à somme nulle — donc
     * le moteur ne tranche pas : il propose, et le geste reste à la personne.
     */
    @Test("a word seen once can outrank a habit, which is why nothing is applied")
    func oneSightingCanMislead() throws {
        let (store, account, food, gifts) = try ledger()
        for _ in 0..<3 { try row(store, account, "ACHAT CB PANETTERIA AURORA", -4.20, category: food) }
        try row(store, account, "BOUTIQUE GIRASOLE", -22.00, category: gifts)

        let memory = try LocalCategoriser.remember(store: store)
        let hit = CategoryHint.suggest(
            memory, payee: "Panetteria Girasole", amount: -3.80, accountId: account
        )
        // Proposé, jamais appliqué : c'est toute la différence entre les deux.
        #expect(hit != nil)
        #expect((hit?.confidence ?? 1) < LocalCategoriser.applyThreshold)
    }

    /*
     * Le même libellé, mot pour mot, vu une seule fois et jamais classé
     * autrement : la deuxième fois, la personne ne ressaisit rien.
     *
     * C'est le cas qui tombait pile dans l'angle mort — 0,79 pour un seuil à
     * 0,80. L'écran montrait le nom et le logo du marchand et laissait la
     * catégorie vide, ce qui donnait raison à qui trouvait cela étrange.
     */
    @Test("a label seen once and never filed otherwise is enough to file")
    func oneUnanimousExactLabelIsEnough() throws {
        let (store, account, food, _) = try ledger()
        try row(store, account, "Le Comptoir - Via Roma", -12.97, category: food)

        let memory = try LocalCategoriser.remember(store: store)
        let hit = LocalCategoriser.suggest(
            memory, payee: "Le Comptoir - Via Roma", amount: -3.35, accountId: account
        )
        #expect(hit?.categoryId == food)
        #expect((hit?.confidence ?? 0) >= LocalCategoriser.applyThreshold)
    }

    /*
     * Mais un libellé classé de deux façons différentes, une fois chacune,
     * reste un tirage au sort — l'appliquer reviendrait à en appliquer le
     * résultat. Mesuré, c'est la condition qui rend le gain intéressant :
     * sans elle on gagne 145 lignes pour 37 fausses au lieu de 124 pour 24.
     */
    @Test("the same label filed two ways once each is only offered")
    func oneExampleEachWayIsNotEnough() throws {
        let (store, account, food, gifts) = try ledger()
        try row(store, account, "Le Comptoir - Via Roma", -12.97, category: food)
        try row(store, account, "Le Comptoir - Via Roma", -12.97, category: gifts)

        let memory = try LocalCategoriser.remember(store: store)
        let hit = LocalCategoriser.suggest(
            memory, payee: "Le Comptoir - Via Roma", amount: -3.35, accountId: account
        )
        #expect(hit != nil)
        #expect((hit?.confidence ?? 1) < LocalCategoriser.applyThreshold)
    }

    /*
     * Le relevé coupe le nom du marchand, Apple Pay non — et c'est le même
     * marchand. Le libellé entier n'a donc pas la même empreinte de mots que
     * le libellé tronqué, et le mot en trop peut même désigner quelqu'un
     * d'autre : la tape quotidienne d'une boulangerie se faisait répondre
     * « Cadeaux », par un mot emprunté à un fleuriste, et restait sans
     * catégorie chaque jour.
     */
    @Test("a longer label of a known merchant is that merchant")
    func prefixedLabelIsTheSameMerchant() throws {
        let (store, account, food, gifts) = try ledger()
        for _ in 0..<3 {
            try row(
                store, account,
                "ACHAT CB PANETTERIA AURORA 04.05.26 EUR 4,20 CARTE NO 123", -4.20,
                category: food
            )
        }
        try row(store, account, "ACHAT CB FIORERIA CENTRALE", -22.00, category: gifts)

        let memory = try LocalCategoriser.remember(store: store)
        let hit = LocalCategoriser.suggest(
            memory, payee: "Panetteria Aurora Centrale", amount: -3.80, accountId: account
        )
        #expect(hit?.categoryId == food)
        #expect((hit?.confidence ?? 0) >= LocalCategoriser.applyThreshold)
    }

    /// Mais un marchand que le passé classe de deux façons ne tranche rien :
    /// l'identité ne sert qu'à l'unanimité, et la main revient aux mots.
    @Test("a merchant filed two ways is left to the words")
    func mixedMerchantIsNotFiled() throws {
        let (store, account, food, gifts) = try ledger()
        for _ in 0..<2 { try row(store, account, "PANETTERIA AURORA", -12.97, category: food) }
        for _ in 0..<2 {
            // La forme juridique est de la paperasse : les deux libellés
            // portent donc la même clé de marchand, pour deux catégories.
            try row(store, account, "PANETTERIA AURORA SARL CENTRO", -12.97, category: gifts)
        }

        let memory = try LocalCategoriser.remember(store: store)
        let hit = LocalCategoriser.suggest(
            memory, payee: "Panetteria Aurora Nuova", amount: -3.35, accountId: account
        )
        #expect((hit?.confidence ?? 1) < LocalCategoriser.applyThreshold)
    }

    /*
     * Le deuxième nom existait, et il était jeté.
     *
     * Un libellé que le passé classe de deux façons ne donne pas de certitude,
     * mais il donne deux réponses — et la liste des soixante catégories ne les
     * connaît pas. La courte liste les rend dans l'ordre, et sa tête est
     * exactement ce que `suggest` aurait répondu : proposer ne peut donc pas
     * contredire ce que l'application aurait classé toute seule.
     */
    @Test("the shortlist keeps the runner-up and leads with the single answer")
    func shortlistKeepsTheRunnerUp() throws {
        let (store, account, food, gifts) = try ledger()
        for _ in 0..<2 { try row(store, account, "Le Comptoir Via Roma", -12.97, category: food) }
        try row(store, account, "Le Comptoir Grenier", -12.97, category: gifts)

        let memory = try LocalCategoriser.remember(store: store)
        let ranked = LocalCategoriser.shortlist(
            memory, payee: "Le Comptoir Centre", amount: -3.35, accountId: account
        )
        #expect(Set(ranked.map(\.categoryId)) == Set([food, gifts]))
        #expect(ranked.first?.categoryId == LocalCategoriser.suggest(
            memory, payee: "Le Comptoir Centre", amount: -3.35, accountId: account
        )?.categoryId)
        // Un ordre qui n'ordonne rien mettrait le moins sûr en tête.
        #expect(zip(ranked, ranked.dropFirst()).allSatisfy { $0.confidence >= $1.confidence })
    }

    /// Un libellé dont aucun mot n'a de passé ne propose rien : mieux vaut la
    /// liste complète qu'un nom tiré au hasard.
    @Test("a merchant the ledger has never seen proposes nothing")
    func unknownMerchantProposesNothing() throws {
        let (store, account, food, _) = try ledger()
        for _ in 0..<3 { try row(store, account, "ACHAT CB PANETTERIA ROMA", -4.20, category: food) }

        let memory = try LocalCategoriser.remember(store: store)
        #expect(CategoryHint.suggest(
            memory, payee: "Zzyrkan Vittore", amount: -6.50, accountId: account
        ) == nil)
    }

    /// Le plancher n'est pas décoratif : en dessous, le candidat ne vaut pas
    /// mieux qu'un tirage au sort et n'a rien à faire en tête de liste.
    @Test("the floor sits below the filing threshold and above nothing")
    func floorIsBetweenSilenceAndFiling() {
        #expect(CategoryHint.floor > 0)
        #expect(CategoryHint.floor < LocalCategoriser.applyThreshold)
    }

    /// Ce qui est déjà classé ne se fait pas proposer autre chose, et un
    /// virement interne n'est pas une dépense à ranger.
    @Test("a filed row and a transfer are left alone")
    func filedRowsAreLeftAlone() {
        let categories = [Category(
            id: "c1", name: "Courses", emoji: nil, groupName: "Besoins",
            linkedLoanAccountId: nil, groupKind: "expense"
        )]
        let filed = Transaction(
            id: "t1", date: "2026-05-04T10:00:00Z", amount: -4.20, payee: "Panetteria",
            memo: nil, categoryName: "Courses", categoryEmoji: nil, accountName: "CCP",
            isTransfer: false, needsReview: false, isPending: false, isScheduled: false,
            accountId: "a1", categoryId: "c1"
        )
        #expect(CategoryHint.categories(for: filed, in: categories).isEmpty)

        let transfer = Transaction(
            id: "t2", date: "2026-05-04T10:00:00Z", amount: -4.20, payee: "Panetteria",
            memo: nil, categoryName: nil, categoryEmoji: nil, accountName: "CCP",
            isTransfer: true, needsReview: false, isPending: false, isScheduled: false,
            accountId: "a1", categoryId: nil
        )
        #expect(CategoryHint.categories(for: transfer, in: categories).isEmpty)
    }
}

@Suite("Une mensualité vue depuis le prêt")
struct DebtRepaymentRowTests {
    private func row(amount: Double, kind: String?) -> Transaction {
        var tx = Transaction(
            id: "t1", date: "2026-03-02T00:00:00Z", amount: amount,
            payee: "\u{21B3} PRELEVEMENT CREDIT MAISON", memo: nil,
            categoryName: nil, categoryEmoji: nil, accountName: "Prêt",
            isTransfer: true, needsReview: false, isPending: false, isScheduled: false,
            accountId: "a1", categoryId: nil
        )
        tx.accountKind = kind
        return tx
    }

    @Test("du capital parti de la dette, pas de l'argent reçu")
    func positiveOnALoanIsARepayment() {
        #expect(row(amount: 165.13, kind: "loan").isDebtRepayment)
        #expect(
            RowText.subtitle(
                title: "Crédit Maison", category: nil, account: "Prêt", when: "2 mars",
                isTransfer: true, isDebtRepayment: true
            ) == "Capital remboursé · 2 mars"
        )
    }

    @Test("ailleurs, un crédit reste un crédit")
    func elsewhereAPositiveIsIncome() {
        // La même ligne sur un compte courant est bien une rentrée, et sur le
        // prêt un débit — une mise à disposition — reste un débit.
        #expect(!row(amount: 165.13, kind: "checking").isDebtRepayment)
        #expect(!row(amount: -165.13, kind: "loan").isDebtRepayment)
        // Et un grand livre servi par le serveur, qui n'envoie pas le genre du
        // compte, retrouve simplement le comportement d'avant.
        #expect(!row(amount: 165.13, kind: nil).isDebtRepayment)
        #expect(
            RowText.subtitle(
                title: "Crédit Maison", category: nil, account: "CCP", when: "2 mars",
                isTransfer: true
            ) == "Virement · CCP"
        )
    }
}

@Suite("Subscriptions")
struct SubscriptionTests {
    private func ledger() throws -> (LocalStore, account: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-subs-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency) VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        """)
        return (store, account)
    }

    /// `daysAgo` days back, as the ledger writes a day.
    private func day(_ daysAgo: Int) -> String {
        let date = Calendar(identifier: .gregorian)
            .date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
        return LocalQueries.dayFormatter.string(from: date)
    }

    private func charge(
        _ store: LocalStore, _ account: String, _ label: String, _ amount: Double, daysAgo: Int
    ) throws {
        try store.database.run(
            """
            INSERT INTO transactions (id, account_id, occurred_at, amount, currency, payee,
                normalized_payee, source, status, is_pending)
            VALUES (?, ?, ?, ?, 'EUR', ?, ?, 'enable_banking', 'cleared', 0)
            """,
            [.text(UUID().uuidString), .text(account), .text("\(day(daysAgo))T00:00:00Z"),
             .real(amount), .text(label), .text(LocalLedger.normalize(label))]
        )
    }

    @Test("a monthly charge is found even when the label carries the date and the card")
    func labelNoiseDoesNotHideIt() throws {
        let (store, account) = try ledger()
        for month in 0..<6 {
            let daysAgo = 15 + month * 30
            try charge(
                store, account,
                "ACHAT CB LE COMPTOIR VIA ROMA \(day(daysAgo)) CARTE NUMERO 4979",
                -9.99, daysAgo: daysAgo
            )
        }

        let matches = try LocalAnalysis.subscriptions(store.database)
        #expect(matches.count == 1)
        #expect(matches.first?.amount == 9.99)
        #expect(matches.first?.samples == 6)
        #expect(matches.first?.annualCost == 119.88)
    }

    /// A café most weeks averages seven days between visits without being a
    /// subscription — the beat has to be kept, not merely averaged.
    @Test("a shop visited whenever is not a subscription")
    func irregularVisitsAreNotASubscription() throws {
        let (store, account) = try ledger()
        for daysAgo in [3, 4, 5, 26, 27, 52, 53, 54] {
            try charge(store, account, "ACHAT CB CHEZ ROSA", -4.50, daysAgo: daysAgo)
        }

        #expect(try LocalAnalysis.subscriptions(store.database).isEmpty)
    }

    /*
     * Quatre mensualités égales, c'est aussi un achat en quatre fois.
     *
     * Florin connaît ses propres échéanciers : ces lignes portent un
     * `instalment_plan_id`, et le radar n'a donc rien à deviner. Sans cette
     * exclusion, un achat de 136 € payé en quatre fois était annoncé comme
     * 408 € par an, pour toujours.
     */
    @Test("an instalment plan is not a subscription")
    func instalmentPlanIsNotASubscription() throws {
        let (store, account) = try ledger()
        let plan = UUID().uuidString
        for instalment in 0..<4 {
            let daysAgo = 5 + instalment * 30
            try store.database.run(
                """
                INSERT INTO transactions (id, account_id, occurred_at, amount, currency, payee,
                    normalized_payee, source, status, is_pending, instalment_plan_id)
                VALUES (?, ?, ?, ?, 'EUR', ?, ?, 'enable_banking', 'cleared', 0, ?)
                """,
                [.text(UUID().uuidString), .text(account), .text("\(day(daysAgo))T00:00:00Z"),
                 .real(-34), .text("ACHAT CB LE COMPTOIR"),
                 .text(LocalLedger.normalize("ACHAT CB LE COMPTOIR")), .text(plan)]
            )
        }

        #expect(try LocalAnalysis.subscriptions(store.database).isEmpty)
    }

    /*
     * Une série qui s'est arrêtée ne coûte plus rien par an.
     *
     * Un paiement fractionné que la banque n'annonce pas comme tel n'a aucune
     * marque : il ressemble trait pour trait à un abonnement. Ce qui finit par
     * le trahir, c'est qu'il s'arrête — et le même raisonnement rend sa
     * projection annuelle à un abonnement résilié.
     */
    @Test("a run that stopped is no longer charged for the year")
    func afinishedRunIsDropped() throws {
        let (store, account) = try ledger()
        // Quatre mensualités, la dernière il y a plus de quatre mois.
        for instalment in 0..<4 {
            try charge(
                store, account, "ACHAT CB LE COMPTOIR", -34,
                daysAgo: 130 + instalment * 30
            )
        }

        #expect(try LocalAnalysis.subscriptions(store.database).isEmpty)
    }

    /// Mais un prélèvement en retard d'un cycle court toujours.
    @Test("a late charge does not retire a live subscription")
    func aLateChargeStillCounts() throws {
        let (store, account) = try ledger()
        for month in 0..<5 {
            try charge(store, account, "PRELEVEMENT LE COMPTOIR", -9.99, daysAgo: 40 + month * 30)
        }

        #expect(try LocalAnalysis.subscriptions(store.database).count == 1)
    }

    /// Two payments is a coincidence, and a price that moves every month is
    /// not one price.
    @Test("two charges, or a moving amount, are not enough")
    func thinEvidenceIsRefused() throws {
        let (store, account) = try ledger()
        try charge(store, account, "ACHAT CB CHEZ ROSA", -12, daysAgo: 20)
        try charge(store, account, "ACHAT CB CHEZ ROSA", -12, daysAgo: 50)
        for month in 0..<5 {
            let daysAgo = 10 + month * 30
            try charge(
                store, account, "PRELEVEMENT LE COMPTOIR",
                -(20 + Double(month) * 6), daysAgo: daysAgo
            )
        }

        #expect(try LocalAnalysis.subscriptions(store.database).isEmpty)
    }
}

// MARK: - The catalogue the screens read

/*
 * A language ships when every screen can speak it, not when its file exists.
 *
 * The two resources are written by hand, one language at a time, and a key
 * that was added to English and forgotten elsewhere shows up as a French
 * sentence on a Turkish screen — or, for the seed, as an English category
 * list in a freshly installed app. Both are silent at runtime: the lookup
 * falls back rather than failing, which is right in front of a user and
 * useless to the author.
 */
@Suite("Translations")
struct TranslationTests {
    /// `Bundle.main`, as the app itself reads them: the tests are hosted
    /// inside Florin, and the resources are the app's, not the bundle's.
    private func catalogue() throws -> [String: [String: String]] {
        let url = try #require(Bundle.main.url(forResource: "Strings", withExtension: "json"))
        return try JSONDecoder().decode([String: [String: String]].self, from: Data(contentsOf: url))
    }

    @Test("every language has every key English has")
    func parity() throws {
        let all = try catalogue()
        let english = try #require(all["en"])
        for (language, table) in all where language != "en" {
            let missing = Set(english.keys).subtracting(table.keys).sorted()
            let extra = Set(table.keys).subtracting(english.keys).sorted()
            #expect(missing.isEmpty, "\(language) is missing \(missing.count): \(missing.prefix(5))")
            #expect(extra.isEmpty, "\(language) has \(extra.count) English doesn't: \(extra.prefix(5))")
        }
    }

    /// A dropped `{amount}` reads as a sentence with a hole in it.
    @Test("every translation keeps its placeholders")
    func placeholders() throws {
        let all = try catalogue()
        let english = try #require(all["en"])
        for (language, table) in all where language != "en" {
            for (key, source) in english {
                guard let translation = table[key] else { continue }
                #expect(Self.names(source) == Self.names(translation),
                        "\(language)/\(key): \(Self.names(translation)) vs \(Self.names(source))")
            }
        }
    }

    @Test("every language seeds its own categories")
    func seeds() throws {
        let languages = Set(try catalogue().keys)
        let url = try #require(
            Bundle.main.url(forResource: "SeedCategories", withExtension: "json"))
        let seeds = try JSONDecoder()
            .decode([String: [LocalBootstrap.SeedGroup]].self, from: Data(contentsOf: url))
        #expect(Set(seeds.keys) == languages)
        let english = try #require(seeds["en"])
        for (language, groups) in seeds {
            #expect(groups.count == english.count, "\(language): \(groups.count) groups")
            #expect(groups.flatMap(\.categories).count == english.flatMap(\.categories).count,
                    "\(language): categories")
        }
    }

    private static func names(_ text: String) -> Set<String> {
        var found: Set<String> = []
        var name: String?
        for character in text {
            if character == "{" { name = "" } else if character == "}" {
                if let name, !name.isEmpty { found.insert(name) }
                name = nil
            } else if name != nil {
                name?.append(character)
            }
        }
        return found
    }
}

// MARK: - Ce que le mois compte comme dépensé

@Suite("Le mois en cours compte les tapes en attente")
struct PendingCountsThisMonthTests {
    /*
     * « Quotidien 0 € » un 2 novembre avec quatre paiements faits.
     *
     * La banque comptabilise une carte en un à trois jours ouvrés, un pont en
     * prend cinq : le mois en cours lisait zéro pendant que l'argent était
     * parti, et le reste à vivre annonçait plus qu'il n'en restait. Une tape
     * DATÉE AU PASSÉ compte ; une échéance à venir du même mois, non — elle
     * appartient à « Fin de mois ».
     */
    @Test("une tape d'hier compte, une échéance de la semaine prochaine non")
    func pastPendingCounts() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-pending-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        let group = UUID().uuidString, salary = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency, current_balance, opening_balance, display_order)
          VALUES ('\(account)', 'Compte courant', 'checking', 'EUR', 1000, 1000, 0);
        INSERT INTO category_groups (id, name, kind) VALUES ('\(group)', 'Revenus', 'income');
        INSERT INTO categories (id, group_id, name) VALUES ('\(salary)', '\(group)', 'Salaires');
        INSERT INTO category_groups (id, name, kind) VALUES ('depenses', 'Envies', 'expense');
        INSERT INTO categories (id, group_id, name) VALUES ('cadeaux', 'depenses', 'Cadeaux');
        """)

        func write(_ payee: String, _ amount: Double, _ dayOffset: Int, pending: Bool,
                   category: String? = nil) throws {
            try store.database.run(
                """
                INSERT INTO transactions
                    (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                     category_id, source, status, is_pending, needs_review)
                VALUES (?, ?, date('now', ?) || 'T12:00:00Z', ?, 'EUR', ?, ?, ?, ?, ?, ?, 0)
                """,
                [
                    .text(UUID().uuidString), .text(account),
                    .text("\(dayOffset) days"), .real(amount), .text(payee),
                    .text(LocalLedger.normalize(payee)),
                    category.map { SQLiteValue.text($0) } ?? .null,
                    .text(pending ? LocalWallet.source : "manual"),
                    .text(pending ? "scheduled" : "cleared"), .integer(pending ? 1 : 0),
                ]
            )
        }

        // Le salaire au 1er du mois en cours. L'échéance « dans deux jours »
        // est écartée dans tous les cas : par la date si elle tombe encore ce
        // mois-ci, par le mois si elle déborde sur le suivant.
        let today = Calendar(identifier: .gregorian).component(.day, from: Date())
        try write("Salaire", 2000, 1 - today, pending: false, category: salary)
        try write("Cave du Coin", -22.50, 0, pending: true)
        try write("Abonnement", -10, 2, pending: true)

        let month = try LocalQueries.leftToSpend(store.database)
        #expect(month.monthSpent == 22.50)
        #expect(month.leftToSpend == 1977.50)
        #expect(month.monthRefunds == 0)

        // Un crédit reçu revient dans le reste ; un crédit espéré, non.
        try write("Mamie", 10, 0, pending: false, category: "cadeaux")
        try write("Remboursement attendu", 5, 0, pending: true, category: "cadeaux")
        let after = try LocalQueries.leftToSpend(store.database)
        #expect(after.monthSpent == 22.50)
        #expect(after.monthRefunds == 10)
        #expect(after.leftToSpend == 1987.50)
        #expect(after.dailySpending == 12.50)
    }
}

// MARK: - Payments recorded at the till

@Suite("Wallet payments", .serialized)
struct WalletPaymentTests {
    private func ledger() throws -> (LocalStore, checking: String, other: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-wallet-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let checking = UUID().uuidString, other = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency, current_balance, opening_balance, display_order)
          VALUES ('\(checking)', 'Compte courant', 'checking', 'EUR', 500, 500, 0);
        INSERT INTO accounts (id, name, kind, currency, current_balance, opening_balance, display_order)
          VALUES ('\(other)', 'Autre', 'checking', 'EUR', 100, 100, 1);
        """)
        return (store, checking, other)
    }

    private func day(_ iso: String) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = iso.split(separator: "-").compactMap { Int($0) }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))!
    }

    /// The same day at a given hour, local time — what a card tap carries.
    private func at(_ hour: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(
            from: DateComponents(year: 2026, month: 9, day: 11, hour: hour, minute: 30)
        )!
    }

    private func bankRow(
        _ store: LocalStore, _ account: String, _ iso: String, _ amount: Double,
        label: String = "ACHAT CB SARL LE COMPTOIR"
    ) throws -> String {
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions (id, account_id, occurred_at, amount, payee, normalized_payee,
                source, status, is_pending)
            VALUES (?, ?, ?, ?, ?, ?, 'enable_banking', 'cleared', 0)
            """,
            [.text(id), .text(account), .text("\(iso)T00:00:00Z"), .real(amount),
             .text(label), .text(LocalLedger.normalize(label))]
        )
        return id
    }

    /*
     * Two debits of one amount on one day, one tap: the name decides.
     *
     * The bank row that does not name the shop arrives first, and on day and
     * amount alone it took the tap — the tap's name ended up on the wrong
     * purchase, and the right one was listed again beside it.
     */
    @Test("a tap is settled by the bank row that names its shop, not the first of that amount")
    func settledByName() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "14,00", merchant: "Le Comptoir",
            card: nil, accountId: checking, on: day("2026-09-13")
        )
        let other = try bankRow(store, checking, "2026-09-13", -14, label: "ACHAT CB CHEZ ROSA 13.09.26")
        let named = try bankRow(store, checking, "2026-09-13", -14, label: "ACHAT CB SARL LE COMPTOIR 13.09.26")

        #expect(try LocalWallet.settle(store: store) == 1)
        let link = try store.database.scalar(
            "SELECT merge_suggested_tx_id FROM transactions WHERE source = ?", [.text(LocalWallet.source)]
        )?.string
        #expect(link == named)
        #expect(link != other)
    }

    /*
     * Un achat payé par un intermédiaire est débité des jours plus tard.
     *
     * La tape est écrite le jour de l'achat pour que le prévisionnel soit
     * juste tout de suite ; l'encaisseur, lui, prélève un à trois jours après,
     * sous son propre nom. La passe aveugle n'accordait qu'une journée et le
     * nom ne pouvait pas rattraper : le débit arrivait seul et le même achat
     * comptait deux fois.
     */
    @Test("une tape payée par un encaisseur attend son débit une semaine")
    func settlesOntoALaterRailDebit() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "14,00", merchant: "Le Comptoir",
            card: nil, accountId: checking, on: day("2026-09-13")
        )
        let rail = try bankRow(
            store, checking, "2026-09-16", -14,
            label: "ACHAT CB PAYPAL *LECOMP 16.09.26 CARTE NUMERO 469"
        )

        #expect(try LocalWallet.settle(store: store) == 1)
        let link = try store.database.scalar(
            "SELECT merge_suggested_tx_id FROM transactions WHERE source = ?",
            [.text(LocalWallet.source)]
        )?.string
        #expect(link == rail)
        /*
         * Et le nom tapé passe sur la clé de la banque, pas sur la ligne :
         * « paypal lecomp » nomme ce marchand-là chez l'encaisseur, donc
         * l'écran dira « Le Comptoir » pour tous ses débits suivants. Voir
         * `adoptIdentity`.
         */
        #expect(try store.database.scalar(
            "SELECT display_name FROM payee_aliases WHERE match_key = ?",
            [.text(MerchantNames.key("ACHAT CB PAYPAL *LECOMP 16.09.26 CARTE NUMERO 469"))]
        )?.string == "Le Comptoir")
    }

    /*
     * Sans encaisseur au libellé, la journée reste la règle : le même montant
     * trois jours plus tard est une autre dépense, et la prendre laisserait
     * sa propre tape orpheline pour toujours.
     */
    @Test("un libellé ordinaire trois jours plus tard ne prend pas la tape")
    func leavesALaterStrangerAlone() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "14,00", merchant: "Le Comptoir",
            card: nil, accountId: checking, on: day("2026-09-13")
        )
        _ = try bankRow(store, checking, "2026-09-16", -14, label: "ACHAT CB CHEZ ROSA 16.09.26")

        #expect(try LocalWallet.settle(store: store) == 0)
    }

    /*
     * Un virement instantané est booké sous un libellé qui ne nomme personne.
     *
     * « VIREMENT INSTANTANE DEBIT » : ni nom, ni référence. La passe des noms
     * ne peut rien en faire — il n'y a rien à quoi être d'accord — et la passe
     * aveugle refusait le deuxième jour, alors qu'un Wero envoyé le 13 est
     * booké le 16. La tape restait donc à côté du débit, et il fallait
     * retaper le nom sur la ligne de la banque à chaque envoi.
     */
    @Test("une tape attend le virement instantané dont le libellé ne dit rien")
    func settlesOntoAMuteInstantTransfer() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "10,00", merchant: "Zoé",
            card: nil, accountId: checking, on: day("2026-09-13")
        )
        let mute = try bankRow(
            store, checking, "2026-09-16", -10, label: "VIREMENT INSTANTANE DEBIT"
        )

        #expect(try LocalWallet.settle(store: store) == 1)
        #expect(try store.database.scalar(
            "SELECT merge_suggested_tx_id FROM transactions WHERE source = ?",
            [.text(LocalWallet.source)]
        )?.string == mute)
        /*
         * Et le nom se pose sur LA LIGNE, pas sur une clé de marchand :
         * « virement instantane debit » n'en fait pas une, et en faire une
         * rebaptiserait tous les virements instantanés du grand livre.
         */
        #expect(try store.database.scalar(
            "SELECT payee FROM transactions WHERE id = ?", [.text(mute)]
        )?.string == "Zoé")
    }

    /*
     * Et « muet » ne veut pas dire « virement ».
     *
     * Premier correctif écrit pour le cas du dessus : élargir à sept jours
     * tout libellé que `saysNothing` trouve muet. Rejeu sur le grand livre
     * réel : treize lignes bancaires sur six cent huit sont muettes, et DIX
     * sont des achats par carte dont l'enseigne est trop courte pour compter
     * comme un mot — « ACHAT CB TAC SRL », « ACHAT CB BAR 12 ».
     * La banque les date du jour de l'achat : la journée leur
     * suffit, et leur accorder une semaine fait prendre à une tape le débit
     * d'un autre achat, six jours plus loin, sans que rien ne se voie.
     *
     * Ce test est ce qui tient la distinction. Le même montant, le même
     * écart de trois jours que le virement muet qui, lui, doit passer.
     */
    /*
     * Le nom donné d'un côté se voit de l'autre.
     *
     * Le relevé nomme la société, la caisse nomme la boutique : deux libellés
     * pour un comptoir. Nommer celui du relevé ne valait que là, donc la tape
     * suivante réaffichait le libellé de la caisse — indéfiniment.
     */
    @Test("la tape prend le nom donné à la ligne de la banque")
    func theTapTakesTheBankName() throws {
        let (store, checking, _) = try ledger()
        let label = "ACHAT CB SOC BOULANG   16.09.26 EUR          6,50 CARTE NO  469 OC"
        try store.database.run(
            "INSERT INTO payee_aliases (id, match_key, display_name) VALUES (?, ?, ?)",
            [.text(UUID().uuidString), .text(MerchantNames.key(label)), .text("Au Bon Pain")]
        )
        try LocalWallet.record(
            store: store, amountText: "6,50", merchant: "Au Bon Pain Rive Est",
            card: nil, accountId: checking, on: day("2026-09-16")
        )
        _ = try bankRow(store, checking, "2026-09-16", -6.5, label: label)

        #expect(try LocalWallet.settle(store: store) == 1)
        #expect(try store.database.scalar(
            "SELECT display_name FROM payee_aliases WHERE match_key = ?",
            [.text(MerchantNames.key("Au Bon Pain Rive Est"))]
        )?.string == "Au Bon Pain")
    }

    /// Un nom déjà donné est une décision : il ne se laisse pas remplacer.
    @Test("un nom déjà donné à la tape tient devant celui de la banque")
    func anOwnNameOutranksTheBankName() throws {
        let (store, checking, _) = try ledger()
        let label = "ACHAT CB SOC BOULANG   16.09.26 EUR          6,50 CARTE NO  469 OC"
        for (key, name) in [(MerchantNames.key(label), "Au Bon Pain"),
                            (MerchantNames.key("Au Bon Pain Rive Est"), "Le Fournil")] {
            try store.database.run(
                "INSERT INTO payee_aliases (id, match_key, display_name) VALUES (?, ?, ?)",
                [.text(UUID().uuidString), .text(key), .text(name)]
            )
        }
        try LocalWallet.record(
            store: store, amountText: "6,50", merchant: "Au Bon Pain Rive Est",
            card: nil, accountId: checking, on: day("2026-09-16")
        )
        _ = try bankRow(store, checking, "2026-09-16", -6.5, label: label)

        #expect(try LocalWallet.settle(store: store) == 1)
        #expect(try store.database.scalar(
            "SELECT display_name FROM payee_aliases WHERE match_key = ?",
            [.text(MerchantNames.key("Au Bon Pain Rive Est"))]
        )?.string == "Le Fournil")
    }

    /*
     * Un encaisseur ne prête pas son nom aux boutiques qu'il encaisse.
     *
     * Le même libellé de rail avale, sur un vrai grand livre, les tapes de six
     * marchands sans rapport : son nom vaudrait pour les six.
     */
    @Test("le nom d'un rail ne descend pas sur la tape qu'il a avalée")
    func aRailDoesNotLendItsName() throws {
        let (store, checking, _) = try ledger()
        let label = "ACHAT CB PAYPAL .Paieme 16.09.26 CARTE NUMERO 469 OC"
        try store.database.run(
            "INSERT INTO payee_aliases (id, match_key, display_name) VALUES (?, ?, ?)",
            [.text(UUID().uuidString), .text(MerchantNames.key(label)),
             .text("Paiement en 4 fois")]
        )
        try LocalWallet.record(
            store: store, amountText: "6,50", merchant: "Jeu Vidéo Boutique",
            card: nil, accountId: checking, on: day("2026-09-16")
        )
        _ = try bankRow(store, checking, "2026-09-16", -6.5, label: label)

        #expect(try LocalWallet.settle(store: store) == 1)
        #expect(try store.database.scalar(
            "SELECT display_name FROM payee_aliases WHERE match_key = ?",
            [.text(MerchantNames.key("Jeu Vidéo Boutique"))]
        )?.string == nil)
    }

    /// Mais un rail qui nomme la boutique À TRAVERS lui la nomme quand même.
    @Test("un rail qui porte le nom de la boutique le prête")
    func aRailThatNamesTheShopLendsIt() throws {
        let (store, checking, _) = try ledger()
        let label = "ACHAT CB SUMUP .PASTA E 16.09.26 CARTE NUMERO 469 OC"
        try store.database.run(
            "INSERT INTO payee_aliases (id, match_key, display_name) VALUES (?, ?, ?)",
            [.text(UUID().uuidString), .text(MerchantNames.key(label)),
             .text("Pasta e Basta")]
        )
        try LocalWallet.record(
            store: store, amountText: "6,50", merchant: "SumUp *pasta e bast",
            card: nil, accountId: checking, on: day("2026-09-16")
        )
        _ = try bankRow(store, checking, "2026-09-16", -6.5, label: label)

        #expect(try LocalWallet.settle(store: store) == 1)
        #expect(try store.database.scalar(
            "SELECT display_name FROM payee_aliases WHERE match_key = ?",
            [.text(MerchantNames.key("SumUp *pasta e bast"))]
        )?.string == "Pasta e Basta")
    }

    /*
     * Un versement reçu sous un libellé muet garde le nom qu'on lui a donné.
     *
     * Vu sur cinq versements du même payeur : les quatre dont le relevé
     * nommait l'encaisseur ont pris le nom de la tape, le cinquième — « …
     * CREDIT », trois mots de rail et personne dedans — est resté sous le
     * libellé de la banque. Une clé vide n'est pas « rien à faire », c'est
     * « l'identité ne peut pas le porter » : le nom va sur la ligne.
     */
    @Test("une rentrée au libellé muet prend le nom de la tape")
    func aMuteCreditTakesTheTapName() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "9,40", merchant: "Pourboires",
            card: nil, accountId: checking, on: day("2026-09-16")
        )
        let mute = try bankRow(
            store, checking, "2026-09-16", 9.40, label: "VIREMENT INSTANTANE CREDIT"
        )

        #expect(try LocalWallet.settle(store: store) == 1)
        let row = try store.database.query(
            "SELECT payee, bank_payee FROM transactions WHERE id = ?", [.text(mute)]
        ).first
        #expect(row?.string("payee") == "Pourboires")
        // Et rien de ce que la banque a écrit n'est perdu.
        #expect(row?.string("bank_payee") == "VIREMENT INSTANTANE CREDIT")
    }

    @Test("un achat par carte au libellé muet garde sa journée")
    func leavesAMuteCardRowAlone() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "10,00", merchant: "Tac Srl",
            card: nil, accountId: checking, on: day("2026-09-13")
        )
        _ = try bankRow(
            store, checking, "2026-09-16", -10,
            label: "ACHAT CB TAC SRL        16.09.26 EUR         10,00 CARTE NUMERO"
        )

        #expect(LocalWallet.isMuteTransfer("VIREMENT INSTANTANE DEBIT"))
        #expect(!LocalWallet.isMuteTransfer(
            "ACHAT CB TAC SRL        16.09.26 EUR         10,00 CARTE NUMERO"
        ))
        #expect(try LocalWallet.settle(store: store) == 0)
    }

    /*
     * A tap an earlier sync adopted is put back as settling would have left
     * it: booked, under the bank's own label.
     */
    @Test("a card payment adopted by an earlier sync reads as the bank's booked row")
    func repairsAdopted() throws {
        let (store, checking, _) = try ledger()
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions (id, account_id, occurred_at, amount, payee, normalized_payee,
                source, external_id, status, is_pending)
            VALUES (?, ?, '2026-09-13T00:00:00Z', -14, 'Le Comptoir', 'le comptoir',
                'enable_banking', ?, 'scheduled', 0)
            """,
            [.text(id), .text(checking),
             .text("acct-1:2026-09-13T00:00:00Z:-14.0:ACHAT CB CHEZ ROSA 13.09.26")]
        )
        #expect(try LocalWallet.repairAdopted(store: store) == 1)
        let row = try #require(try store.database.query(
            "SELECT status, payee FROM transactions WHERE id = ?", [.text(id)]
        ).first)
        #expect(row.string("status") == "cleared")
        #expect(row.string("payee") == "ACHAT CB CHEZ ROSA 13.09.26")
        #expect(LocalWallet.bankLabel(inKey: "acct-1:some-stable-reference") == nil)
    }

    /*
     * A direct debit and a card purchase of one amount on one day are two
     * merchants; the bank's boilerplate is not a name they share.
     */
    @Test("names agree on a merchant word, not on bank boilerplate")
    func namesAgreeOnMerchant() {
        #expect(LocalLedger.namesAgree("PREL DE SARL LE COMPTOIR ADHESION", "PRELEVEMENT DE SARL LE COMPTOIR", whenUnsure: false))
        #expect(!LocalLedger.namesAgree("PREL DE SARL LE COMPTOIR ADHESION", "ACHAT CB CHEZ ROSA 07.09.26 CARTE", whenUnsure: true))
        #expect(!LocalLedger.namesAgree("ACHAT CB CHEZ ROSA", "ACHAT CB LE COMPTOIR", whenUnsure: true))
        #expect(LocalLedger.namesAgree("CB 07.09.26", "ACHAT CB CHEZ ROSA", whenUnsure: true))
        #expect(!LocalLedger.namesAgree("CB 07.09.26", "ACHAT CB CHEZ ROSA", whenUnsure: false))
    }

    /*
     * A refund typed in from the receipt is dated that day; the bank credited
     * it days earlier, and the pair has to find each other anyway.
     */
    @Test("a refund settles onto a credit the bank booked before it was entered")
    func refundSettlesBackwards() throws {
        let (store, checking, _) = try ledger()
        let credit = try bankRow(store, checking, "2026-09-12", 61.20,
                                 label: "CREDIT CARTE BANCAIRE SARL LE COMPTOIR")
        let older = try bankRow(store, checking, "2026-09-09", -6.3, label: "ACHAT CB CHEZ ROSA")
        try store.database.run(
            """
            INSERT INTO transactions (id, account_id, occurred_at, amount, payee, normalized_payee,
                source, status, is_pending)
            VALUES (?, ?, '2026-09-16T17:00:00Z', 61.20, 'Le Comptoir', 'le comptoir',
                'ios_shortcut', 'scheduled', 1)
            """,
            [.text(UUID().uuidString), .text(checking)]
        )
        // A payment, not a refund: the identical one a week earlier is another
        // purchase and must be left alone.
        try store.database.run(
            """
            INSERT INTO transactions (id, account_id, occurred_at, amount, payee, normalized_payee,
                source, status, is_pending)
            VALUES (?, ?, '2026-09-17T11:00:00Z', -6.3, 'Chez Rosa', 'chez rosa',
                'ios_shortcut', 'scheduled', 1)
            """,
            [.text(UUID().uuidString), .text(checking)]
        )
        #expect(try LocalWallet.settle(store: store) == 1)
        #expect(try store.database.scalar(
            "SELECT count(*) FROM transactions WHERE merge_suggested_tx_id = ?", [.text(credit)]
        )?.int == 1)
        #expect(try store.database.scalar(
            "SELECT count(*) FROM transactions WHERE merge_suggested_tx_id = ?", [.text(older)]
        )?.int == 0)
    }

    /*
     * Ce qu'une main a jeté se reprend ; ce que le rapprochement a retiré, non.
     *
     * Supprimer ne demande plus confirmation, donc il faut pouvoir revenir en
     * arrière. Mais le rapprochement supprime lui aussi, en silence : il
     * retire le paiement du comptoir quand la banque publie le sien, en
     * gardant le lien vers celle-ci. Rendre celui-là recréerait le doublon
     * qu'il venait d'éteindre — c'est ce lien qui les sépare.
     */
    @Test("the trash takes back a hand's deletion, never the reconciler's")
    func trashRestoresOnlyWhatAHandDeleted() throws {
        let (store, checking, _) = try ledger()
        let groceries = try bankRow(store, checking, "2026-09-10", -24.90,
                                    label: "ACHAT CB LE COMPTOIR")
        try LocalLedger.delete(store: store, id: groceries)
        #expect(try LocalLedger.deletedRecently(store.database).map(\.id) == [groceries])

        try LocalLedger.restore(store: store, id: groceries)
        #expect(try LocalLedger.deletedRecently(store.database).isEmpty)
        #expect(try store.database.scalar(
            "SELECT count(*) FROM transactions WHERE id = ? AND deleted_at IS NULL",
            [.text(groceries)]
        )?.int == 1)

        // Le paiement que la banque a remplacé : retiré, mais pas jetable.
        _ = try bankRow(store, checking, "2026-09-12", -4.20, label: "ACHAT CB LE COMPTOIR")
        try store.database.run(
            """
            INSERT INTO transactions (id, account_id, occurred_at, amount, payee, normalized_payee,
                source, status, is_pending)
            VALUES (?, ?, '2026-09-12T09:10:00Z', -4.20, 'Le Comptoir', 'le comptoir',
                'ios_shortcut', 'scheduled', 1)
            """,
            [.text(UUID().uuidString), .text(checking)]
        )
        #expect(try LocalWallet.settle(store: store) == 1)
        #expect(try LocalLedger.deletedRecently(store.database).isEmpty)
    }

    /// Trente jours, pas davantage : la corbeille est une fenêtre, pas une
    /// archive, et rien n'y est jamais effacé pour de bon.
    @Test("a deletion older than the window is no longer offered")
    func trashForgetsOldDeletions() throws {
        let (store, checking, _) = try ledger()
        let old = try bankRow(store, checking, "2026-06-01", -12, label: "ACHAT CB LE COMPTOIR")
        try LocalLedger.delete(store: store, id: old)
        try store.database.run(
            "UPDATE transactions SET deleted_at = datetime('now', '-31 days') WHERE id = ?",
            [.text(old)]
        )
        #expect(try LocalLedger.deletedRecently(store.database).isEmpty)
        // Toujours là, simplement plus proposée.
        #expect(try store.database.scalar(
            "SELECT count(*) FROM transactions WHERE id = ?", [.text(old)]
        )?.int == 1)
    }

    /*
     * A fare the operator submitted late: the bank booked the ride on the day
     * it happened, Wallet only revealed it afterwards, so the tap is dated
     * after the row that already holds it.
     */
    @Test("a payment recorded late settles onto the row the bank booked before it")
    func debitSettlesSlightlyBackwards() throws {
        let (store, checking, _) = try ledger()
        let fare = try bankRow(store, checking, "2026-09-03", -1.80,
                               label: "ACHAT CB TRANSPORTS DU FLEUVE")
        try store.database.run(
            """
            INSERT INTO transactions (id, account_id, occurred_at, amount, payee, normalized_payee,
                source, status, is_pending)
            VALUES (?, ?, '2026-09-04T09:10:00Z', -1.80, 'Transports du Fleuve',
                'transports du fleuve', 'ios_shortcut', 'scheduled', 1)
            """,
            [.text(UUID().uuidString), .text(checking)]
        )
        #expect(try LocalWallet.settle(store: store) == 1)
        #expect(try store.database.scalar(
            "SELECT count(*) FROM transactions WHERE merge_suggested_tx_id = ?", [.text(fare)]
        )?.int == 1)
    }

    /// Three days, not a week: beyond that the room behind buys nothing but
    /// the chance of claiming a different purchase of the same price.
    @Test("a week earlier is another purchase, name or no name")
    func debitDoesNotReachTooFarBack() throws {
        let (store, checking, _) = try ledger()
        _ = try bankRow(store, checking, "2026-09-01", -1.80,
                        label: "ACHAT CB TRANSPORTS DU FLEUVE")
        try store.database.run(
            """
            INSERT INTO transactions (id, account_id, occurred_at, amount, payee, normalized_payee,
                source, status, is_pending)
            VALUES (?, ?, '2026-09-09T09:10:00Z', -1.80, 'Transports du Fleuve',
                'transports du fleuve', 'ios_shortcut', 'scheduled', 1)
            """,
            [.text(UUID().uuidString), .text(checking)]
        )
        #expect(try LocalWallet.settle(store: store) == 0)
        #expect(try live(store, source: LocalWallet.source) == 1)
    }

    @Test("a bank row that took another merchant's name gets its own back")
    func restoresBankLabel() throws {
        let (store, checking, _) = try ledger()
        let taken = UUID().uuidString
        let renamed = UUID().uuidString
        let key = "acct-1:2026-09-07T00:00:00Z:-12.0:ACHAT CB CHEZ ROSA 07.09.26"
        for (id, payee) in [(taken, "PREL DE SARL LE COMPTOIR ADHESION"), (renamed, "Rosa")] {
            try store.database.run(
                """
                INSERT INTO transactions (id, account_id, occurred_at, amount, payee, normalized_payee,
                    memo, source, external_id, status, is_pending, needs_review)
                VALUES (?, ?, '2026-09-07T00:00:00Z', -12, ?, ?, 'PREL DE SARL LE COMPTOIR ADHESION',
                    'enable_banking', ?, 'cleared', 0, 0)
                """,
                [.text(id), .text(checking), .text(payee), .text(LocalLedger.normalize(payee)),
                 .text(id == taken ? key : key + " ")]
            )
        }
        #expect(try BankingSync.restoreBankLabels(store: store) == 1)
        let row = try #require(try store.database.query(
            "SELECT payee, memo, needs_review FROM transactions WHERE id = ?", [.text(taken)]
        ).first)
        #expect(row.string("payee") == "ACHAT CB CHEZ ROSA 07.09.26")
        #expect(row.string("memo") == "ACHAT CB CHEZ ROSA 07.09.26")
        #expect(row.int("needs_review") == 1)
        #expect(try store.database.scalar("SELECT payee FROM transactions WHERE id = ?", [.text(renamed)]) == .text("Rosa"))
        #expect(try BankingSync.restoreBankLabels(store: store) == 0)
    }

    /*
     * Past the twelve latest rows, Aperçu still sees the whole queue — its
     * groups were cut out of the latest twelve and disagreed with Activité.
     */
    @Test("rows waiting for review further down still reach the overview")
    func waitingBeyondLatest() throws {
        let (store, checking, _) = try ledger()
        let old = try bankRow(store, checking, "2026-01-05", -3)
        try store.database.run("UPDATE transactions SET needs_review = 1 WHERE id = ?", [.text(old)])
        for n in 0..<15 {
            let id = try bankRow(store, checking, String(format: "2026-09-%02d", n + 1), -1)
            try store.database.run("UPDATE transactions SET needs_review = 0 WHERE id = ?", [.text(id)])
        }
        let recent = try LocalQueries.overview(store: store, locale: "fr").recent
        #expect(recent.contains { $0.id == old })
    }

    /*
     * Seventeen things due does not mean nothing happened.
     *
     * The section took the twelve newest rows by date, and a row dated ahead
     * is newer than anything that has actually happened — so a queue of a
     * dozen scheduled payments took all twelve places and "dernières
     * opérations" showed one folded line and not a single operation. What
     * belongs there is the last operations *past*, however long the queue.
     */
    @Test("a queue of upcoming rows does not push out what already happened")
    func settledSurviveTheQueue() throws {
        let (store, checking, _) = try ledger()
        func day(_ offset: Int) -> String {
            LocalQueries.dayFormatter.string(
                from: Date().addingTimeInterval(86_400 * Double(offset))
            )
        }
        for n in 1...15 {
            let id = try bankRow(store, checking, day(n), -20)
            try store.database.run(
                "UPDATE transactions SET is_pending = 1, status = 'scheduled', needs_review = 0 WHERE id = ?",
                [.text(id)]
            )
        }
        var happened: [String] = []
        for n in 1...3 {
            let id = try bankRow(store, checking, day(-n), -4.10)
            try store.database.run(
                "UPDATE transactions SET needs_review = 0 WHERE id = ?", [.text(id)]
            )
            happened.append(id)
        }

        let recent = try LocalQueries.overview(store: store, locale: "fr").recent
        let settled = recent.filter { !$0.isUpcoming && !$0.needsReview }
        #expect(settled.map(\.id).sorted() == happened.sorted())
        // And the queue is still whole, not cut to what fitted.
        #expect(recent.filter(\.isUpcoming).count == 15)
    }

    /*
     * Filed from history the moment it is recorded.
     *
     * Wallet hands over the merchant as the shop calls itself — "Boulangerie
     * du Parc" — while the bank wrote "ACHAT CB BOULANGERIE DU PARC 01.09.26
     * EUR 4,10 CARTE NO 123 OC" every other time. The categoriser has to see
     * the same merchant through both, or every tap arrives unfiled.
     */
    /*
     * Typed in by hand after paying with no signal: the same wait, the same
     * handover to the bank's row — and the automation's badge is not claimed.
     */
    @Test("a payment entered by hand waits under upcoming and is settled by the bank")
    func enteredByHand() throws {
        let (store, checking, _) = try ledger()
        try LocalLedger.add(store: store, NewTransaction(
            accountId: checking, amount: -4.10, payee: "Le Comptoir",
            occurredAt: "2026-09-11T12:00:00Z", memo: nil, categoryId: nil, upcoming: true
        ))
        let row = try #require(try store.database.query(
            "SELECT status, is_pending, source, memo FROM transactions WHERE deleted_at IS NULL"
        ).first)
        #expect(row.string("status") == "scheduled")
        #expect(row.int("is_pending") == 1)
        #expect(row.string("source") == LocalWallet.source)
        #expect(row.string("memo") == nil)
        // Not in the balance until the bank has it.
        let balance = try store.database.scalar(
            "SELECT current_balance FROM accounts WHERE id = ?", [.text(checking)]
        )?.double
        #expect(balance == 500)

        _ = try bankRow(store, checking, "2026-09-13", -4.10)
        #expect(try LocalWallet.settle(store: store) == 1)
        #expect(try store.database.scalar(
            "SELECT count(*) FROM transactions WHERE deleted_at IS NULL"
        )?.int == 1)
    }

    /*
     * Le remboursement désigné à la saisie, et non sur la fiche après coup.
     *
     * Les deux chemins l'écrivent : une rentrée qu'on attend encore, et une
     * qu'on a déjà reçue. Sans le second, « En prévision » éteint perdait en
     * silence la dépense qu'on venait de désigner.
     */
    @Test("une rentrée saisie peut désigner la dépense qu'elle rembourse")
    func addedRowCarriesItsRefundLink() throws {
        for upcoming in [true, false] {
            let (store, checking, _) = try ledger()
            try LocalLedger.add(store: store, NewTransaction(
                accountId: checking, amount: 14, payee: "Camille",
                occurredAt: "2026-09-11T12:00:00Z", memo: nil, categoryId: nil,
                upcoming: upcoming, reimburses: "exp-1"
            ))
            let row = try #require(try store.database.query(
                "SELECT reimburses_tx_id FROM transactions WHERE payee = 'Camille'"
            ).first)
            #expect(row.string("reimburses_tx_id") == "exp-1")
        }
    }

    /*
     * Three shops in one afternoon, in the order they were paid.
     *
     * They tied on `occurred_at` — a payment used to be recorded at midnight —
     * and the list broke the tie on random identifiers, so the "en prévision"
     * group came out shuffled. The row typed in by hand made it worse: filed
     * at noon, it outranked every tap of the day on a timestamp comparison.
     * The day and then the moment Florin learned of the row is the order the
     * card's own list of payments has.
     */
    @Test("the same day's payments are listed as the card lists them")
    func sameDayOrder() throws {
        let (store, checking, _) = try ledger()
        for (hour, merchant) in [(9, "Le Comptoir"), (13, "Grande Epicerie"), (19, "Chez Rosa")] {
            try LocalWallet.record(
                store: store, amountText: "4,10", merchant: merchant,
                card: nil, accountId: checking, on: at(hour)
            )
            // Three taps are minutes apart; three inserts in a test are not,
            // and `created_at` counts in seconds.
            try store.database.run(
                "UPDATE transactions SET created_at = ? WHERE payee = ?",
                [.text(String(format: "2026-09-11 %02d:30:00", hour)), .text(merchant)]
            )
        }
        // Typed in from the add sheet at midday, after the fact.
        try LocalLedger.add(store: store, NewTransaction(
            accountId: checking, amount: 12, payee: "Remboursement",
            occurredAt: "2026-09-11T12:00:00Z", memo: nil, categoryId: nil, upcoming: true
        ))
        let rows = try LocalQueries.readTransactions(store.database, limit: 10)
        #expect(rows.map(\.payee)
            == ["Remboursement", "Chez Rosa", "Grande Epicerie", "Le Comptoir"])
    }

    @Test("a payment arrives already filed when its merchant has a history")
    func filedFromHistory() throws {
        let (store, checking, _) = try ledger()
        let group = UUID().uuidString, groceries = UUID().uuidString
        try store.database.exec("""
        INSERT INTO category_groups (id, name, kind) VALUES ('\(group)', 'Besoins', 'expense');
        INSERT INTO categories (id, group_id, name) VALUES ('\(groceries)', '\(group)', 'Courses');
        """)
        for (n, iso) in ["2026-08-04", "2026-08-11", "2026-08-18"].enumerated() {
            try store.database.run(
                """
                INSERT INTO transactions (id, account_id, occurred_at, amount, payee, normalized_payee,
                    category_id, source, status, is_pending)
                VALUES (?, ?, ?, ?, ?, ?, ?, 'enable_banking', 'cleared', 0)
                """,
                [.text(UUID().uuidString), .text(checking), .text("\(iso)T00:00:00Z"), .real(-4.1 - Double(n)),
                 .text("ACHAT CB BOULANGERIE DU PARC \(iso.suffix(2)).08.26 EUR 4,10 CARTE NO 123 OC"),
                 .text("achat cb boulangerie du parc"), .text(groceries)]
            )
        }

        try LocalWallet.record(store: store, amountText: "3,80", merchant: "Boulangerie du Parc", card: nil, accountId: nil)

        let filed = try store.database.scalar(
            "SELECT category_id FROM transactions WHERE source = ? AND deleted_at IS NULL",
            [.text(LocalWallet.source)]
        )?.string
        #expect(filed == groceries)
    }

    private func live(_ store: LocalStore, source: String) throws -> Int {
        try store.database.scalar(
            "SELECT count(*) FROM transactions WHERE source = ? AND deleted_at IS NULL", [.text(source)]
        )?.int ?? 0
    }

    @Test("reads the amount the way Wallet writes it", arguments: [
        ("4,10 €", 4.10), ("€4.10", 4.10), ("1 234,56 €", 1234.56),
        ("1\u{202F}234,56 €", 1234.56), ("$1,234.56", 1234.56), ("12", 12.0),
    ])
    func amounts(_ text: String, _ expected: Double) {
        #expect(LocalWallet.parseAmount(text) == expected)
    }

    /// Dicté, un montant perd souvent sa virgule : la monnaie ou une espace
    /// tient sa place, et les deux groupes se recollaient en un seul nombre.
    /// Un groupe de milliers compte toujours trois chiffres, donc les formats
    /// groupés restent lus comme avant.
    @Test("a dictated amount keeps its cents", arguments: [
        ("14 99", 14.99), ("14 € 99", 14.99), ("14 euros 99", 14.99), ("3 50", 3.50),
        ("1 234 €", 1234.0), ("1 500", 1500.0), ("12 €", 12.0),
    ])
    func dictated(_ text: String, _ expected: Double) {
        #expect(LocalWallet.parseAmount(text) == expected)
    }

    @Test("an unreadable amount is refused, not recorded as zero")
    func unreadable() throws {
        let (store, _, _) = try ledger()
        #expect(throws: LocalWallet.Failure.self) {
            try LocalWallet.record(store: store, amountText: "gratuit", merchant: "Café", card: nil, accountId: nil)
        }
        #expect(try live(store, source: LocalWallet.source) == 0)
    }

    @Test("records an upcoming, pending debit on the first current account, outside the balance")
    func records() throws {
        let (store, checking, _) = try ledger()
        let recorded = try LocalWallet.record(
            store: store, amountText: "4,10 €", merchant: "Café du Parc", card: "Visa", accountId: nil
        )
        #expect(recorded.accountName == "Compte courant")
        let row = try store.database.query(
            "SELECT account_id, amount, status, is_pending, memo FROM transactions WHERE source = 'ios_shortcut'"
        ).first
        #expect(row?.string("account_id") == checking)
        #expect(row?.double("amount") == -4.10)
        #expect(row?.string("status") == "scheduled")
        #expect(row?.int("is_pending") == 1)
        #expect(row?.string("memo") == "Apple Pay · Visa")
        #expect(try store.database.scalar(
            "SELECT current_balance FROM accounts WHERE id = ?", [.text(checking)]
        )?.double == 500)
    }

    @Test("the bank's row replaces the payment and takes its category")
    func settles() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "4,10", merchant: "Café", card: nil, accountId: checking, on: day("2026-09-07")
        )
        let group = UUID().uuidString, category = UUID().uuidString
        try store.database.exec("""
        INSERT INTO category_groups (id, name, kind) VALUES ('\(group)', 'Sorties', 'expense');
        INSERT INTO categories (id, group_id, name) VALUES ('\(category)', '\(group)', 'Cafés');
        UPDATE transactions SET category_id = '\(category)' WHERE source = 'ios_shortcut';
        """)
        let bank = try bankRow(store, checking, "2026-09-08", -4.10)

        #expect(try LocalWallet.settle(store: store) == 1)
        #expect(try live(store, source: LocalWallet.source) == 0)
        #expect(try store.database.scalar(
            "SELECT category_id FROM transactions WHERE id = ?", [.text(bank)]
        )?.string == category)
    }

    /*
     * Sans le nom pour corroborer, une semaine en avant est un pari.
     *
     * La banque date une ligne carte au jour de l'achat : sur le grand livre,
     * les 275 lignes « ACHAT CB » portent toutes la date imprimée dans leur
     * propre libellé. Un paiement d'aujourd'hui n'a donc rien à chercher six
     * jours plus loin — et s'il le fait, il prend la ligne de quelqu'un
     * d'autre, qui restera en prévision pour toujours.
     *
     * Un jour reste ouvert : une carte débitée par un intermédiaire (PayPal)
     * se pose le lendemain, sous le nom de l'intermédiaire, donc sans nom pour
     * corroborer.
     */
    @Test("without a name to corroborate, the bank's row is sought on the day, not the week")
    func doesNotStealALaterRow() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "4,10", merchant: "Café", card: nil,
            accountId: checking, on: day("2026-09-07")
        )
        // Six jours plus loin, le même montant, un libellé qui n'a rien à voir.
        _ = try bankRow(store, checking, "2026-09-13", -4.10, label: "PREL DE UNE ASSURANCE")
        #expect(try LocalWallet.settle(store: store) == 0)
        #expect(try live(store, source: LocalWallet.source) == 1)

        // Le même écart, mais le nom concorde : là, c'est bien sa ligne.
        _ = try bankRow(store, checking, "2026-09-13", -4.10, label: "ACHAT CB CAFE DU COIN")
        #expect(try LocalWallet.settle(store: store) == 1)
    }

    /*
     * Le nom que vous avez donné, et sa vignette, survivent à l'appariement.
     *
     * La tape et la ligne de banque n'ont pas la même clé de commerçant
     * (« lumio » contre « lumiofr ») : sans ce passage de relais, la ligne arrive
     * sous le libellé brut de la banque et le renommage est à refaire.
     */
    @Test("the name and badge you gave the payment pass to the bank's row")
    func carriesTheMerchantIdentity() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "12,00", merchant: "Lumio", card: nil,
            accountId: checking, on: day("2026-09-07")
        )
        let tapKey = MerchantNames.key("Lumio")
        try store.database.run(
            "INSERT INTO payee_aliases (id, match_key, display_name) VALUES (?, ?, ?)",
            [.text(UUID().uuidString), .text(tapKey), .text("Lumio")]
        )
        try store.database.run(
            "INSERT INTO merchant_marks (match_key, domain) VALUES (?, ?)",
            [.text(tapKey), .text("lumio.fr")]
        )
        _ = try bankRow(store, checking, "2026-09-07", -12.00, label: "ACHAT CB LUMIO.FR 07.09.26")

        #expect(try LocalWallet.settle(store: store) == 1)
        let bankKey = MerchantNames.key("ACHAT CB LUMIO.FR 07.09.26")
        #expect(bankKey != tapKey)
        #expect(try store.database.scalar(
            "SELECT display_name FROM payee_aliases WHERE match_key = ?", [.text(bankKey)]
        )?.string == "Lumio")
        #expect(try store.database.scalar(
            "SELECT domain FROM merchant_marks WHERE match_key = ?", [.text(bankKey)]
        )?.string == "lumio.fr")
    }

    /*
     * Et l'épingle, posée à la caisse sous le nom dicté.
     *
     * Elle est le membre de l'identité écrit le PLUS TÔT — au moment où
     * l'appareil est au bon endroit — et la clé qui la portait meurt quand la
     * banque comptabilise. Restée là, elle décrivait un commerçant que plus
     * aucune ligne ne nomme : zéro passage sur la carte.
     */
    /*
     * Quand la clé de l'encaisseur refuse le nom, la LIGNE le prend.
     *
     * Un encaissement arrive sous « VIREMENT INSTANTANE DE PAYPAL 1234… » :
     * l'identité est celle de PayPal, qui porte déjà un nom valable pour tous
     * ses marchands et ne doit PAS être rebaptisée. Le nom donné à la tape
     * n'allait alors nulle part, et il fallait le réécrire à la main à chaque
     * encaissement.
     */
    @Test("when the acquirer's key refuses the name, the row takes it")
    func namesTheRowWhenTheKeyIsTaken() throws {
        let (store, checking, _) = try ledger()
        let raw = "VIREMENT INSTANTANE DE PAYPAL 10000000000000000 INSTANT TRANSFER"
        // L'identité de l'encaisseur porte déjà son nom à elle.
        try store.database.run(
            "INSERT INTO payee_aliases (id, match_key, display_name) VALUES (?, ?, ?)",
            [.text(UUID().uuidString), .text(MerchantNames.key(raw)), .text("PayPal")]
        )
        try LocalWallet.record(
            store: store, amountText: "17,10", merchant: "Mécénat", card: nil,
            accountId: checking, on: day("2026-09-07")
        )
        // Un encaissement : le signe de la tape ne décide pas de celui-ci.
        try store.database.run(
            "UPDATE transactions SET amount = 17.10 WHERE source = ?",
            [.text(LocalWallet.source)]
        )
        _ = try bankRow(store, checking, "2026-09-07", 17.10, label: raw)
        #expect(try LocalWallet.settle(store: store) == 1)

        let row = try #require(try store.database.query(
            "SELECT payee, bank_payee FROM transactions WHERE source <> ? AND deleted_at IS NULL",
            [.text(LocalWallet.source)]
        ).first)
        #expect(row.string("payee") == "Mécénat")
        // Rien de ce que la banque a dit n'est perdu.
        #expect(row.string("bank_payee") == raw)
        // Et l'identité de l'encaisseur n'a pas bougé.
        #expect(try store.database.scalar(
            "SELECT display_name FROM payee_aliases WHERE match_key = ?",
            [.text(MerchantNames.key(raw))]
        )?.string == "PayPal")
    }

    @Test("the pin placed at the till passes to the bank's row")
    func carriesTheMerchantPlace() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "12,00", merchant: "Lumio", card: nil,
            accountId: checking, on: day("2026-09-07")
        )
        let tapKey = MerchantNames.key("Lumio")
        try store.database.run(
            "INSERT INTO payee_aliases (id, match_key, display_name) VALUES (?, ?, ?)",
            [.text(UUID().uuidString), .text(tapKey), .text("Lumio")]
        )
        try store.database.run(
            """
            INSERT INTO merchant_places (match_key, lat, lon, accuracy, updated_at)
              VALUES (?, ?, ?, ?, datetime('now'))
            """,
            [.text(tapKey), .real(48.8566), .real(2.3522), .real(12)]
        )
        _ = try bankRow(store, checking, "2026-09-07", -12.00, label: "ACHAT CB LUMIO.FR 07.09.26")
        #expect(try LocalWallet.settle(store: store) == 1)

        let bankKey = MerchantNames.key("ACHAT CB LUMIO.FR 07.09.26")
        #expect(bankKey != tapKey)
        #expect(try store.database.scalar(
            "SELECT lat FROM merchant_places WHERE match_key = ?", [.text(bankKey)]
        )?.double == 48.8566)
        // Et elle quitte la clé de la tape : un endroit, un point.
        #expect(try store.database.scalar(
            "SELECT 1 FROM merchant_places WHERE match_key = ?", [.text(tapKey)]
        ) == nil)
    }

    /*
     * Et celles d'avant la correction s'en vont à l'ouverture.
     *
     * Une épingle qu'aucun libellé vivant ne rejoint ne décrit personne : la
     * garder, c'est un point à zéro passage sur la carte. Celle qui a bien
     * une ligne reste, évidemment.
     */
    /*
     * Siri a mal entendu, la correction suit dans la minute, l'épingle avec.
     *
     * Le point est posé à la caisse sous le nom dicté : c'est le seul moment
     * où l'appareil est au bon endroit. Corriger le nom mal entendu laissait
     * le point sur le mot que Siri avait cru entendre.
     */
    @Test("correcting a misheard label takes its pin along")
    func pinFollowsACorrectedLabel() throws {
        let (store, checking, _) = try ledger()
        LocalPlaces.setEnabled(true)
        defer { LocalPlaces.setEnabled(false) }
        try LocalWallet.record(
            store: store, amountText: "10,18", merchant: "Lumière", card: nil,
            accountId: checking, on: day("2026-09-07")
        )
        let id = try store.database.scalar(
            "SELECT id FROM transactions WHERE payee = ?", [.text("Lumière")]
        )?.string
        #expect(LocalPlaces.set(store: store, payee: "Lumière", lat: 48.85, lon: 2.35, accuracy: 15))

        try LocalLedger.patch(store: store, id: #require(id), TxPatch(payee: "Lumio"))
        #expect(LocalPlaces.coordinate(store: store, payee: "Lumio") != nil)
        #expect(LocalPlaces.coordinate(store: store, payee: "Lumière") == nil)
    }

    /*
     * Mais reclasser une ligne ne déplace pas le lieu d'un marchand établi.
     *
     * Ses autres lignes disent encore où il est ; emporter son épingle
     * poserait le nouveau nom là où il n'a jamais été.
     */
    @Test("refiling one row leaves an established merchant's pin where it is")
    func pinStaysWhenTheOldNameStillHasRows() throws {
        let (store, checking, _) = try ledger()
        LocalPlaces.setEnabled(true)
        defer { LocalPlaces.setEnabled(false) }
        for dayString in ["2026-09-07", "2026-09-08"] {
            try LocalWallet.record(
                store: store, amountText: "9,00", merchant: "Lumio", card: nil,
                accountId: checking, on: day(dayString)
            )
        }
        let id = try store.database.query(
            "SELECT id FROM transactions WHERE payee = ? LIMIT 1", [.text("Lumio")]
        ).first?.string("id")
        #expect(LocalPlaces.set(store: store, payee: "Lumio", lat: 48.85, lon: 2.35, accuracy: 15))

        try LocalLedger.patch(store: store, id: #require(id), TxPatch(payee: "Bastide"))
        #expect(LocalPlaces.coordinate(store: store, payee: "Lumio") != nil)
        #expect(LocalPlaces.coordinate(store: store, payee: "Bastide") == nil)
    }

    @Test("a pin no live label reaches is dropped when the ledger opens")
    func dropsOrphanPlaces() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "9,00", merchant: "Lumio", card: nil,
            accountId: checking, on: day("2026-09-07")
        )
        for key in [MerchantNames.key("Lumio"), "lumiere"] {
            try store.database.run(
                """
                INSERT INTO merchant_places (match_key, lat, lon, accuracy, updated_at)
                  VALUES (?, ?, ?, ?, datetime('now'))
                """,
                [.text(key), .real(48.85), .real(2.35), .real(12)]
            )
        }
        try store.dropOrphanPlaces()
        let left = try store.database.query("SELECT match_key FROM merchant_places")
            .compactMap { $0.string("match_key") }
        #expect(left == [MerchantNames.key("Lumio")])
    }

    /*
     * Un versement reçu par un rail garde le nom de celui qui a payé.
     *
     * Le libellé ne nomme que l'encaisseur, et son nom à lui était déjà
     * décidé : le report de nom était refusé, la ligne saisie partait, et
     * l'écran annonçait l'encaisseur. Le nom donné se reprend donc, puisque
     * ce libellé-là ne peut nommer personne d'autre.
     */
    @Test("a payout through a rail gets back the name of whoever paid")
    func restoresTheNameARailAte() throws {
        let (store, checking, _) = try ledger()
        let label = "VIREMENT INSTANTANE DE PAYPAL 10000000000000000 INSTANT TRANSFER"
        #expect(KnownMerchants.isRailAlone(MerchantNames.key(label)))

        let bank = try bankRow(store, checking, "2026-09-08", 17.10, label: label)
        let given = try bankRow(store, checking, "2026-09-08", 17.10, label: "Mécénat")
        try store.database.run(
            """
            UPDATE transactions
               SET source = ?, deleted_at = datetime('now'), merge_suggested_tx_id = ?
             WHERE id = ?
            """,
            [.text(LocalWallet.source), .text(bank), .text(given)]
        )

        try store.restoreNamesEatenByRails()
        let after = try store.database.query(
            "SELECT payee, bank_payee FROM transactions WHERE id = ?", [.text(bank)]
        ).first
        #expect(after?.string("payee") == "Mécénat")
        #expect(after?.string("bank_payee") == label)

        // Point fixe : une deuxième passe ne la revoit pas.
        try store.restoreNamesEatenByRails()
        #expect(try store.database.query(
            "SELECT payee FROM transactions WHERE id = ?", [.text(bank)]
        ).first?.string("payee") == "Mécénat")
    }

    /// Un marchand nommé par son propre libellé n'est pas un rail : son nom
    /// vient de lui, et la passe ne doit pas le réécrire ligne à ligne.
    @Test("a real merchant's own label is left alone")
    func leavesARealMerchantAlone() throws {
        let (store, checking, _) = try ledger()
        let label = "ACHAT CB BASTIDE 08.09.26 EUR 4,10"
        let bank = try bankRow(store, checking, "2026-09-08", -4.10, label: label)
        let given = try bankRow(store, checking, "2026-09-08", -4.10, label: "Bastide")
        try store.database.run(
            """
            UPDATE transactions
               SET source = ?, deleted_at = datetime('now'), merge_suggested_tx_id = ?
             WHERE id = ?
            """,
            [.text(LocalWallet.source), .text(bank), .text(given)]
        )
        try store.restoreNamesEatenByRails()
        #expect(try store.database.query(
            "SELECT payee FROM transactions WHERE id = ?", [.text(bank)]
        ).first?.string("payee") == label)
    }

    @Test("one bank row settles one payment, even across syncs")
    func oneToOne() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(store: store, amountText: "4,10", merchant: "Café", card: nil, accountId: checking, on: day("2026-09-07"))
        _ = try bankRow(store, checking, "2026-09-08", -4.10)
        #expect(try LocalWallet.settle(store: store) == 1)

        // The next day, the same coffee at the same price — its bank row has
        // not arrived yet, so it must stay.
        try LocalWallet.record(store: store, amountText: "4,10", merchant: "Café", card: nil, accountId: checking, on: day("2026-09-08"))
        #expect(try LocalWallet.settle(store: store) == 0)
        #expect(try live(store, source: LocalWallet.source) == 1)
    }

    /*
     * Une tape que la banque n'a jamais réclamée ne reste pas en prévision.
     *
     * Ce qui décide n'est pas le temps écoulé — un grand livre laissé sans
     * synchro n'a rien reçu non plus — mais le fait que la banque ait parlé
     * APRÈS : une ligne postérieure prouve que le relevé a dépassé cette date
     * sans porter celle qu'on attendait.
     */
    @Test("a payment the bank never claimed stops waiting once the statement has passed it")
    func retiresWhatTheBankNeverClaimed() throws {
        let (store, checking, _) = try ledger()
        let old = Calendar(identifier: .gregorian).date(byAdding: .day, value: -20, to: Date())!
        try LocalWallet.record(
            store: store, amountText: "9,90", merchant: "Café", card: nil,
            accountId: checking, on: old
        )
        // Rien derrière elle : le relevé n'a peut-être pas été lu. Elle reste.
        #expect(try LocalWallet.expireUnclaimed(store: store) == 0)
        #expect(try live(store, source: LocalWallet.source) == 1)

        // La banque a écrit depuis, et d'un autre montant : la ligne attendue
        // n'était pas dans le relevé.
        let since = Calendar(identifier: .gregorian).date(byAdding: .day, value: -2, to: Date())!
        _ = try bankRow(
            store, checking, LocalQueries.dayFormatter.string(from: since), -42.00
        )
        #expect(try LocalWallet.expireUnclaimed(store: store) == 1)
        #expect(try live(store, source: LocalWallet.source) == 0)
    }

    /// Repose une ligne attendue à tant de jours d'ici, pour voir vieillir
    /// ce que l'app ne fait vieillir qu'en vrai.
    private func backdate(_ store: LocalStore, _ days: Int, credits: Bool) throws {
        let when = Calendar(identifier: .gregorian)
            .date(byAdding: .day, value: days, to: Date())!
        try store.database.run(
            """
            UPDATE transactions SET occurred_at = ?
            WHERE source = ? AND deleted_at IS NULL
              AND amount \(credits ? ">" : "<") 0
            """,
            [
                .text(LocalQueries.dayFormatter.string(from: when) + "T12:00:00Z"),
                .text(LocalWallet.source),
            ]
        )
    }

    /*
     * Une attente de remboursement ne se périme pas, et reconnaît son
     * crédit quelle que soit la date.
     *
     * Sa date est celle où on s'est mis à attendre, pas celle où l'enseigne
     * rendra l'argent. L'effacer au bout de quelques jours, ou lui opposer
     * une fenêtre d'une semaine, revenait au même : le vrai crédit arrivait
     * seul et le même argent comptait deux fois.
     */
    /*
     * Rendu sur-le-champ : un fait, pas une attente.
     *
     * La même tape écrivait les deux, toujours en prévision — il fallait
     * rouvrir la ligne pour dire qu'on avait déjà l'argent. Comptabilisée,
     * elle n'attend plus rien, donc elle ne peut pas être en retard.
     */
    @Test("un remboursement reçu s'écrit comptabilisé et n'attend rien")
    func refundReceivedIsBooked() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.recordRefund(
            store: store, accountId: checking, amount: 12.40,
            payee: "Boutique", categoryId: nil, received: true
        )
        let row = try store.database.query(
            "SELECT status, is_pending FROM transactions WHERE source = ?",
            [.text(LocalWallet.source)]
        ).first
        #expect(row?.string("status") == "cleared")
        #expect(row?.bool("is_pending") == false)

        // Même vieille de deux mois, elle n'est pas « en retard » : elle est là.
        try backdate(store, -60, credits: true)
        #expect(try LocalWallet.lateRefundCount(store.database) == 0)
    }

    @Test("une attente de remboursement ne s'efface pas et attrape son crédit un mois plus tard")
    func refundsWaitWithoutADeadline() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.recordRefund(
            store: store, accountId: checking, amount: 89.64,
            payee: "Boutique", categoryId: nil
        )
        try backdate(store, -40, credits: true)

        // La banque a écrit depuis, et d'un autre montant : ce qui suffirait
        // à retirer une tape.
        let since = Calendar(identifier: .gregorian)
            .date(byAdding: .day, value: -2, to: Date())!
        _ = try bankRow(
            store, checking, LocalQueries.dayFormatter.string(from: since), -42.00
        )
        #expect(try LocalWallet.expireUnclaimed(store: store) == 0)
        #expect(try live(store, source: LocalWallet.source) == 1)
        // Et elle se signale : un mois sans rien, c'est une question.
        #expect(try LocalWallet.lateRefundCount(store.database) == 1)
        // Et le volet que le badge ouvre la contient, même hors de la page
        // chargée — une seule fois quand elle y est.
        let awaited = try LocalQueries.readAwaitedRefunds(store.database)
        #expect(awaited.count == 1)
        #expect(ActivityModel.upcoming(in: [], awaited: awaited).map(\.id) == awaited.map(\.id))
        #expect(ActivityModel.upcoming(in: awaited, awaited: awaited).count == 1)

        // La tape du même jour, elle, s'en va : le délai court n'a pas bougé.
        try LocalWallet.record(
            store: store, amountText: "9,90", merchant: "Boutique", card: nil,
            accountId: checking, on: Calendar(identifier: .gregorian)
                .date(byAdding: .day, value: -40, to: Date())!
        )
        #expect(try LocalWallet.expireUnclaimed(store: store) == 1)
        #expect(try live(store, source: LocalWallet.source) == 1)

        // Le crédit arrive quarante jours après l'attente : il est le sien.
        _ = try bankRow(
            store, checking, LocalQueries.dayFormatter.string(from: since), 89.64,
            label: "VIREMENT BOUTIQUE"
        )
        #expect(try LocalWallet.settle(store: store) == 1)
        #expect(try live(store, source: LocalWallet.source) == 0)
        #expect(try LocalWallet.lateRefundCount(store.database) == 0)
    }

    /*
     * Photographier un ticket ne doit pas revenir à le perdre.
     *
     * Un ticket est attaché à une ligne par son identifiant. La tape étant
     * retirée le lendemain, un ticket resté sur elle n'est plus affiché
     * nulle part — la photo est en base, aucun écran n'y mène.
     */
    @Test("the receipt follows the payment onto the bank's row")
    func carriesTheReceipt() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "4,10", merchant: "Café", card: nil,
            accountId: checking, on: day("2026-09-07")
        )
        let tap = try store.database.scalar(
            "SELECT id FROM transactions WHERE source = ?", [.text(LocalWallet.source)]
        )?.string ?? ""
        try LocalReceipts.save(
            store: store, transactionId: tap, image: nil, text: "",
            items: [.init(label: "Café serré", amount: 4.10)]
        )
        let bank = try bankRow(store, checking, "2026-09-07", -4.10)

        #expect(try LocalWallet.settle(store: store) == 1)
        #expect(try LocalReceipts.count(store: store, transactionId: bank) == 1)
        // Avec son détail : un ticket sans ses lignes s'affiche vide.
        #expect(
            try LocalReceipts.receipts(store: store, transactionId: bank)
                .first?.items.count == 1
        )
    }

    /// Et ceux d'avant, restés derrière, suivent le lien que la tape garde.
    @Test("a receipt left behind by an earlier settlement finds its bank row")
    func rehomesAnOrphanedReceipt() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "4,10", merchant: "Café", card: nil,
            accountId: checking, on: day("2026-09-07")
        )
        let tap = try store.database.scalar(
            "SELECT id FROM transactions WHERE source = ?", [.text(LocalWallet.source)]
        )?.string ?? ""
        let bank = try bankRow(store, checking, "2026-09-07", -4.10)
        #expect(try LocalWallet.settle(store: store) == 1)

        // L'état d'avant : le ticket est resté sur la tape retirée.
        try store.database.run(
            "UPDATE receipts SET transaction_id = ? WHERE transaction_id = ?",
            [.text(tap), .text(bank)]
        )
        try LocalReceipts.save(
            store: store, transactionId: tap, image: nil, text: "",
            items: [.init(label: "Café serré", amount: 4.10)]
        )
        #expect(try LocalReceipts.count(store: store, transactionId: bank) == 0)

        #expect(try LocalWallet.rehomeReceipts(store: store) == 1)
        #expect(try LocalReceipts.count(store: store, transactionId: bank) == 1)
        #expect(
            try LocalReceipts.receipts(store: store, transactionId: bank)
                .first?.items.count == 1
        )
    }

    /// Un ticket déplacé par n'importe quel chemin emmène son détail.
    @Test("receipt lines realign on whatever row their receipt now sits")
    func realignsReceiptLines() throws {
        let (store, checking, _) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "4,10", merchant: "Café", card: nil,
            accountId: checking, on: day("2026-09-07")
        )
        let tap = try store.database.scalar(
            "SELECT id FROM transactions WHERE source = ?", [.text(LocalWallet.source)]
        )?.string ?? ""
        try LocalReceipts.save(
            store: store, transactionId: tap, image: nil, text: "",
            items: [.init(label: "Café serré", amount: 4.10)]
        )
        let bank = try bankRow(store, checking, "2026-09-07", -4.10)
        // Le ticket seul est déplacé, comme le faisaient les anciennes versions.
        try store.database.run(
            "UPDATE receipts SET transaction_id = ? WHERE transaction_id = ?",
            [.text(bank), .text(tap)]
        )
        #expect(
            try LocalReceipts.receipts(store: store, transactionId: bank)
                .first?.items.isEmpty == true
        )

        try LocalWallet.rehomeReceipts(store: store)
        #expect(
            try LocalReceipts.receipts(store: store, transactionId: bank)
                .first?.items.count == 1
        )
    }

    @Test("a payment of the last few days keeps waiting for its bank row")
    func keepsARecentPayment() throws {
        let (store, checking, _) = try ledger()
        let yesterday = Calendar(identifier: .gregorian).date(byAdding: .day, value: -1, to: Date())!
        try LocalWallet.record(
            store: store, amountText: "9,90", merchant: "Café", card: nil,
            accountId: checking, on: yesterday
        )
        _ = try bankRow(
            store, checking, LocalQueries.dayFormatter.string(from: Date()), -42.00
        )
        #expect(try LocalWallet.expireUnclaimed(store: store) == 0)
        #expect(try live(store, source: LocalWallet.source) == 1)
    }

    /*
     * Des dates relatives, et pas de ligne postérieure au délai de grâce.
     *
     * Les deux pièges de cette épreuve, qui n'en étaient pas le jour où elle
     * a été écrite. Ses dates de septembre étaient alors celles de la
     * semaine ; deux mois plus tard la tape est vieille, et `settle` termine
     * en abandonnant les tapes que le relevé a dépassées. La ligne « trop
     * tard » était justement la preuve que la banque ne la porterait jamais :
     * elle ne manquait pas la tape, elle la retirait — ce que `settle`
     * rapportait comme zéro règlement, exactement ce qu'on vérifiait, mais la
     * tape ne survivait pas pour le dire. Ce cas-là a son épreuve à lui, plus
     * haut, et c'est là qu'il appartient.
     */
    @Test("another amount, another account or an earlier row does not settle it")
    func noFalseMatch() throws {
        let (store, checking, other) = try ledger()
        let calendar = Calendar(identifier: .gregorian)
        func iso(_ daysAgo: Int) -> String {
            LocalQueries.dayFormatter.string(
                from: calendar.date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
            )
        }
        try LocalWallet.record(
            store: store, amountText: "4,10", merchant: "Café", card: nil,
            accountId: checking, on: calendar.date(byAdding: .day, value: -3, to: Date())!
        )
        _ = try bankRow(store, checking, iso(2), -4.20)   // different amount
        _ = try bankRow(store, other, iso(2), -4.10)      // different account
        _ = try bankRow(store, checking, iso(4), -4.10)   // the day before the tap
        #expect(try LocalWallet.settle(store: store) == 0)
        #expect(try live(store, source: LocalWallet.source) == 1)
    }
}

// MARK: - Merchant logos

@Suite("Merchant logos")
struct MerchantLogoTests {
    @Test("a known merchant is found by whole words, the more specific name first", arguments: [
        ("netflix com", "netflix.com"),
        ("uber eats help uber com", "ubereats.com"),
        ("uber bv", "uber.com"),
        ("h&m 1234", "hm.com"),
        ("amzn mktp fr", "amazon.com"),
        ("prime video", "primevideo.com"),
    ])
    func known(_ key: String, _ domain: String) {
        #expect(KnownMerchants.domain(forKey: key) == domain)
    }

    @Test("a person or a small shop gets no brand's logo", arguments: [
        "claude martin", "le comptoir", "boulangerie du coin", "applebees", "", "orangerie du parc",
    ])
    func unknown(_ key: String) {
        #expect(KnownMerchants.domain(forKey: key) == nil)
    }

    /// Deux marques dans une même clé, et c'est celle du marchand qui
    /// compte, pas celle du rail qui encaisse pour lui.
    @Test("the merchant behind the rail keeps its own logo", arguments: [
        ("paypal netflix", "netflix.com"),
        ("paypal ikea", "ikea.com"),
        ("sumup decathlon", "decathlon.com"),
        // Tronqué à six lettres par la caisse : le préfixe suffit.
        ("paypal flixbu", "flixbus.com"),
        ("paypal trenit", "trenitalia.com"),
        ("paypal decath", "decathlon.com"),
    ])
    func behindTheRail(_ key: String, _ domain: String) {
        #expect(KnownMerchants.domain(forKey: key) == domain)
    }

    /// Le rail reste le rail quand aucune autre marque ne se nomme derrière
    /// lui : « paieme » n'est pas un marchand, ce 4x EST PayPal.
    @Test("a rail on its own is still itself")
    func railAlone() {
        #expect(KnownMerchants.domain(forKey: "paypal") == "paypal.com")
        #expect(KnownMerchants.domain(forKey: "paypal europe") == "paypal.com")
        #expect(KnownMerchants.domain(forKey: "paypal paieme") == "paypal.com")
    }

    @Test("a typed address comes down to the site's name")
    func domains() {
        #expect(MerchantLogos.normalizedDomain("https://www.Le-Comptoir.fr/menu?x=1") == "le-comptoir.fr")
        #expect(MerchantLogos.normalizedDomain("  shop.example.co.uk ") == "shop.example.co.uk")
        #expect(MerchantLogos.normalizedDomain("le comptoir") == nil)
        #expect(MerchantLogos.normalizedDomain("comptoir") == nil)
        #expect(MerchantLogos.normalizedDomain("comptoir.1") == nil)
        #expect(MerchantLogos.normalizedDomain("") == nil)
    }

    @Test("the touch icon comes first, then the largest, never an SVG")
    func iconLinks() throws {
        let html = """
        <head>
          <link rel="icon" href="/favicon-32.png" sizes="32x32">
          <link rel='shortcut icon' href='favicon.ico'>
          <link rel="icon" type="image/svg+xml" href="/logo.svg">
          <link rel="stylesheet" href="/site.css">
          <LINK REL="apple-touch-icon" SIZES="180x180" HREF="https://cdn.example.org/touch.png">
        </head>
        """
        let base = try #require(URL(string: "https://www.example.org/fr/"))
        #expect(LogoFetcher.iconLinks(in: html, base: base).map(\.absoluteString) == [
            "https://cdn.example.org/touch.png",
            "https://www.example.org/favicon-32.png",
            "https://www.example.org/fr/favicon.ico",
        ])
    }

    /// L'annuaire ne doit servir qu'en dernier et nommer le domaine, rien
    /// d'autre : c'est tout ce qui sort du téléphone, et l'ordre place
    /// d'abord celui qui ne trace pas.
    @Test("l'annuaire d'icônes demande le domaine, et lui seul")
    func directoryAsksForTheDomainOnly() throws {
        let urls = LogoFetcher.directory("exemple.fr").map(\.absoluteString)
        #expect(urls == [
            "https://icons.duckduckgo.com/ip3/exemple.fr.ico",
            "https://www.google.com/s2/favicons?domain=exemple.fr&sz=256",
        ])
        #expect(!urls.contains { $0.contains("€") || $0.contains("amount") })
    }

    @Test("a family declared twelve times keeps two, so the next one is reached")
    func iconFamiliesAreCapped() throws {
        let sizes = [57, 60, 72, 76, 114, 120, 144, 152, 180]
        let touch = sizes
            .map { "<link rel=\"apple-touch-icon\" sizes=\"\($0)x\($0)\" href=\"/touch-\($0).png\">" }
            .joined(separator: "\n")
        let html = """
        <head>
        \(touch)
          <link rel="icon" href="/chrome-192.png" sizes="192x192">
          <link rel="icon" href="/favicon-32.png" sizes="32x32">
        </head>
        """
        let base = try #require(URL(string: "https://www.example.org/"))
        #expect(LogoFetcher.iconLinks(in: html, base: base).map(\.absoluteString) == [
            "https://www.example.org/touch-180.png",
            "https://www.example.org/touch-152.png",
            "https://www.example.org/chrome-192.png",
            "https://www.example.org/favicon-32.png",
        ])
    }

    @Test("the emoji field keeps pictographs, not digits or signs", arguments: [
        ("🥐", true), ("❤️", true), ("🇮🇹", true), ("1", false), ("#", false), ("a", false),
    ])
    func emoji(_ text: String, _ isEmoji: Bool) throws {
        let character = try #require(text.first)
        #expect(MerchantNameSheet.isEmoji(character) == isEmoji)
    }
}

// MARK: - What the automation tried

/*
 * Le journal d'une action qui tourne sans écran.
 *
 * Toute la valeur du journal tient dans un cas : celui où le paiement n'a pas
 * pu être enregistré. Ce sont donc les échecs qu'on éprouve ici, pas les
 * réussites — et le fait qu'une tentative ouverte puis jamais close se lise
 * quand même, parce qu'un processus tué en arrière-plan ne repasse pas.
 */
@Suite("Automation journal", .serialized)
struct WalletJournalTests {
    @Test("A failed attempt keeps what Wallet handed over, and why it failed")
    func failureKeepsTheInput() throws {
        let store = try ledger()
        let id = WalletLog.begin(
            store: store, amountText: "12,50 €", merchant: "Chez Rosa", card: "MA BANQUE"
        )
        WalletLog.finish(store: store, id: id, outcome: .failed, detail: "Montant illisible")

        let attempt = try #require(WalletLog.recent(store: store).first)
        #expect(attempt.outcome == .failed)
        #expect(attempt.amountText == "12,50 €")
        #expect(attempt.merchant == "Chez Rosa")
        #expect(attempt.detail == "Montant illisible")
    }

    @Test("An attempt never closed stays readable as interrupted")
    func interruptedStaysOpen() throws {
        let store = try ledger()
        WalletLog.begin(store: store, amountText: "4,10", merchant: "Le Comptoir", card: nil)

        let attempt = try #require(WalletLog.recent(store: store).first)
        #expect(attempt.outcome == .started)
    }

    @Test("The newest attempt comes first, and the table does not grow forever")
    func newestFirstAndBounded() throws {
        let store = try ledger()
        for index in 1...(WalletLog.keep + 5) {
            let id = WalletLog.begin(
                store: store, amountText: "\(index),00", merchant: "Le Comptoir", card: nil
            )
            WalletLog.finish(store: store, id: id, outcome: .recorded)
        }
        let kept = try #require(
            try store.database.scalar("SELECT COUNT(*) FROM wallet_attempts")?.int
        )
        #expect(kept == WalletLog.keep)
    }

    private func ledger() throws -> LocalStore {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-journal-\(UUID().uuidString).db")
        return try LocalStore(url: url)
    }
}

// MARK: - A merchant's own picture

@Suite("Merchant picture")
struct MerchantPictureTests {
    /*
     * Une photo d'iPhone pèse quelques mégaoctets ; la base la porte, la
     * sauvegarde la recopie, et la bulle qui l'affiche fait cinquante points.
     * Ce qui est gardé doit donc être petit, carré, et non déformé.
     */
    @Test("A wide photo is squared and shrunk to a few tens of kilobytes")
    func wideBecomesSmallSquare() throws {
        let wide = UIGraphicsImageRenderer(size: CGSize(width: 1600, height: 900)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1600, height: 900))
        }
        let data = try #require(MerchantLogos.thumbnail(wide))
        let kept = try #require(UIImage(data: data))
        #expect(kept.size.width == MerchantLogos.pictureSide)
        #expect(kept.size.height == MerchantLogos.pictureSide)
        #expect(data.count < 80_000)
    }
}

// MARK: - The same shop under two labels

/*
 * La banque tronque, Apple Pay pas.
 *
 * Le relevé ne garde que les premiers caractères du commerçant — « SumUp
 * *LE COMPTO » — là où Wallet transmet « SumUp *LE COMPTOIR SARL ». Deux
 * libellés pour une seule boutique, donc deux clés, donc deux renommages à
 * faire pour un seul marchand. Une clé qui est le préfixe exact d'une autre
 * est précisément ce que produit une troncature : les deux désignent le
 * même commerce.
 *
 * Éprouvé sur la résolution seule, à qui l'on donne sa table : le magasin
 * partagé est celui de l'app, et un test n'a rien à y écrire.
 */
@Suite("Truncated bank labels")
struct TruncatedLabelTests {
    private let named = ["sumup *le comptoir sarl": "Le Comptoir"]
    private let truncated = ["sumup *le compto": "Le Comptoir"]

    @Test("Naming the Apple Pay label also names the bank's truncated one")
    func renameReachesTheBankLabel() {
        #expect(MerchantNames.resolve("sumup *le compto", in: named) == "Le Comptoir")
    }

    @Test("And the other way round: the bank's label covers Apple Pay's")
    func renameReachesTheWalletLabel() {
        #expect(MerchantNames.resolve("sumup *le comptoir sarl", in: truncated) == "Le Comptoir")
    }

    @Test("A name given to this very label wins over a truncation of it")
    func exactNameWins() {
        let table = ["chez rosa": "Chez Rosa", "chez rosa traiteur": "Rosa Traiteur"]
        #expect(MerchantNames.resolve("chez rosa traiteur", in: table) == "Rosa Traiteur")
        #expect(MerchantNames.resolve("chez rosa", in: table) == "Chez Rosa")
    }

    @Test("Too short to be a truncation, so it stays its own merchant")
    func shortKeysStayApart() {
        // « bar » n'est pas une troncature : c'est un mot.
        #expect(MerchantNames.resolve("bar", in: ["bar du coin": "Bar du Coin"]) == nil)
    }

    @Test("Two merchants that merely start alike are not merged")
    func neighboursStayApart() {
        let table = ["boulangerie du port": "Le Fournil"]
        #expect(MerchantNames.resolve("boulangerie centrale", in: table) == nil)
    }
}

/*
 * Nommer un abonnement sans renommer le rail qui l'encaisse.
 *
 * Un intermédiaire de paiement prélève pour des dizaines de marchands sous
 * son seul nom : un abonnement y côtoie des dizaines d'autres
 * prélèvements sans rapport. Le nom donné à l'abonnement doit donc tenir à l'écart des
 * clés de marchand — et la règle de troncature, qui ne compare que des
 * préfixes, est précisément ce qui pourrait les rapprocher.
 */
/*
 * Le pli des échéanciers suit le filtre de la page.
 *
 * Il arrive entier — les échéanciers ne se paginent pas — donc c'est l'écran
 * qui doit l'accorder à ce que la liste montre, sinon « 5 paiements en
 * plusieurs fois » s'affiche au-dessus de quatre résultats sans rapport.
 */
@Suite("Instalment fold obeys the filter")
struct InstalmentFilterTests {
    private func plan() throws -> LocalInstalments.Schedule {
        let store = try LocalStore(
            url: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("florin-fold-\(UUID().uuidString).db")
        )
        let account = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        """)
        let calendar = Calendar(identifier: .gregorian)
        var parts = DateComponents()
        parts.year = 2027; parts.month = 3; parts.day = 10; parts.hour = 12
        let day = try #require(calendar.date(from: parts))
        try LocalInstalments.record(
            store: store, accountId: account, payee: "Le Comptoir", memo: "ski",
            categoryId: nil, from: day, instalments: [100, 100, 100],
            purchase: 300, calendar: calendar
        )
        return try #require(try LocalInstalments.schedules(store.database).first)
    }

    @Test("No filter, nothing hidden")
    func unfilteredPasses() throws {
        #expect(try plan().matches(TxFilter()))
    }

    @Test("A search that misses the purchase drops its fold")
    func searchExcludes() throws {
        let plan = try plan()
        var filter = TxFilter()
        filter.search = "comptoir"
        #expect(plan.matches(filter))
        filter.search = "  SKI "
        #expect(plan.matches(filter))
        filter.search = "cadeau"
        #expect(!plan.matches(filter))
    }

    @Test("An instalment is a spend that is already decided")
    func directionAndQueue() throws {
        let plan = try plan()
        var income = TxFilter()
        income.direction = .income
        #expect(!plan.matches(income))
        var queue = TxFilter()
        queue.needsReview = true
        #expect(!plan.matches(queue))
    }

    @Test("Another account's purchase is not this account's")
    func accountExcludes() throws {
        var filter = TxFilter()
        filter.accountId = "un-autre-compte"
        #expect(try !plan().matches(filter))
    }
}

@Suite("Une boutique, deux caisses")
struct MerchantPunctuationTests {
    /// Le relevé coupe et crie, Wallet ponctue : même boutique.
    private let bank = "ACHAT CB PMC COMMERCIA 06.10.26 EUR          3,70 CARTE NO  731 OC"
    private let wallet = "P.m.c. Commerciale Grenier"

    @Test("Les points de la caisse ne font pas un second marchand")
    func punctuationDoesNotSplit() {
        #expect(MerchantNames.sameMerchant(
            MerchantNames.key(bank), MerchantNames.key(wallet)
        ))
    }

    @Test("Renommé sous le libellé de la banque, nommé sous celui d'Apple Pay")
    func renameReachesBothLabels() {
        let table = [MerchantNames.key(bank): "Chez Mamie"]
        #expect(MerchantNames.resolve(MerchantNames.key(wallet), in: table) == "Chez Mamie")
    }

    @Test("La ponctuation reste à l'affichage")
    func displayKeepsPunctuation() {
        #expect(MerchantNames.merchantWords(wallet) == wallet)
    }

    @Test("Le relevé retire le tiret, le marchand reste le même")
    func punctuationDropDoesNotCreateAStranger() {
        // La banque a écrit « LE PETRIN - RIVE GAUCHE » un an, puis sans tiret.
        let dashed = MerchantNames.key("ACHAT CB LE PETRIN - RIVE GAUCHE 11.11.26 EUR 9,40 CARTE NO 123")
        let plain = MerchantNames.key("ACHAT CB LE PETRIN RIVE GAUCHE 11.11.26 EUR 9,40 CARTE NO 123")
        #expect(dashed != plain)
        #expect(MerchantNames.sameMerchant(dashed, plain))
        #expect(MerchantNames.resolve(plain, in: [dashed: "Le Pétrin"]) == "Le Pétrin")
    }

    @Test("Le libellé tapé à la main figure parmi ceux qu'on a nommés pareil")
    func keysNamingReachesTheHandTypedLabel() {
        // « Le Pétrin » renommé depuis le libellé long ; la ligne saisie à la
        // main porte le nom lui-même, et n'a donc aucune entrée à elle.
        let table = ["le petrin - rive gauche": "Le Pétrin"]
        let twins = MerchantNames.keysNaming("le petrin rive gauche", in: table)
        #expect(twins.contains("le petrin"))
        // Et un libellé que personne n'a nommé ne traîne personne avec lui.
        #expect(MerchantNames.keysNaming("chez marco", in: table).isEmpty)
    }

    @Test("Un mot de plus ne désigne pas quelqu'un d'autre sous la barre")
    func compactComparisonKeepsItsFloor() {
        // « Le Bar » seul est trop court pour faire autorité sur ce qui
        // commence pareil : le plancher tient, la ponctuation n'y change rien.
        #expect(!MerchantNames.sameMerchant("petrin", "petrin rive gauche"))
        #expect(!MerchantNames.sameMerchant("le bar", "le bar - tabac du coin"))
    }
}

/*
 * Ce que le champ « Bénéficiaire » propose pendant qu'on tape.
 *
 * Trois exigences : des noms et non des libellés, un seul par marchand même
 * quand deux libellés le désignent, et le plus fréquent d'abord — parce que
 * c'est presque toujours celui-là.
 */
@Suite("Marchands proposés à la saisie", .serialized)
struct KnownPayeeTests {
    @Test("Les noms, une fois chacun, du plus fréquent au moins")
    func suggestionsAreNamesDeduplicatedByMerchant() throws {
        let store = try LocalStore(
            url: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("florin-known-\(UUID().uuidString).db")
        )
        let account = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        """)
        func add(_ payee: String, _ times: Int, transfer: Bool = false) throws {
            for index in 0..<times {
                try store.database.run(
                    """
                    INSERT INTO transactions
                        (id, account_id, occurred_at, amount, currency, payee,
                         normalized_payee, source, status, needs_review, transfer_pair_id)
                    VALUES (?, ?, '2026-10-01', -9.90, 'EUR', ?, ?, 'manual', 'cleared', 0, ?)
                    """,
                    [
                        .text(UUID().uuidString), .text(account), .text(payee),
                        .text(payee.lowercased()),
                        transfer ? .text("pair-\(index)") : .null,
                    ]
                )
            }
        }
        // Deux libellés pour le même marchand : la référence tombe, le nom
        // reste, et il ne se propose qu'une fois.
        try add("Boutique REF 123456", 3)
        try add("Boutique", 1)
        try add("Pressing du coin", 5)
        // Un virement n'a pas de bénéficiaire à proposer.
        try add("Livret", 9, transfer: true)

        let known = try LocalQueries.knownPayees(store.database)
        #expect(known.map(\.name) == ["Pressing du coin", "Boutique"])
        #expect(known.map(\.key) == ["pressing du coin", "boutique"])
    }
}

@Suite("Le même nom, la même tête")
struct SharedNameTests {
    private let names = [
        "pas commercial": "Chez Mamie",
        "chez mamie": "chez  MAMIE",
        "le comptoir": "Le Comptoir",
        "sans nom": "",
    ]

    @Test("Deux libellés nommés pareil se retrouvent, casse et espaces compris")
    func twinsFound() {
        #expect(Set(MerchantNames.keysSharing(nameOf: "pas commercial", in: names))
            == ["chez mamie"])
        #expect(Set(MerchantNames.keysSharing(nameOf: "chez mamie", in: names))
            == ["pas commercial"])
    }

    @Test("Une clé tronquée hérite du nom de sa voisine, donc de ses jumeaux")
    func truncatedKeyFindsTwins() {
        #expect(Set(MerchantNames.keysSharing(nameOf: "pas commerciale grenier", in: names))
            == ["pas commercial", "chez mamie"])
    }

    /*
     * Le cas d'un achat saisi à la main sous le nom qu'on lit à l'écran.
     *
     * Le relevé écrit « ACHAT CB ONE*… » et on a renommé une fois ; le même
     * achat retapé à la main porte le nom, pas le libellé. Sans lien, c'était
     * un second marchand — autre tête, autre ligne dans l'analyse.
     */
    @Test("Le libellé qui EST le nom donné retrouve le marchand")
    func typingTheGivenNameFindsIt() {
        // « one boutique c » est ce que la banque écrit, « Boutique » ce
        // qu'on lit : les deux clés n'ont pas une lettre en commun.
        let given = ["one boutique c": "Boutique"]
        #expect(MerchantNames.resolve("boutique", in: given) == "Boutique")
        #expect(MerchantNames.keysSharing(nameOf: "boutique", in: given) == ["one boutique c"])

        // Et le lien ne s'invente pas : un nom que personne ne porte reste
        // sans marchand, même long.
        #expect(MerchantNames.resolve("jamais entendu", in: given) == nil)
    }

    @Test("Un nom unique, un nom vide ou une clé inconnue ne jumellent personne")
    func noTwins() {
        #expect(MerchantNames.keysSharing(nameOf: "le comptoir", in: names).isEmpty)
        #expect(MerchantNames.keysSharing(nameOf: "sans nom", in: names).isEmpty)
        #expect(MerchantNames.keysSharing(nameOf: "jamais vu", in: names).isEmpty)
    }
}

@Suite("Searching by words and amounts")
struct TxSearchTests {
    @Test("Un entier cherche l'euro, un décimal le centime")
    func amountRanges() {
        let euro = TxSearch.amountRange("8")
        #expect(euro?.low == 8)
        #expect(euro?.high == 9)
        let cents = TxSearch.amountRange("8,50")
        #expect(cents.map { $0.low < 8.5 && 8.5 < $0.high } == true)
        #expect(cents.map { $0.high < 8.51 } == true)
        #expect(TxSearch.amountRange("comptoir") == nil)
    }

    @Test("Le montant cherché est celui qu'on a payé, signe compris")
    func amountIgnoresSign() {
        #expect(TxSearch.matches("8", texts: [], amount: -8.40))
        #expect(TxSearch.matches("8,40", texts: [], amount: -8.40))
        #expect(!TxSearch.matches("8,40", texts: [], amount: -8.50))
        #expect(!TxSearch.matches("9", texts: [], amount: -8.40))
    }

    @Test("Un nombre ne se retrouve pas dans un morceau d'un autre nombre")
    func numberIsNotAFragment() {
        #expect(!TxSearch.matches("8", texts: ["le comptoir 18 11 25"], amount: -5))
        #expect(TxSearch.matches("731", texts: ["carte no 731 oc"], amount: -5))
    }

    @Test("Les mots comptent, pas leur ordre ni ce qui les sépare")
    func tokensIgnoreSpacing() {
        #expect(TxSearch.tokens("  comptoir   grenier ") == ["comptoir", "grenier"])
        #expect(TxSearch.tokens("   ").isEmpty)
    }

    @Test("La virgule collée à la date ne la déguise plus en nom")
    func dateWithTrailingComma() {
        let label = "ACHAT CB LE COMPTOIR 07.03.26, EUR 11,50 CARTE NO 731, OC"
        #expect(PayeeText.clean(label) == "LE COMPTOIR")
        #expect(PayeeText.clean("ACHAT CB LE COMPTOIR 07.03.26 EUR 11,50") == "LE COMPTOIR")
    }
}

@Suite("Subscription keys")
struct SeriesKeyTests {
    private let payee = "PRELEVEMENT DE Passerelle Europe S.a, l. et Cie S.C.A, REF : 1234567890123"

    @Test("A series carries its merchant and its amount")
    func keyCarriesBoth() {
        let key = MerchantNames.seriesKey(payee, amount: -7.40)
        #expect(MerchantNames.series(of: key)?.cents == 740)
        #expect(MerchantNames.series(of: key)?.merchant == MerchantNames.key(payee))
        #expect(key != MerchantNames.seriesKey(payee, amount: -18.20))
        // Le signe de l'opération ne fait pas deux séries.
        #expect(key == MerchantNames.seriesKey(payee, amount: 7.40))
    }

    @Test("A merchant key is never read as a series")
    func merchantKeysAreNotSeries() {
        #expect(MerchantNames.series(of: MerchantNames.key(payee)) == nil)
        #expect(MerchantNames.series(of: "§") == nil)
        #expect(MerchantNames.series(of: "§999") == nil)
        #expect(MerchantNames.series(of: "§ passerelle") == nil)
    }

    @Test("Naming the subscription leaves the merchant's other charges alone")
    func seriesDoesNotReachTheMerchant() {
        let table = [MerchantNames.seriesKey(payee, amount: 7.40): "Mon nuage"]
        #expect(MerchantNames.resolve(MerchantNames.key(payee), in: table) == nil)
        #expect(MerchantNames.resolve(
            MerchantNames.seriesKey(payee, amount: 18.20), in: table) == nil)
        #expect(MerchantNames.resolve(
            MerchantNames.seriesKey(payee, amount: 7.40), in: table) == "Mon nuage")
    }

    @Test("And naming the merchant does not name one of its subscriptions")
    func merchantDoesNotReachTheSeries() {
        let table = [MerchantNames.key(payee): "Passerelle"]
        #expect(MerchantNames.resolve(
            MerchantNames.seriesKey(payee, amount: 7.40), in: table) == nil)
    }
}

/*
 * Un virement dont la banque change le libellé.
 *
 * Le salaire arrive annoncé sous un numéro de compte, puis comptabilisé sous
 * le nom de l'employeur : deux libellés sans un mot en commun. Les mots ne
 * peuvent rien en dire — pire, le nom de famille traverse tous les virements
 * du grand livre et tire vers la mauvaise catégorie de revenus. Ce qui ne
 * bouge pas, c'est la forme : même compte, même montant, même semaine.
 */
@Suite("Recurring credits")
struct RecurringCreditTests {
    private func ledger() throws -> (LocalStore, account: String, salary: String, extra: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-rhythm-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        let earning = UUID().uuidString
        let salary = UUID().uuidString, extra = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        INSERT INTO category_groups (id, name, kind) VALUES ('\(earning)', 'Revenus', 'income');
        INSERT INTO categories (id, group_id, name) VALUES ('\(salary)', '\(earning)', 'Salaires');
        INSERT INTO categories (id, group_id, name) VALUES ('\(extra)', '\(earning)', 'Gains additionnels');
        """)
        return (store, account, salary, extra)
    }

    @discardableResult
    private func row(
        _ store: LocalStore, _ account: String, _ date: String, _ payee: String,
        _ amount: Double, category: String?
    ) throws -> String {
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, category_id)
            VALUES (?, ?, ?, ?, 'EUR', ?, ?, 'enable_banking', 'cleared', 0, ?)
            """,
            [.text(id), .text(account), .text(date), .real(amount), .text(payee),
             .text(payee.lowercased()), category.map { SQLiteValue.text($0) } ?? .null]
        )
        return id
    }

    /// Cinq mois du même virement, puis un sixième sous un libellé inédit.
    private func salaried(_ store: LocalStore, _ account: String, _ salary: String) throws {
        for (index, day) in ["2026-04-27", "2026-05-27", "2026-06-26", "2026-07-29", "2026-08-27"].enumerated() {
            try row(store, account, day, "VIREMENT DE TELECOM SA", 2000 + Double(index), category: salary)
        }
    }

    @Test("a credit the words cannot name is named by its rhythm")
    func rhythmNamesTheSalary() throws {
        let (store, account, salary, _) = try ledger()
        try salaried(store, account, salary)

        let memory = try LocalCategoriser.remember(store: store)
        let hit = LocalCategoriser.suggest(
            memory, payee: "FR7630000000000000000000123 DUPONT", amount: 2006,
            accountId: account, date: "2026-09-28"
        )
        #expect(hit?.categoryId == salary)
        #expect((hit?.confidence ?? 0) >= LocalCategoriser.applyThreshold)
    }

    /// Le même virement, mais le grand livre n'a pas encore quatre mois à
    /// montrer : trois fois n'est pas une habitude.
    @Test("three months are not a habit")
    func threeMonthsAreNotEnough() throws {
        let (store, account, salary, _) = try ledger()
        for day in ["2026-06-26", "2026-07-29", "2026-08-27"] {
            try row(store, account, day, "VIREMENT DE TELECOM SA", 2000, category: salary)
        }

        let memory = try LocalCategoriser.remember(store: store)
        let hit = LocalCategoriser.suggest(
            memory, payee: "FR7630000000000000000000123 DUPONT", amount: 2000,
            accountId: account, date: "2026-09-28"
        )
        #expect(hit == nil)
    }

    /// Un passé partagé ne décide rien : quatre mois, deux catégories.
    @Test("a divided past decides nothing")
    func dividedPastStaysSilent() throws {
        let (store, account, salary, extra) = try ledger()
        try row(store, account, "2026-05-27", "VIREMENT DE TELECOM SA", 2000, category: salary)
        try row(store, account, "2026-06-26", "VIREMENT DE TELECOM SA", 2000, category: salary)
        try row(store, account, "2026-07-29", "VIREMENT DE TELECOM SA", 2000, category: extra)
        try row(store, account, "2026-08-27", "VIREMENT DE TELECOM SA", 2000, category: salary)

        let memory = try LocalCategoriser.remember(store: store)
        let hit = LocalCategoriser.suggest(
            memory, payee: "FR7630000000000000000000123 DUPONT", amount: 2000,
            accountId: account, date: "2026-09-28"
        )
        #expect(hit == nil)
    }

    /// Le même montant, le même compte, mais versé n'importe quand : une
    /// rentrée régulière tombe dans la même semaine, pas à trois semaines près.
    @Test("a credit that lands anywhere in the month is not recurring")
    func scatteredDaysStaySilent() throws {
        let (store, account, salary, _) = try ledger()
        for day in ["2026-05-03", "2026-06-14", "2026-07-08", "2026-08-11"] {
            try row(store, account, day, "VIREMENT DE TELECOM SA", 2000, category: salary)
        }

        let memory = try LocalCategoriser.remember(store: store)
        let hit = LocalCategoriser.suggest(
            memory, payee: "FR7630000000000000000000123 DUPONT", amount: 2000,
            accountId: account, date: "2026-09-28"
        )
        #expect(hit == nil)
    }

    /// Une dépense mensuelle du même montant ne suffit pas : trop d'achats se
    /// répètent au même prix sans être la même chose.
    @Test("a monthly debit of the same size is left alone")
    func debitsAreLeftAlone() throws {
        let (store, account, _, _) = try ledger()
        let spending = UUID().uuidString, rent = UUID().uuidString
        try store.database.exec("""
        INSERT INTO category_groups (id, name, kind) VALUES ('\(spending)', 'Charges', 'expense');
        INSERT INTO categories (id, group_id, name) VALUES ('\(rent)', '\(spending)', 'Loyer');
        """)
        for day in ["2026-05-02", "2026-06-02", "2026-07-02", "2026-08-02"] {
            try row(store, account, day, "PRELEVEMENT JOIVY", -800, category: rent)
        }

        let memory = try LocalCategoriser.remember(store: store)
        let hit = LocalCategoriser.suggest(
            memory, payee: "FR7630000000000000000000123 DUPONT", amount: -800,
            accountId: account, date: "2026-09-02"
        )
        #expect(hit == nil)
    }

    /// Le numéro de compte quitte la ligne, ce qui l'accompagne reste.
    @Test("an account number is not shown as a name")
    func ibanLeavesTheLabel() throws {
        #expect(PayeeText.clean("FR7630000000000000000000123 DUPONT") == "DUPONT")
        // Rien d'autre à dire : mieux vaut le code-barres qu'une ligne vide.
        #expect(PayeeText.clean("FR7630000000000000000000123") == "FR7630000000000000000000123")
    }

    /// Le libellé ne nomme que le compte d'arrivée : la ligne porte ce qu'elle
    /// est, pas le nom de famille de celui qui la lit.
    @Test("a label that names only the account is titled by its category")
    func ownAccountRowIsTitledByCategory() throws {
        #expect(
            PayeeText.title("VIREMENT DE TELECOM SA", category: "Salaires")
                == PayeeText.humanize("VIREMENT DE TELECOM SA")
        )
        let named = MerchantNames.shared.name(for: "FR7630000000000000000000123 DUPONT")
        // Sans compte connu de ce numéro, rien ne change : c'est la liste des
        // comptes qui autorise la substitution, pas la forme du libellé.
        #expect(named == nil)
        #expect(
            PayeeText.title("FR7630000000000000000000123 DUPONT", category: "Salaires") == "Dupont"
        )
    }
}

// MARK: - Announcements settling into bookings

/*
 * Une banque annonce un virement, puis le comptabilise sous un autre nom.
 *
 * Les deux libellés ne partagent alors aucun mot : l'annonce nomme le compte
 * d'arrivée, la comptabilisation nomme l'émetteur. La ligne annoncée doit
 * pourtant céder la place à celle qui la réalise, faute de quoi le mois
 * compte deux fois le même virement.
 */
@Suite("Announced then booked")
struct AnnouncedThenBookedTests {
    private let own: Set<String> = ["FR7630000000000000000000123"]

    @Test("an announcement made under one's own account number gives way")
    func ownNumberAnnouncementSettles() {
        #expect(
            BankingSync.labelsAgree(
                "VIREMENT DE ATELIERS MARTIN",
                "FR7630000000000000000000123 DUPONT",
                own: own
            )
        )
    }

    /// C'est la liste des comptes qui tranche, pas la forme du libellé : sans
    /// elle, les deux textes restent deux opérations distinctes.
    @Test("without the ledger's accounts the two labels stay apart")
    func withoutTheAccountsTheyStayApart() {
        #expect(
            !BankingSync.labelsAgree(
                "VIREMENT DE ATELIERS MARTIN",
                "FR7630000000000000000000123 DUPONT",
                own: []
            )
        )
    }

    /// Le même numéro écrit autrement reste le même compte.
    @Test("the same number written differently is the same account")
    func theSameNumberWrittenDifferently() {
        #expect(
            BankingSync.labelsAgree(
                "VIREMENT DE ATELIERS MARTIN",
                "fr76 3000 0000 0000 0000 0000 123 DUPONT",
                own: own
            )
        )
    }

    /// Un numéro qui n'est pas le sien ne donne aucun passe-droit.
    @Test("someone else's account number decides nothing")
    func anotherNumberDecidesNothing() {
        #expect(
            !BankingSync.labelsAgree(
                "VIREMENT DE ATELIERS MARTIN",
                "FR7612345678901234567890999 ROSA",
                own: own
            )
        )
    }

    /// Le garde-fou tient toujours : deux commerçants du même montant le même
    /// jour restent deux opérations.
    @Test("two merchants still disagree")
    func twoMerchantsStillDisagree() {
        #expect(!BankingSync.labelsAgree("LE COMPTOIR", "CHEZ ROSA", own: own))
    }

    @Test("a shared word is still enough")
    func aSharedWordIsEnough() {
        #expect(
            BankingSync.labelsAgree(
                "PRELEVEMENT DE TELECOM SA", "TELECOM SA REF 9876543210", own: own
            )
        )
    }

    /// Un libellé qui ne dit rien ne peut rien contredire.
    @Test("a label with nothing to say is not weighed")
    func anEmptyLabelIsNotWeighed() {
        #expect(BankingSync.labelsAgree("", "CHEZ ROSA", own: own))
    }
}

// MARK: - Payments held while the ledger was closed

/*
 * Un paiement présenté pendant que la base ne s'ouvrait pas.
 *
 * C'est la fenêtre d'une installation : quelques secondes où l'action Wallet
 * n'a nulle part où écrire, pas même au journal. Elle mettait le paiement à
 * la poubelle ; elle le met désormais de côté.
 */
@Suite("Payments held while closed", .serialized)
struct WalletQueueTests {
    private func ledger() throws -> (LocalStore, defaults: UserDefaults) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-held-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(UUID().uuidString)', 'CCP', 'checking', 'EUR');
        """)
        let defaults = try #require(UserDefaults(suiteName: "florin.tests.\(UUID().uuidString)"))
        return (store, defaults)
    }

    @Test("a payment held while closed enters the ledger at the next launch")
    func heldPaymentIsResumed() throws {
        let (store, defaults) = try ledger()
        let tapped = Date(timeIntervalSince1970: 1_750_000_000)
        WalletQueue.hold(
            amountText: "4,10 €", merchant: "Le Comptoir", card: "MA BANQUE",
            at: tapped, in: defaults
        )

        #expect(WalletQueue.drain(store: store, in: defaults) == 1)

        let row = try #require(
            try store.database.query(
                "SELECT payee, amount, status FROM transactions"
            ).first
        )
        #expect(row.string("payee") == "Le Comptoir")
        #expect(row.double("amount") == -4.10)
        #expect(row.string("status") == "scheduled")
    }

    /// Reprendre laisse sa trace : sans elle, la ligne apparaîtrait dans le
    /// grand livre sans que rien ne dise d'où elle sort.
    @Test("resuming leaves its line in the journal")
    func resumingIsWrittenDown() throws {
        let (store, defaults) = try ledger()
        WalletQueue.hold(amountText: "4,10 €", merchant: "Le Comptoir", card: nil, in: defaults)
        WalletQueue.drain(store: store, in: defaults)

        let attempt = try #require(WalletLog.recent(store: store).first)
        #expect(attempt.outcome == .recorded)
        #expect(attempt.merchant == "Le Comptoir")
    }

    /// La file se vide : un lancement de plus n'ajoute pas le paiement une
    /// seconde fois.
    @Test("a resumed payment is not entered twice")
    func resumingIsNotRepeated() throws {
        let (store, defaults) = try ledger()
        WalletQueue.hold(amountText: "4,10 €", merchant: "Le Comptoir", card: nil, in: defaults)
        WalletQueue.drain(store: store, in: defaults)

        #expect(WalletQueue.drain(store: store, in: defaults) == 0)
        #expect(WalletQueue.pending(in: defaults).isEmpty)
        let count = try #require(
            try store.database.scalar("SELECT COUNT(*) FROM transactions")?.int
        )
        #expect(count == 1)
    }

    /// Un montant illisible ne le devient pas au lancement suivant : sa ligne
    /// dit pourquoi, et la file ne le retient pas pour toujours.
    @Test("an unreadable amount is dropped, with its reason")
    func unreadableAmountIsDropped() throws {
        let (store, defaults) = try ledger()
        WalletQueue.hold(amountText: "", merchant: "Le Comptoir", card: nil, in: defaults)

        #expect(WalletQueue.drain(store: store, in: defaults) == 0)
        let attempt = try #require(WalletLog.recent(store: store).first)
        #expect(attempt.outcome == .failed)
        #expect(WalletQueue.pending(in: defaults).isEmpty)
    }

    /// Deux paiements dans la même fenêtre attendent tous les deux.
    @Test("two payments held in the same window both come back")
    func twoHeldPaymentsBothReturn() throws {
        let (store, defaults) = try ledger()
        WalletQueue.hold(amountText: "1,50 €", merchant: "Le Comptoir", card: nil, in: defaults)
        WalletQueue.hold(amountText: "9,90 €", merchant: "Chez Rosa", card: nil, in: defaults)

        #expect(WalletQueue.drain(store: store, in: defaults) == 2)
    }
}

/*
 * Le filet : ce que l'automatisation a écrit elle-même.
 *
 * L'action de Florin peut cesser d'être appelée sans que rien ne le dise —
 * remplacer l'app détache le lien. Une action native placée devant elle écrit
 * chaque paiement dans un fichier, et Florin le relit à l'ouverture. Ce qui
 * est éprouvé ici, c'est surtout l'inverse du rattrapage : qu'il ne double
 * jamais une opération déjà entrée.
 */
@Suite("The shortcut's own file", .serialized)
struct WalletInboxTests {
    private func ledger() throws -> (store: LocalStore, file: URL) {
        let id = UUID().uuidString
        let store = try LocalStore(
            url: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("florin-inbox-\(id).db")
        )
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(UUID().uuidString)', 'CCP', 'checking', 'EUR');
        """)
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-inbox-\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (store, folder.appendingPathComponent(WalletInbox.fileName))
    }

    private func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: date)
    }

    private let tapped = Date(timeIntervalSince1970: 1_750_000_000)

    @Test("a line the action never recorded enters the ledger")
    func lineIsRecovered() throws {
        let (store, file) = try ledger()
        try "\(stamp(tapped))|4,10 €|MA BANQUE|Le Comptoir\n".write(to: file, atomically: true, encoding: .utf8)

        #expect(WalletInbox.drain(store: store, at: file, now: tapped) == 1)

        let row = try #require(try store.database.query(
            "SELECT payee, amount, status, memo FROM transactions"
        ).first)
        #expect(row.string("payee") == "Le Comptoir")
        #expect(row.double("amount") == -4.10)
        #expect(row.string("status") == "scheduled")
        #expect(row.string("memo") == "Apple Pay · MA BANQUE")
    }

    /// Le cas courant, et le seul qui compte vraiment : l'action a marché, le
    /// fichier dit la même chose, et il ne doit rien ajouter.
    @Test("a payment the action already recorded is not doubled")
    func recordedPaymentIsNotDoubled() throws {
        let (store, file) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "4,10 €", merchant: "Le Comptoir",
            card: "MA BANQUE", accountId: nil, on: tapped
        )
        try "\(stamp(tapped))|4,10 €|MA BANQUE|Le Comptoir\n".write(to: file, atomically: true, encoding: .utf8)

        #expect(WalletInbox.drain(store: store, at: file, now: tapped) == 0)
        #expect(try store.database.scalar("SELECT COUNT(*) FROM transactions")?.int == 1)
    }

    /*
     * Une opération que la banque a confirmée est supprimée, pas effacée.
     *
     * C'est le piège du rattrapage : la ligne du paiement disparaît de
     * l'écran quand la banque prend le relais, et un filet qui ne regarde que
     * les lignes vivantes la réécrirait des jours plus tard, en double de
     * l'opération bancaire.
     */
    @Test("a payment the bank has already settled is not written again")
    func settledPaymentIsNotRewritten() throws {
        let (store, file) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "4,10 €", merchant: "Le Comptoir",
            card: nil, accountId: nil, on: tapped
        )
        try store.database.run("UPDATE transactions SET deleted_at = datetime('now')")
        try "\(stamp(tapped))|4,10 €||Le Comptoir\n".write(to: file, atomically: true, encoding: .utf8)

        #expect(WalletInbox.drain(store: store, at: file, now: tapped) == 0)
    }

    /*
     * Et dans l'autre sens, qui est celui qui a doublé pour de vrai.
     *
     * `recordedPaymentIsNotDoubled` couvre l'ordre attendu : l'action écrit,
     * le fichier se tait. L'ordre s'inverse dès que le rattrapage passe avant
     * que l'action n'ait eu son tour — l'app rouverte pendant que
     * l'automatisation court — et là plus rien ne retenait l'action, qui
     * n'interrogeait pas le grand livre.
     *
     * Le fichier date à la minute et l'action à la seconde : les deux lignes
     * ne portaient donc même pas la même heure, et aucune lecture de l'écran
     * ne pouvait les faire reconnaître comme une seule tape.
     */
    @Test("a payment the file already recovered is not written again by the action")
    func recoveredPaymentIsNotDoubledByTheAction() throws {
        let (store, file) = try ledger()
        // Le fichier porte l'heure à la minute, comme Raccourcis l'écrit.
        let minute = Date(
            timeIntervalSinceReferenceDate:
                (tapped.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60
        )
        try "\(stamp(minute))|4,10 €|MA BANQUE|Le Comptoir\n"
            .write(to: file, atomically: true, encoding: .utf8)
        #expect(WalletInbox.drain(store: store, at: file, now: minute) == 1)

        // L'action de Florin arrive ensuite, à la seconde près.
        try LocalWallet.record(
            store: store, amountText: "4,10 €", merchant: "Le Comptoir",
            card: "MA BANQUE", accountId: nil, on: tapped
        )
        #expect(try store.database.scalar("SELECT COUNT(*) FROM transactions")?.int == 1)
    }

    /// Deux cafés identiques dans la même journée restent deux cafés.
    @Test("the same amount at the same shop an hour later is another payment")
    func twoIdenticalPaymentsAreKept() throws {
        let (store, file) = try ledger()
        try LocalWallet.record(
            store: store, amountText: "1,50 €", merchant: "Le Comptoir",
            card: nil, accountId: nil, on: tapped
        )
        let later = tapped.addingTimeInterval(3600)
        try "\(stamp(later))|1,50 €||Le Comptoir\n".write(to: file, atomically: true, encoding: .utf8)

        #expect(WalletInbox.drain(store: store, at: file, now: later) == 1)
        #expect(try store.database.scalar("SELECT COUNT(*) FROM transactions")?.int == 2)
    }

    /// Vidé après coup : le fichier ne grossit pas et le journal ne
    /// reconstate pas les mêmes lignes à chaque ouverture.
    @Test("the file is emptied once it has been read")
    func fileIsEmptied() throws {
        let (store, file) = try ledger()
        try "\(stamp(tapped))|4,10 €||Le Comptoir\n".write(to: file, atomically: true, encoding: .utf8)
        WalletInbox.drain(store: store, at: file, now: tapped)

        #expect(try Data(contentsOf: file).isEmpty)
        #expect(WalletInbox.drain(store: store, at: file, now: tapped) == 0)
    }

    /// Le marchand est le dernier champ et garde tout ce qui suit : c'est le
    /// seul dont on ne choisit pas le contenu.
    @Test("a merchant carrying the separator survives")
    func merchantKeepsTheSeparator() throws {
        let entries = WalletInbox.parse("\(stamp(tapped))|4,10 €|MA BANQUE|Bar | Tabac")
        #expect(entries.count == 1)
        #expect(entries.first?.merchant == "Bar | Tabac")
    }

    /// Une heure illisible ne fait pas perdre le paiement — elle se dit.
    @Test("an unreadable time still records the payment, and says so")
    func unreadableTimeStillRecords() throws {
        let (store, file) = try ledger()
        try "n'importe quoi|4,10 €||Le Comptoir\n".write(to: file, atomically: true, encoding: .utf8)

        #expect(WalletInbox.drain(store: store, at: file, now: tapped) == 1)
        let attempt = try #require(WalletLog.recent(store: store).first)
        #expect(attempt.outcome == .recorded)
        #expect(attempt.detail?.isEmpty == false)
    }

    /// Le journal raconte les paiements, pas les rattrapages : une tentative
    /// reprise le soir pour un café de midi se lit à midi.
    @Test("the journal keeps the hour of the payment, not of the recovery")
    func journalKeepsThePaymentHour() throws {
        let (store, file) = try ledger()
        try "\(stamp(tapped))|4,10 €||Le Comptoir\n".write(to: file, atomically: true, encoding: .utf8)
        WalletInbox.drain(store: store, at: file, now: tapped.addingTimeInterval(36_000))

        let attempt = try #require(WalletLog.recent(store: store).first)
        let started = try #require(attempt.startedAt)
        #expect(abs(started.timeIntervalSince(tapped)) < 1)
    }

    /// Une ligne incomplète est ignorée, sans emporter les autres.
    @Test("a malformed line is skipped and the rest goes through")
    func malformedLineIsSkipped() throws {
        let entries = WalletInbox.parse(
            "\(stamp(tapped))|4,10 €\n\n\(stamp(tapped))|9,90 €|MA BANQUE|Chez Rosa\n"
        )
        #expect(entries.count == 1)
        #expect(entries.first?.merchant == "Chez Rosa")
    }

    /// Les formats de date que Raccourcis peut produire sans qu'on l'y force.
    @Test("the dates Shortcuts writes are all read")
    func datesAreRead() throws {
        #expect(WalletInbox.date(from: "2026-09-28 14:23:05") != nil)
        #expect(WalletInbox.date(from: "2026-09-28T14:23:05+02:00") != nil)
        #expect(WalletInbox.date(from: "28/09/2026, 14:23") != nil)
        #expect(WalletInbox.date(from: "28/09/2026 14:23:05") != nil)
        #expect(WalletInbox.date(from: "28/09/2026 à 14:23") != nil)
        #expect(WalletInbox.date(from: "28/09/2026 à 14:23:05") != nil)
        #expect(WalletInbox.date(from: "") == nil)
    }

    /// Le fichier est créé vide pour que Raccourcis puisse le choisir : son
    /// champ de chemin ne se tape pas, il se sélectionne.
    @Test("the file is created empty so Shortcuts can point at it")
    func fileIsCreatedForThePicker() throws {
        let (_, file) = try ledger()
        WalletInbox.ensureExists(at: file)
        #expect(FileManager.default.fileExists(atPath: file.path))

        try "\(stamp(tapped))|4,10 €||Le Comptoir\n".write(to: file, atomically: true, encoding: .utf8)
        WalletInbox.ensureExists(at: file)
        #expect(try Data(contentsOf: file).isEmpty == false)
    }

    /// Rien à lire ne coûte rien et n'écrit rien : c'est le cas de presque
    /// toutes les ouvertures.
    @Test("no file, nothing done")
    func noFileNoWork() throws {
        let (store, file) = try ledger()
        #expect(WalletInbox.drain(store: store, at: file, now: tapped) == 0)
        #expect(try store.database.scalar("SELECT COUNT(*) FROM transactions")?.int == 0)
    }
}

/*
 * « 3 fois sans frais », et les autres.
 *
 * Le partage doit tomber juste au centime, les échéances doivent entrer comme
 * des opérations à venir pour que le rapprochement les éteigne, et surtout le
 * coût annoncé doit être ramené à l'année — 2,2 % de frais en trois fois, ce
 * n'est pas un crédit à 2,2 %.
 */
@Suite("Paying in instalments", .serialized)
struct InstalmentTests {
    private func ledger() throws -> (store: LocalStore, account: String) {
        let store = try LocalStore(
            url: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("florin-split-\(UUID().uuidString).db")
        )
        let account = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        """)
        return (store, account)
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        return calendar
    }

    /*
     * Oublier un échéancier n'oublie pas l'argent déjà sorti.
     *
     * Les deux moitiés d'un plan n'ont pas le même statut : ce qui est encore
     * annoncé n'a jamais eu lieu, ce que la banque a prélevé a eu lieu. La
     * suppression ne doit emporter que la première.
     */
    @Test("supprimer l'échéancier jette les échéances à venir, pas les prélevées")
    func forgettingKeepsWhatWasCharged() throws {
        let (store, account) = try ledger()
        try LocalInstalments.record(
            store: store, accountId: account, payee: "Boutique", memo: nil,
            categoryId: nil, from: Date(), instalments: [25, 25, 25, 25],
            purchase: 100, calendar: calendar
        )
        let plan = try #require(try LocalInstalments.schedules(store.database).first)

        // La banque en prélève une : elle devient une dépense pour de bon.
        let charged = try #require(plan.due.first?.id)
        try store.database.run(
            "UPDATE transactions SET status = 'cleared', is_pending = 0 WHERE id = ?",
            [.text(charged)]
        )

        #expect(try LocalInstalments.forget(store: store, planId: plan.id) == 3)
        #expect(try LocalInstalments.schedules(store.database).isEmpty, "le plan a disparu")

        let alive = try store.database.query(
            "SELECT id, instalment_plan_id FROM transactions WHERE deleted_at IS NULL"
        )
        #expect(alive.count == 1, "seule la ligne prélevée survit")
        #expect(alive.first?.string("id") == charged)
        #expect(alive.first?.string("instalment_plan_id") == nil, "détachée, pas effacée")
    }

    @Test("the split is exact to the cent")
    func splitIsExact() {
        #expect(LocalInstalments.split(100, over: 3) == [33.34, 33.33, 33.33])
        #expect(LocalInstalments.split(300, over: 3) == [100, 100, 100])
        #expect(LocalInstalments.split(99.99, over: 4).reduce(0, +) == 99.99)
        #expect(LocalInstalments.split(40, over: 1) == [40])
    }

    /*
     * Un multiple ne s'annonce que lorsque c'en est un.
     *
     * Le récapitulatif affichait « 3 × 33,34 € » en face de « 100,00 € », et
     * trois fois 33,34 font 100,02 : il multipliait la première échéance,
     * celle-là même qui porte les centimes de l'arrondi.
     */
    @Test("the recap groups equal instalments and names the odd one")
    func describesTheRealShape() {
        let plain = { (v: Double) in String(format: "%.2f", v) }
        #expect(LocalInstalments.describe(LocalInstalments.split(99, over: 3), money: plain)
            == "3 × 33.00")
        #expect(LocalInstalments.describe(LocalInstalments.split(100, over: 3), money: plain)
            == "33.34 + 2 × 33.33")
        #expect(LocalInstalments.describe([33.33, 33.33, 33.34], money: plain)
            == "2 × 33.33 + 33.34")
        #expect(LocalInstalments.describe([], money: plain) == "")
    }

    /*
     * La mensualité annoncée fait foi, et la dernière échéance encaisse le
     * centime qui ne tombe pas juste — mais pas un euro : au-delà d'un centime
     * par échéance, l'écart est le coût de l'offre et doit rester visible.
     */
    @Test("a quoted instalment stands, and only rounding lands on the last")
    func quotedInstalmentsAbsorbOnlyRounding() {
        #expect(LocalInstalments.quoted(33.34, count: 3, total: 100)
            == [33.34, 33.34, 33.32])
        #expect(LocalInstalments.quoted(33.33, count: 3, total: 100)
            == [33.33, 33.33, 33.34])
        // Deux euros de frais sur trois échéances : pas un arrondi.
        #expect(LocalInstalments.quoted(34, count: 3, total: 100) == [34, 34, 34])
        #expect(LocalInstalments.quoted(20, count: 5, total: 100) == [20, 20, 20, 20, 20])
    }

    /// Les centimes se voient sur l'échéance qu'on paie au comptoir, la seule
    /// qu'on puisse confronter au ticket.
    @Test("the odd cents fall on the instalment paid at the till")
    func oddCentsComeFirst() {
        let parts = LocalInstalments.split(100, over: 3)
        #expect(parts.first == 33.34)
        #expect(parts.dropFirst().allSatisfy { $0 == 33.33 })
    }

    @Test("without fees the rate is nothing, not nothing-to-say")
    func freeCreditIsZero() {
        #expect(LocalInstalments.annualRate(purchase: 300, instalments: [100, 100, 100]) == 0)
    }

    /*
     * Le chiffre que l'offre ne montre pas.
     *
     * 2 % de frais sur trois fois, c'est un tiers remboursé tout de suite et
     * deux tiers prêtés un mois et deux mois. Ramené à l'année, on est très
     * au-delà de vingt pour cent — l'ordre de grandeur d'un découvert, pas
     * celui d'un prêt.
     */
    @Test("two percent of fees over three months is a quarter a year")
    func feesAreWorseThanTheySound() throws {
        let rate = try #require(
            LocalInstalments.annualRate(purchase: 300, instalments: [102, 102, 102])
        )
        #expect(rate > 0.20 && rate < 0.35)
    }

    /// Plus l'échéancier est long, moins les mêmes frais coûtent par an : on
    /// emprunte plus longtemps pour le même prix.
    @Test("the same fees spread further cost less per year")
    func longerIsCheaperPerYear() throws {
        let short = try #require(
            LocalInstalments.annualRate(purchase: 300, instalments: [102, 102, 102])
        )
        let long = try #require(
            LocalInstalments.annualRate(purchase: 300, instalments: LocalInstalments.split(306, over: 10))
        )
        #expect(long < short)
    }

    @Test("a single payment has no rate to speak of")
    func oneInstalmentHasNoRate() {
        #expect(LocalInstalments.annualRate(purchase: 300, instalments: [300]) == nil)
        #expect(LocalInstalments.annualRate(purchase: 0, instalments: [10, 10]) == nil)
    }

    @Test("the fees are what is handed back on top of the purchase")
    func feesAreTheExtra() {
        #expect(LocalInstalments.fees(purchase: 300, instalments: [102, 102, 102]) == 6)
        #expect(LocalInstalments.fees(purchase: 300, instalments: [100, 100, 100]) == 0)
    }

    /// Un 31 janvier ne déborde pas sur le 3 mars.
    @Test("a month later than the 31st is the end of the month")
    func monthEndDoesNotOverflow() throws {
        var parts = DateComponents()
        parts.year = 2027; parts.month = 1; parts.day = 31; parts.hour = 12
        let january = try #require(calendar.date(from: parts))
        let days = LocalInstalments.dates(from: january, count: 3, calendar: calendar)
        #expect(calendar.component(.month, from: days[1]) == 2)
        #expect(calendar.component(.day, from: days[1]) == 28)
        #expect(calendar.component(.month, from: days[2]) == 3)
        #expect(calendar.component(.day, from: days[2]) == 31)
    }

    @Test("each instalment enters as an upcoming payment, a month apart")
    func instalmentsEnterTheLedger() throws {
        let (store, account) = try ledger()
        var parts = DateComponents()
        parts.year = 2027; parts.month = 3; parts.day = 10; parts.hour = 12
        let day = try #require(calendar.date(from: parts))

        let written = try LocalInstalments.record(
            store: store, accountId: account, payee: "Le Comptoir", memo: nil,
            categoryId: nil, from: day, instalments: LocalInstalments.split(300, over: 3),
            calendar: calendar
        )
        #expect(written == 3)

        let rows = try store.database.query(
            "SELECT occurred_at, amount, status, memo FROM transactions ORDER BY occurred_at"
        )
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { $0.string("status") == "scheduled" })
        #expect(rows.allSatisfy { $0.double("amount") == -100 })
        #expect(rows.map { String(($0.string("occurred_at") ?? "").prefix(10)) }
                == ["2027-03-10", "2027-04-10", "2027-05-10"])
        #expect(rows.first?.string("memo")?.isEmpty == false)
    }

    /*
     * Les échéances d'un même achat se reconnaissent entre elles.
     *
     * Rien ne les distinguait d'une opération à venir ordinaire, sinon un
     * mémo traduit — « En 3 fois (1/3) » — qu'un écran n'a pas à relire pour
     * savoir ce qu'il affiche. Un identifiant commun aux N lignes suffit, et
     * reste vide partout ailleurs : ce qui était déjà écrit ne bouge pas.
     */
    /*
     * Un échéancier écrit avant que la colonne n'existe reste un échéancier.
     *
     * Ses lignes n'ont que leur mémo pour le dire, et un mémo est traduit.
     * Ce qui les trahit, c'est la manière dont elles sont nées : une seule
     * boucle, donc une seule seconde d'enregistrement, un seul compte, une
     * seule enseigne — et des dates différentes. Une automatisation Wallet
     * n'écrit jamais cela, et une opération isolée non plus.
     */
    @Test("an instalment plan older than the column is adopted on the next launch")
    func olderPlansAreAdopted() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-legacy-\(UUID().uuidString).db")
        let account = UUID().uuidString
        do {
            let store = try LocalStore(url: url)
            try store.database.exec("""
            INSERT INTO accounts (id, name, kind, currency)
              VALUES ('\(account)', 'CCP', 'checking', 'EUR');
            """)
            // Trois échéances d'un même achat, écrites d'un bloc, sans plan.
            for (index, day) in ["2027-03-10", "2027-04-10", "2027-05-10"].enumerated() {
                try store.database.run(
                    """
                    INSERT INTO transactions (id, account_id, occurred_at, recorded_at, amount,
                        payee, normalized_payee, memo, source, status, is_pending)
                    VALUES (?, ?, ?, '2027-03-10 09:00:00', -10, 'Le Comptoir', 'le comptoir',
                        ?, 'ios_shortcut', 'scheduled', 1)
                    """,
                    [.text(UUID().uuidString), .text(account), .text("\(day)T12:00:00Z"),
                     .text("En 3 fois (\(index + 1)/3)")]
                )
            }
            // Un achat isolé, même enseigne, même seconde : une seule date,
            // donc rien à regrouper.
            try store.database.run(
                """
                INSERT INTO transactions (id, account_id, occurred_at, recorded_at, amount,
                    payee, normalized_payee, source, status, is_pending)
                VALUES (?, ?, '2027-03-10T12:00:00Z', '2027-06-01 08:00:00', -4,
                    'Le Comptoir', 'le comptoir', 'ios_shortcut', 'scheduled', 1)
                """,
                [.text(UUID().uuidString), .text(account)]
            )
        }

        // Relancer l'app, c'est rouvrir la base.
        let store = try LocalStore(url: url)
        let plans = try store.database.query(
            """
            SELECT instalment_plan_id AS plan, count(*) AS n FROM transactions
             WHERE instalment_plan_id IS NOT NULL GROUP BY plan
            """
        )
        #expect(plans.count == 1)
        #expect(plans.first?.int("n") == 3)
        #expect(try store.database.scalar(
            "SELECT count(*) FROM transactions WHERE instalment_plan_id IS NULL"
        )?.int == 1)

        // Rouvrir encore ne scinde rien : la clé du groupe est la même.
        let again = try LocalStore(url: url)
        #expect(try again.database.query(
            """
            SELECT instalment_plan_id AS plan FROM transactions
             WHERE instalment_plan_id IS NOT NULL GROUP BY plan
            """
        ).count == 1)
    }

    /// Deux courses de 1,50 € le même jour sont deux courses : la date dite
    /// d'une saisie est midi, une constante, et un filet posé dessus refusait
    /// la seconde quelle que soit l'heure. La tape de Wallet, elle, porte sa
    /// seconde et garde son filet.
    @Test("two identical entries the same day both survive, one tap stays one tap")
    func twoIdenticalEntriesSameDay() throws {
        let (store, account) = try ledger()
        for _ in 0..<2 {
            try LocalWallet.recordUpcoming(store: store, NewTransaction(
                accountId: account, amount: -1.5, payee: "Atac",
                occurredAt: "2027-03-10T12:00:00Z", memo: nil, categoryId: nil,
                upcoming: true
            ))
        }
        #expect(try store.database.scalar(
            "SELECT count(*) FROM transactions WHERE normalized_payee = 'atac'"
        )?.int == 2)

        var parts = DateComponents()
        parts.year = 2027; parts.month = 3; parts.day = 11; parts.hour = 9
        let tap = try #require(calendar.date(from: parts))
        for _ in 0..<2 {
            _ = try LocalWallet.record(
                store: store, amountText: "4,20", merchant: "Le Comptoir",
                card: nil, accountId: account, on: tap
            )
        }
        #expect(try store.database.scalar(
            "SELECT count(*) FROM transactions WHERE normalized_payee = 'le comptoir'"
        )?.int == 1)
    }

    @Test("the instalments of one purchase share a plan, and nothing else has one")
    func instalmentsShareAPlan() throws {
        let (store, account) = try ledger()
        var parts = DateComponents()
        parts.year = 2027; parts.month = 3; parts.day = 10; parts.hour = 12
        let day = try #require(calendar.date(from: parts))

        for _ in 0..<2 {
            _ = try LocalInstalments.record(
                store: store, accountId: account, payee: "Le Comptoir", memo: nil,
                categoryId: nil, from: day, instalments: LocalInstalments.split(300, over: 3),
                calendar: calendar
            )
        }
        let plans = try store.database.query(
            "SELECT instalment_plan_id AS plan, count(*) AS n FROM transactions GROUP BY plan"
        )
        #expect(plans.count == 2)
        #expect(plans.allSatisfy { $0.int("n") == 3 })
        #expect(plans.allSatisfy { ($0.string("plan") ?? "").isEmpty == false })

        // Une opération à venir ordinaire n'appartient à aucun échéancier.
        try LocalWallet.recordUpcoming(store: store, NewTransaction(
            accountId: account, amount: -9, payee: "Le Comptoir",
            occurredAt: "2027-03-10T12:00:00Z", memo: nil, categoryId: nil, upcoming: true
        ))
        #expect(try store.database.scalar(
            "SELECT count(*) FROM transactions WHERE instalment_plan_id IS NULL"
        )?.int == 1)
    }

    /// La source est celle des opérations à venir, sans quoi le rapprochement
    /// ne les verrait pas et les échéances resteraient prévues pour toujours.
    @Test("the bank's own debit retires an instalment")
    func theBankSettlesAnInstalment() throws {
        let (store, account) = try ledger()
        var parts = DateComponents()
        parts.year = 2027; parts.month = 3; parts.day = 10; parts.hour = 12
        let day = try #require(calendar.date(from: parts))
        try LocalInstalments.record(
            store: store, accountId: account, payee: "Le Comptoir", memo: nil,
            categoryId: nil, from: day, instalments: [100, 100, 100], calendar: calendar
        )
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review)
            VALUES (?, ?, '2027-03-12T10:00:00Z', -100, 'EUR', 'ACHAT CB LE COMPTOIR',
                    'achat cb le comptoir', 'enable_banking', 'cleared', 0)
            """,
            [.text(UUID().uuidString), .text(account)]
        )

        #expect(try LocalWallet.settle(store: store) == 1)
        let left = try #require(try store.database.scalar(
            "SELECT COUNT(*) FROM transactions WHERE status = 'scheduled' AND deleted_at IS NULL"
        )?.int)
        #expect(left == 2)
    }

    /*
     * Un échéancier maigrissait à chaque prélèvement.
     *
     * `settle` retire l'échéance annoncée et garde la ligne de la banque, mais
     * l'identifiant d'échéancier restait sur la ligne retirée : un paiement en
     * trois fois devenait un plan de deux échéances, puis d'une, et « 1 sur 3
     * payée » était inécrivable puisque la payée n'en faisait plus partie.
     */
    @Test("un échéancier survit au prélèvement de ses échéances")
    func aPlanOutlivesItsSettlements() throws {
        let (store, account) = try ledger()
        var parts = DateComponents()
        parts.year = 2027; parts.month = 3; parts.day = 10; parts.hour = 12
        let day = try #require(calendar.date(from: parts))
        try LocalInstalments.record(
            store: store, accountId: account, payee: "Le Comptoir", memo: nil,
            categoryId: nil, from: day, instalments: [100, 100, 100],
            purchase: 300, calendar: calendar
        )
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review)
            VALUES (?, ?, '2027-03-12T10:00:00Z', -100, 'EUR', 'ACHAT CB LE COMPTOIR',
                    'achat cb le comptoir', 'enable_banking', 'cleared', 0)
            """,
            [.text(UUID().uuidString), .text(account)]
        )
        #expect(try LocalWallet.settle(store: store) == 1)

        let plan = try #require(try LocalInstalments.schedules(store.database).first)
        #expect(try LocalInstalments.schedules(store.database).count == 1)
        // Trois échéances, et toujours trois : une payée, deux à venir.
        #expect(plan.count == 3)
        #expect(plan.paidCount == 1)
        #expect(plan.paid == 100)
        #expect(plan.remaining == 200)
        #expect(plan.total == 300)
        #expect(plan.isFree)
        #expect(plan.next?.date.hasPrefix("2027-04-10") == true)
        #expect(!plan.isOver)
    }

    /// Celles qui ont été éteintes avant que `settle` ne transporte le plan :
    /// la ligne retirée pointe encore vers celle qui l'a remplacée, et c'est
    /// assez pour les rattacher au lancement suivant.
    @Test("les échéances déjà prélevées rejoignent leur échéancier")
    func settledInstalmentsRejoinTheirPlan() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-carry-\(UUID().uuidString).db")
        let account = UUID().uuidString
        let plan = UUID().uuidString
        let bankRow = UUID().uuidString
        do {
            let store = try LocalStore(url: url)
            try store.database.exec("""
            INSERT INTO accounts (id, name, kind, currency)
              VALUES ('\(account)', 'CCP', 'checking', 'EUR');
            """)
            // La ligne de la banque, sans échéancier, comme `settle` la laissait.
            try store.database.run(
                """
                INSERT INTO transactions
                    (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                     source, status)
                VALUES (?, ?, '2027-03-12T10:00:00Z', -100, 'EUR', 'ACHAT CB LE COMPTOIR',
                        'achat cb le comptoir', 'enable_banking', 'cleared')
                """,
                [.text(bankRow), .text(account)]
            )
            // L'échéance retirée, qui porte encore le plan et le lien.
            try store.database.run(
                """
                INSERT INTO transactions
                    (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                     source, status, is_pending, instalment_plan_id,
                     deleted_at, merge_suggested_tx_id)
                VALUES (?, ?, '2027-03-10T12:00:00Z', -100, 'EUR', 'Le Comptoir', 'le comptoir',
                        'ios_shortcut', 'scheduled', 1, ?, '2027-03-13 09:00:00', ?)
                """,
                [.text(UUID().uuidString), .text(account), .text(plan), .text(bankRow)]
            )
            // Et l'échéance encore à venir.
            try store.database.run(
                """
                INSERT INTO transactions
                    (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                     source, status, is_pending, instalment_plan_id)
                VALUES (?, ?, '2027-04-10T12:00:00Z', -100, 'EUR', 'Le Comptoir', 'le comptoir',
                        'ios_shortcut', 'scheduled', 1, ?)
                """,
                [.text(UUID().uuidString), .text(account), .text(plan)]
            )
        }

        // Relancer l'app, c'est rouvrir la base.
        let store = try LocalStore(url: url)
        #expect(try store.database.scalar(
            "SELECT instalment_plan_id FROM transactions WHERE id = ?", [.text(bankRow)]
        )?.string == plan)

        let schedule = try #require(try LocalInstalments.schedules(store.database).first)
        #expect(schedule.count == 2)
        #expect(schedule.paidCount == 1)
        #expect(schedule.remaining == 100)
        // Et le prix de reprise est ce que l'échéancier prélève : sans frais.
        #expect(schedule.purchase == 200)
        #expect(schedule.isFree)
    }

    @Test("les frais sont ce que l'échéancier prélève au-delà du prix")
    func feesAreWhatThePlanChargesOverThePrice() throws {
        let (store, account) = try ledger()
        var parts = DateComponents()
        parts.year = 2027; parts.month = 3; parts.day = 10; parts.hour = 12
        let day = try #require(calendar.date(from: parts))
        try LocalInstalments.record(
            store: store, accountId: account, payee: "Le Comptoir", memo: nil,
            categoryId: nil, from: day, instalments: [102, 102, 102],
            purchase: 300, calendar: calendar
        )
        let plan = try #require(try LocalInstalments.schedules(store.database).first)
        #expect(plan.purchase == 300)
        #expect(plan.total == 306)
        #expect(plan.fees == 6)
        #expect(!plan.isFree)
        // 6 € sur 300 prêtés deux mois : bien au-delà de 2 %.
        #expect((plan.annualRate ?? 0) > 0.2)

        // Sans prix annoncé, l'échéancier vaut ce qu'il prélève.
        try LocalInstalments.record(
            store: store, accountId: account, payee: "Chez Rosa", memo: nil,
            categoryId: nil, from: day, instalments: [50, 50], calendar: calendar
        )
        let free = try #require(
            try LocalInstalments.schedules(store.database).first { $0.payee == "Chez Rosa" }
        )
        #expect(free.purchase == 100)
        #expect(free.fees == 0)
        #expect(free.isFree)
    }

    /// L'écran pose une question — « qu'est-ce qui tombe ensuite ? » — et
    /// l'ordre y répond. Un échéancier soldé n'attend plus rien et passe en
    /// dernier.
    @Test("le plus pressé d'abord, les soldés à la fin")
    func plansAreOrderedByTheirNextInstalment() throws {
        let (store, account) = try ledger()
        func day(_ month: Int) throws -> Date {
            var parts = DateComponents()
            parts.year = 2027; parts.month = month; parts.day = 10; parts.hour = 12
            return try #require(calendar.date(from: parts))
        }
        try LocalInstalments.record(
            store: store, accountId: account, payee: "Juin", memo: nil, categoryId: nil,
            from: try day(6), instalments: [20, 20], calendar: calendar
        )
        try LocalInstalments.record(
            store: store, accountId: account, payee: "Avril", memo: nil, categoryId: nil,
            from: try day(4), instalments: [20, 20], calendar: calendar
        )
        // Un échéancier dont tout est prélevé : plus rien à annoncer.
        let over = UUID().uuidString
        for date in ["2027-01-10", "2027-02-10"] {
            try store.database.run(
                """
                INSERT INTO transactions
                    (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                     source, status, instalment_plan_id)
                VALUES (?, ?, ?, -20, 'EUR', 'Soldé', 'solde',
                        'enable_banking', 'cleared', ?)
                """,
                [.text(UUID().uuidString), .text(account), .text(date + "T12:00:00Z"),
                 .text(over)]
            )
        }

        let plans = try LocalInstalments.schedules(store.database)
        #expect(plans.map(\.payee) == ["Avril", "Juin", "Soldé"])
        #expect(plans.last?.isOver == true)
        #expect(plans.last?.remaining == 0)
        #expect(plans.last?.paidCount == 2)
    }

    /*
     * Une date qui arrive n'est pas un prélèvement.
     *
     * Le partage payé / à venir reposait sur `isUpcoming`, qui est une
     * question de date : le 4 octobre à 00:00, la mensualité du 4 se
     * comptait comme payée et le reste à payer fondait de son montant,
     * sans qu'un centime ait bougé. La banque prélève quand elle veut,
     * parfois des jours plus tard — seule son écriture solde une échéance.
     */
    @Test("une échéance en retard de prélèvement reste à payer")
    func anOverdueInstalmentIsStillOwed() throws {
        let (store, account) = try ledger()
        var parts = DateComponents()
        parts.year = 2020; parts.month = 1; parts.day = 10; parts.hour = 12
        let longPast = try #require(calendar.date(from: parts))
        try LocalInstalments.record(
            store: store, accountId: account, payee: "Le Comptoir", memo: nil,
            categoryId: nil, from: longPast, instalments: [50, 50],
            purchase: 100, calendar: calendar
        )

        let plan = try #require(try LocalInstalments.schedules(store.database).first)
        // Deux échéances datées de 2020, aucune prélevée : tout reste dû.
        #expect(plan.paidCount == 0)
        #expect(plan.paid == 0)
        #expect(plan.remaining == 100)
        #expect(!plan.isOver)
        #expect(plan.next?.date.hasPrefix("2020-01-10") == true)
    }
}

// MARK: - Spending nobody has filed

/*
 * Une journée affichée à zéro sous la liste de ses propres dépenses.
 *
 * Le total du jour joignait la table des catégories, ce qui écartait
 * silencieusement tout ce qui n'en avait pas — et une dépense non classée
 * reste de l'argent parti.
 */
@Suite("Unfiled spending")
struct UnfiledSpendingTests {
    private func ledger() throws -> (LocalStore, account: String, category: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-unfiled-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString, group = UUID().uuidString, category = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        INSERT INTO category_groups (id, name, kind) VALUES ('\(group)', 'Courses', 'expense');
        INSERT INTO categories (id, group_id, name) VALUES ('\(category)', '\(group)', 'Alimentation');
        """)
        return (store, account, category)
    }

    private func row(
        _ store: LocalStore, _ account: String, _ amount: Double, category: String?,
        pending: Bool = false, day: String = "2026-09-25"
    ) throws {
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, is_pending, needs_review, category_id)
            VALUES (?, ?, ?, ?, 'EUR', 'Le Comptoir', 'le comptoir',
                    'enable_banking', ?, ?, 0, ?)
            """,
            [.text(UUID().uuidString), .text(account), .text("\(day)T12:00:00Z"), .real(amount),
             .text(pending ? "scheduled" : "cleared"), .integer(pending ? 1 : 0),
             category.map { SQLiteValue.text($0) } ?? .null]
        )
    }

    /// La note sous le total promet que les entrées ne comptent pas : une
    /// journée dont la seule ligne est un remboursement rangé dans une
    /// catégorie de dépense annonçait pourtant son montant comme dépensé.
    @Test("une journée sans dépense n'en annonce aucune")
    func refundOnlyDaySpendsNothing() throws {
        let (store, account, category) = try ledger()
        try row(store, account, 7.40, category: category, pending: true)

        let day = try LocalDay.detail(store: store, day: "2026-09-25")
        #expect(day.spent == 0)
        #expect(day.categories.isEmpty)
        #expect(day.transactions.count == 1)
    }

    @Test("money that left without a category is still money that left")
    func unfiledSpendingCounts() throws {
        let (store, account, _) = try ledger()
        try row(store, account, -91, category: nil)

        let day = try LocalDay.detail(store: store, day: "2026-09-25")
        #expect(day.spent == 91)
    }

    @Test("it shows as its own slice, unnamed")
    func unfiledHasItsOwnSlice() throws {
        let (store, account, category) = try ledger()
        try row(store, account, -91, category: nil)
        try row(store, account, -9, category: category)

        let day = try LocalDay.detail(store: store, day: "2026-09-25")
        #expect(day.spent == 100)
        let unfiled = try #require(day.categories.first { $0.id == LocalAnalysis.uncategorized })
        #expect(unfiled.amount == 91)
        #expect(unfiled.name.isEmpty)
        #expect(day.categories.reduce(0) { $0 + $1.amount } == day.spent)
    }

    /// Un mouvement rentrant sans catégorie n'est pas une dépense : rien ne
    /// dit ce qu'il est, et le compter effacerait des dépenses réelles.
    @Test("an unfiled credit is not spending")
    func unfiledCreditIsNotSpending() throws {
        let (store, account, _) = try ledger()
        try row(store, account, -91, category: nil)
        try row(store, account, 500, category: nil)

        let day = try LocalDay.detail(store: store, day: "2026-09-25")
        #expect(day.spent == 91)
    }

    /// Une carte présentée est de l'argent parti, que la banque l'ait
    /// comptabilisée ou non : l'attendre un à trois jours affichait zéro sur
    /// la semaine en cours, la seule qu'on regarde.
    @Test("a payment the bank has not booked yet still counts")
    func pendingCountsToo() throws {
        let (store, account, category) = try ledger()
        try row(store, account, -1.50, category: nil, pending: true)
        try row(store, account, -9.90, category: category, pending: true)

        let day = try LocalDay.detail(store: store, day: "2026-09-25")
        #expect(day.spent == 11.40)
    }

    /// Un virement entre ses propres comptes n'est toujours pas une dépense.
    @Test("a transfer is still not spending")
    func transferIsStillNotSpending() throws {
        let (store, account, category) = try ledger()
        try row(store, account, -9, category: category)
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, is_pending, needs_review, category_id, transfer_pair_id)
            VALUES (?, ?, '2026-09-25T12:00:00Z', -300, 'EUR', 'Virement', 'virement',
                    'enable_banking', 'cleared', 0, 0, ?, 'pair-1')
            """,
            [.text(UUID().uuidString), .text(account), .text(category)]
        )

        let day = try LocalDay.detail(store: store, day: "2026-09-25")
        #expect(day.spent == 9)
    }
}

// MARK: - Retour à l'accueil

@MainActor
@Suite("Back to top")
struct BackToTopTests {
    private func scroller(
        frame: CGRect, content: CGSize, in parent: UIView
    ) -> UIScrollView {
        let view = UIScrollView(frame: frame)
        view.contentSize = content
        parent.addSubview(view)
        return view
    }

    private var window: UIWindow {
        UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
    }

    @Test("La liste qu'on a sous les yeux, pas celle de l'onglet d'à côté")
    func picksTheVisibleList() {
        let window = window
        // L'onglet voisin reste monté, posé hors de la fenêtre.
        _ = scroller(
            frame: CGRect(x: 400, y: 0, width: 400, height: 800),
            content: CGSize(width: 400, height: 4000), in: window
        )
        let shown = scroller(
            frame: CGRect(x: 0, y: 0, width: 400, height: 800),
            content: CGSize(width: 400, height: 4000), in: window
        )
        #expect(BackToTop.content(of: window) === shown)
    }

    @Test("Un graphique qui défile de côté n'est pas le contenu")
    func ignoresHorizontalStrips() {
        let window = window
        _ = scroller(
            frame: CGRect(x: 0, y: 100, width: 400, height: 200),
            content: CGSize(width: 2000, height: 200), in: window
        )
        #expect(BackToTop.content(of: window) == nil)
    }

    @Test("Une liste cachée ne compte pas")
    func ignoresHidden() {
        let window = window
        let hidden = scroller(
            frame: CGRect(x: 0, y: 0, width: 400, height: 800),
            content: CGSize(width: 400, height: 4000), in: window
        )
        hidden.isHidden = true
        #expect(BackToTop.content(of: window) == nil)
    }

    @Test("Entre deux listes visibles, la plus grande est le contenu")
    func prefersTheLargest() {
        let window = window
        _ = scroller(
            frame: CGRect(x: 0, y: 0, width: 400, height: 200),
            content: CGSize(width: 400, height: 900), in: window
        )
        let main = scroller(
            frame: CGRect(x: 0, y: 200, width: 400, height: 600),
            content: CGSize(width: 400, height: 4000), in: window
        )
        #expect(BackToTop.content(of: window) === main)
    }

    @Test("Un appui compte, deux appuis comptent deux fois")
    func tapsAreCounted() {
        let chrome = ChromeState()
        #expect(chrome.homeTaps == 0)
        chrome.goHome()
        chrome.goHome()
        #expect(chrome.homeTaps == 2)
    }
}


@MainActor
@Suite("Tab bar")
struct TabBarTests {
    /*
     * `updateUIView` repasse à chaque disposition, et UIKit reconstruit les
     * sous-vues du contrôle quand il change de taille : poser l'observateur
     * doit pouvoir être redemandé sans en empiler un deuxième, sinon un seul
     * appui compterait double.
     */
    @Test("Poser l'observateur deux fois n'en met qu'un")
    func watcherIsPostedOnce() {
        let control = ReselectableSegmentedControl(items: ["a", "b", "c"])
        /*
         * On compte LES NÔTRES, pas tous.
         *
         * Un `UISegmentedControl` arrive avec les reconnaisseurs d'UIKit déjà
         * posés : compter la liste entière, c'était compter les siens, et
         * prendre `.first` c'était interroger le sien. L'épreuve échouait sur
         * un code juste, et elle aurait laissé passer un vrai doublon.
         */
        control.watchTouches()
        control.watchTouches()
        control.watchTouches()
        let ours = control.gestureRecognizers?.filter { $0 is TouchWatcher } ?? []
        #expect(ours.count == 1)
    }

    @Test("L'observateur ne vole pas la touche au contrôle")
    func watcherDoesNotStealTouches() {
        let control = ReselectableSegmentedControl(items: ["a", "b"])
        control.watchTouches()
        let watcher = control.gestureRecognizers?.first { $0 is TouchWatcher }
        // Un reconnaisseur qui annule la touche dans la vue empêcherait la
        // sélection elle-même : c'est ce qui avait cassé la barre autrefois.
        #expect(watcher?.cancelsTouchesInView == false)
        #expect(watcher?.delaysTouchesBegan == false)
        #expect(watcher?.delaysTouchesEnded == false)
    }
}

/*
 * Reprendre le nom qu'on a déjà donné à côté.
 *
 * Deux libellés ne se réunissent que sous un nom identique au caractère près,
 * et le retaper de mémoire est l'endroit exact où l'on fabrique un doublon.
 */
@Suite("Les noms donnés aux libellés voisins")
struct NeighbourNameTests {
    private let table = [
        "one*boutique c": "Boutique",
        "boutique paris": "Boutique",
        "sarl le comptoir": "Chez Marco",
        "pressing du coin": "Pressing",
    ]

    @Test("a name given to a label sharing a word is offered, once")
    func sharedWordOffersTheName() {
        // Deux libellés portent ce nom : il n'est proposé qu'une fois.
        #expect(MerchantNames.neighbours(of: "achat boutique centre", in: table) == ["Boutique"])
    }

    /// Le nom déjà en place n'est pas une proposition : il est dans le champ.
    @Test("the name already given is not offered back")
    func theCurrentNameIsNotOffered() {
        #expect(MerchantNames.neighbours(of: "boutique paris", in: table).isEmpty)
    }

    /// Un mot court rapprocherait la moitié du relevé : « coin » relie, « du » non.
    @Test("only words long enough to mean something link two labels")
    func shortWordsDoNotLink() {
        #expect(MerchantNames.neighbours(of: "nettoyage du coin", in: table) == ["Pressing"])
        #expect(MerchantNames.neighbours(of: "du", in: table).isEmpty)
    }
}

/*
 * Un remboursement annoncé depuis la dépense elle-même.
 *
 * Deux choses à tenir. La ligne reprend ce que la dépense portait déjà, au
 * lieu de le faire retaper — et surtout elle est écrite comme un paiement
 * annoncé, pour que l'appariement de `settle` l'absorbe quand la banque
 * crédite, au lieu de laisser un doublon derrière.
 */
@Suite("Un remboursement attendu", .serialized)
struct AwaitedRefundTests {
    private func ledger() throws -> (LocalStore, account: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-refund-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency, current_balance, opening_balance, display_order)
          VALUES ('\(account)', 'Compte courant', 'checking', 'EUR', 500, 500, 0);
        INSERT INTO category_groups (id, name, kind, display_order)
          VALUES ('g1', 'Besoins', 'expense', 0);
        INSERT INTO categories (id, group_id, name, display_order)
          VALUES ('c1', 'g1', 'Courses', 0);
        """)
        return (store, account)
    }

    private func spending(_ account: String, amount: Double = -39) -> Transaction {
        Transaction(
            id: UUID().uuidString, date: "2026-09-02T12:00:00Z", amount: amount,
            payee: "Le Comptoir", memo: nil, categoryName: "Courses", categoryEmoji: nil,
            accountName: "Compte courant", isTransfer: false, needsReview: false,
            isPending: false, isScheduled: false, accountId: account, categoryId: "c1"
        )
    }

    private func iso(daysAgo: Int) -> String {
        let day = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
        return String(ISO8601DateFormatter.florinNoFraction.string(from: day).prefix(10))
    }

    @Test("la ligne reprend la dépense, à l'envers et à la date du jour")
    func copiesTheSpending() throws {
        let (store, account) = try ledger()
        try LocalWallet.recordRefund(store: store, of: spending(account))

        let rows = try store.database.query(
            """
            SELECT amount, payee, category_id, status, source, substr(occurred_at, 1, 10) AS day
            FROM transactions WHERE deleted_at IS NULL
            """
        )
        #expect(rows.count == 1)
        let row = rows[0]
        #expect(row.double("amount") == 39)
        #expect(row.string("payee") == "Le Comptoir")
        // Reprise, sinon le remboursement d'une course ne s'annule pas là où
        // la course a été comptée.
        #expect(row.string("category_id") == "c1")
        // Le jour où on l'apprend, pas celui de la dépense.
        #expect(row.string("day") == iso(daysAgo: 0))
        #expect(row.string("status") == "scheduled")
        // Écrite comme un paiement annoncé : c'est ce qui la fait apparier.
        #expect(row.string("source") == "ios_shortcut")
    }

    /*
     * Deux articles commandés ensemble, un seul renvoyé.
     *
     * L'enseigne rend 41,45 € sur 60,30 €, puis le reste quand le second
     * colis arrive. Une attente du montant entier annonçait alors 101,75 € de
     * retour sur un achat de 60,30 € — et le Plan comptait la différence.
     */
    @Test("elle n'annonce que ce qui reste à rendre")
    func announcesOnlyWhatIsLeft() throws {
        let (store, account) = try ledger()
        let expense = spending(account, amount: -60.30)
        try store.database.run(
            """
            INSERT INTO transactions (id, account_id, occurred_at, amount, payee,
                normalized_payee, source, status, is_pending, reimburses_tx_id)
            VALUES (?, ?, '2026-09-05T12:00:00Z', 41.45, 'Le Comptoir', 'le comptoir',
                    'enable_banking', 'cleared', 0, ?)
            """,
            [.text(UUID().uuidString), .text(account), .text(expense.id)]
        )

        try LocalWallet.recordRefund(store: store, of: expense)
        let announced = try store.database.query(
            "SELECT amount FROM transactions WHERE status = 'scheduled' AND deleted_at IS NULL"
        )
        #expect(announced.count == 1)
        // En centimes : 60,30 − 41,45 n'est pas 18,85 en virgule flottante.
        #expect(Int(((announced.first?.double("amount") ?? 0) * 100).rounded()) == 1885)

        /*
         * Et une fois tout attendu, il n'y a plus rien à annoncer.
         *
         * C'est le cas qui s'était écrit pour de vrai : la fiche proposait
         * encore « Attendre un remboursement » sur une dépense déjà rendue,
         * et chaque tape ajoutait une ligne.
         */
        #expect(throws: (any Error).self) {
            try LocalWallet.recordRefund(store: store, of: expense)
        }
        #expect(try store.database.query(
            "SELECT id FROM transactions WHERE status = 'scheduled' AND deleted_at IS NULL"
        ).count == 1)
    }

    /*
     * Le crédit de la banque est souvent *antérieur* à l'annonce : on
     * s'aperçoit du remboursement en lisant son relevé. `settle` le sait et
     * accepte quinze jours en arrière pour un crédit — ce test est là pour que
     * cette tolérance ne disparaisse pas sans qu'on le remarque.
     */
    @Test("elle cède la place au crédit que la banque a passé dix jours plus tôt")
    func settlesOntoAnEarlierCredit() throws {
        let (store, account) = try ledger()
        try LocalWallet.recordRefund(store: store, of: spending(account))

        let bank = UUID().uuidString
        let label = "VIREMENT LE COMPTOIR REMBOURSEMENT"
        try store.database.run(
            """
            INSERT INTO transactions (id, account_id, occurred_at, amount, payee,
                normalized_payee, source, status, is_pending)
            VALUES (?, ?, ?, 39, ?, ?, 'enable_banking', 'cleared', 0)
            """,
            [.text(bank), .text(account), .text("\(iso(daysAgo: 10))T00:00:00Z"),
             .text(label), .text(LocalLedger.normalize(label))]
        )

        #expect(try LocalWallet.settle(store: store) == 1)
        // L'annonce s'efface, le crédit de la banque reste, et la catégorie a
        // suivi : un seul remboursement au grand livre, classé.
        let live = try store.database.query(
            "SELECT id, category_id FROM transactions WHERE deleted_at IS NULL"
        )
        #expect(live.count == 1)
        #expect(live.first?.string("id") == bank)
        #expect(live.first?.string("category_id") == "c1")
    }
}

// MARK: - Les tickets de caisse

/*
 * Ce que la banque ne dira jamais : le détail d'une dépense.
 *
 * Deux choses à prouver, et elles sont indépendantes. D'abord le découpage :
 * une ligne de ticket est un nom suivi d'un prix, et tout ce qui ressemble à
 * ça sans en être — le total, la TVA, le rendu de monnaie — doublerait la
 * facture s'il passait. Ensuite la recherche : un article enregistré doit se
 * retrouver par son nom et par son prix, sinon il n'a servi à rien.
 */
@Suite("Un ticket de caisse")
struct ReceiptTests {
    /*
     * Le modèle embarqué ne passe pas par le découpage, mais il passe par
     * le même arbitre.
     *
     * `ReceiptReading` fait lire le ticket par le modèle d'Apple quand
     * l'appareil en a un, et ce qu'il rend ne sort pas de `items(from:)` :
     * aucune des gardes du découpage ne l'a vu. Celle qui compte reste donc
     * branchée — une ligne qui répète la somme de celles du dessus est un
     * total, quelle que soit la main qui l'a trouvée, et deux articles au
     * même prix ne doivent pas en être victimes.
     */
    @Test("une lecture par le modèle passe par le même contrôle arithmétique")
    func reconcilesModelReading() {
        let read: [ReceiptParser.Item] = [
            .init(label: "Focaccia", amount: 3.50),
            .init(label: "Spremuta", amount: 4.00),
            .init(label: "TOTALE", amount: 7.50),
        ]
        #expect(ReceiptParser.reconciled(read, total: -7.50) == [
            .init(label: "Focaccia", amount: 3.50),
            .init(label: "Spremuta", amount: 4.00),
        ])
        // Deux cafés au même prix : le second répète le premier sans être un
        // total, et l'écart au débit le dit — il reste.
        let twice: [ReceiptParser.Item] = [
            .init(label: "Caffè", amount: 1.50),
            .init(label: "Caffè", amount: 1.50),
        ]
        #expect(ReceiptParser.reconciled(twice, total: -3.00) == twice)
        // Sans montant de la banque il n'y a pas d'arbitre : on ne retire rien.
        #expect(ReceiptParser.reconciled(read, total: nil) == read)
    }

    @Test("un nom suivi d'un prix est un achat")
    func readsPurchases() {
        let items = ReceiptParser.items(from: [
            "Pain complet 2,40",
            "2 x Yaourt 1,49",
            "Café moulu 500g   6,95 A",
        ])
        #expect(items == [
            .init(label: "Pain complet", amount: 2.40),
            .init(label: "2 x Yaourt", amount: 1.49),
            .init(label: "Café moulu 500g", amount: 6.95),
        ])
    }

    @Test("ce qui finit par un prix sans être un achat est écarté")
    func skipsTheRest() {
        let items = ReceiptParser.items(from: [
            "Pain complet 2,40",
            "TOTAL 2,40",
            "SOUS-TOTAL 2,40",
            "NET A PAYER 2,40",
            "CB EMV 2,40",
            "DONT TVA 20% 0,40",
            "Rendu 0,00",
            "TOTAL ARTICLES 1",
            "MERCI DE VOTRE VISITE",
        ])
        #expect(items == [.init(label: "Pain complet", amount: 2.40)])
    }

    @Test("un mot écarté n'écarte pas l'achat qui commence pareil")
    func keepsLookalikes() {
        let items = ReceiptParser.items(from: ["Carte postale 1,20", "Totalement bio 3,00"])
        #expect(items.count == 2)
    }

    /*
     * Le ticket d'une caisse italienne : rien n'y est à sa place.
     *
     * Le nom du plat est sur une ligne, son taux de TVA et son prix sur la
     * suivante ; la quantité a sa propre ligne ; et sept lignes de pied de
     * ticket finissent par un prix sans rien acheter. Pris tel quel, le
     * découpage en rendait les sept lignes de pied et aucun plat.
     *
     * La remise, elle, reste : c'est une ligne qui change ce qui a été payé,
     * et sans elle les articles ne retomberaient pas sur le montant de
     * l'opération.
     */
    @Test("un article dont le prix est sur la ligne suivante se recolle")
    func stitchesWrappedItems() {
        let items = ReceiptParser.items(from: [
            "DESCRIZIONE IVA EURO",
            "012 TORTA DI MELE 2PZ",
            "10% 7,00",
            "2 X 2,50",
            "031 FOCACCIA ROMANA 2PZ",
            "10% 5,00",
            "BIBITA 10% 2,00",
            "SUBTOTALE 14,00",
            "SCONTO -2,00",
            "TOTALE COMPLESSIVO 12,00",
            "DI CUI IVA 1,09",
            "PAGAMENTO ELETTRONICO 12,00",
            "IMPORTO PAGATO 12,00",
            "CARTA CREDITO 12,00",
        ])
        #expect(items == [
            .init(label: "TORTA DI MELE 2PZ", amount: 7.00),
            .init(label: "FOCACCIA ROMANA 2PZ ×2", amount: 5.00),
            .init(label: "BIBITA", amount: 2.00),
            .init(label: "SCONTO", amount: -2.00),
        ])
        // Et le ticket retombe exactement sur ce que la banque a débité.
        #expect(items.reduce(0) { $0 + $1.amount } == 12.00)
    }

    /*
     * Le récapitulatif ne se reconnaît pas à son libellé entier.
     *
     * Un ticket de supermarché le prouve trois fois sur la même photo : la
     * caisse précise sa ligne (« TOTALE COMPLESSIVO »), colle le moyen de
     * paiement derrière deux points (« Pagamento elettronico: VISA »), et la
     * reconnaissance se trompe d'une lettre (« CONPLESSTVO »). Comparés
     * entiers, les trois passaient pour des achats et quadruplaient le ticket.
     *
     * Les remises, elles, restent : ce sont elles qui font retomber les
     * articles sur le montant débité.
     */
    @Test("un récapitulatif se reconnaît à sa tête de ligne")
    func skipsSummariesByTheirHead() {
        let items = ReceiptParser.items(from: [
            "T PANE CASERECCIO K 10,00% 2,00",
            "TAGLIO PREZZO 10,00% -0,50",
            "T LATTE INTERO 1L K 4,00% 1,50",
            "T.PARZIALE: 3,00",
            "BAG RIUT, 44*20*38 MEDIA 22,00% 0,20",
            "SUBTOTALE 3,20",
            "TOTALE CONPLESSTVO 3,20",
            "DI CUI IVA 0,25",
            "Pagamento elettronico: VISA 3,20",
            "Importo pagato 3,20",
            "*** HAI RISPARMIATO *** 0,50",
        ])
        #expect(items == [
            .init(label: "PANE CASERECCIO", amount: 2.00),
            .init(label: "TAGLIO PREZZO", amount: -0.50),
            .init(label: "LATTE INTERO 1L", amount: 1.50),
            .init(label: "BAG RIUT, 44*20*38 MEDIA", amount: 0.20),
        ])
        #expect(items.reduce(0) { $0 + $1.amount } == 3.20)
    }

    /*
     * Ce qu'aucune liste de mots ne saura : la caisse d'un pays dont on ne
     * lit pas la langue. Le ticket, lui, se vérifie tout seul — une ligne qui
     * répète la somme de celles du dessus, ou le montant débité, ne vend
     * rien.
     */
    @Test("un récapitulatif se reconnaît à son arithmétique, sans son mot")
    func skipsSummariesByArithmetic() {
        let items = ReceiptParser.items(from: [
            "Chleb pszenny 2,00",
            "Mleko 1L 1,50",
            "RAZEM DO ZAPLATY 3,50",
            "ZAPLACONO KARTA 3,50",
        ], total: -3.50)
        #expect(items == [
            .init(label: "Chleb pszenny", amount: 2.00),
            .init(label: "Mleko 1L", amount: 1.50),
        ])
    }

    /*
     * Et l'inverse, qui compte autant : trois articles dont le troisième
     * coûte la somme des deux premiers. Il ressemble à un sous-total et n'en
     * est pas un — c'est le montant débité qui tranche, lui vient de la
     * banque.
     */
    @Test("un article qui ressemble à un sous-total reste si le débit le dit")
    func keepsItemsThatLookLikeSubtotals() {
        let items = ReceiptParser.items(from: [
            "Savon 2,00",
            "Eponge 1,50",
            "Lessive 3,50",
            "TOTAL 7,00",
        ], total: -7.00)
        #expect(items.count == 3)
        #expect(items.reduce(0) { $0 + $1.amount } == 7.00)
    }

    /*
     * Le ticket d'un seul article, où le total lui ressemble trait pour trait.
     *
     * Un menu suivi de « Totale EURO » au même prix : le mot du total n'est
     * pas reconnu — la caisse a collé devant lui un reste de dessin que la
     * reconnaissance lit comme des lettres — et le ticket annonçait le triple
     * de son débit. La ligne de TVA, elle, porte deux nombres : son taux et
     * la taxe, et c'est la taxe qui s'ajoutait.
     */
    @Test("un ticket d'un seul article ne compte pas son total deux fois")
    func doesNotCountTheTotalOfASingleItemReceipt() {
        let items = ReceiptParser.items(from: [
            "Qta Prodotti IVA TOTALE",
            "1 Menu Duo 10% 6.40",
            "SIN Totale EURO 6.40",
            "Pagamento Carta di Credito 6.40",
            "Importo pagato 6.40",
            "IVA% TOTALE IVA",
            "INCL. IVA: 10.00% 6.40 0.58",
        ], total: -6.40)
        #expect(items == [.init(label: "1 Menu Duo", amount: 6.40)])
    }

    /// Et deux articles du même prix restent deux : les amputer éloigne la
    /// somme du débit, et c'est le débit qui tranche.
    @Test("deux articles de même prix ne se prennent pas pour un total")
    func keepsTwinItems() {
        #expect(ReceiptParser.items(from: [
            "Espresso 1,20", "Espresso 1,20", "TOTALE 2,40",
        ], total: -2.40) == [
            .init(label: "Espresso", amount: 1.20),
            .init(label: "Espresso", amount: 1.20),
        ])
    }

    /*
     * Le ticket romain, tel que la caisse l'imprime vraiment.
     *
     * Deux pièges de plus sur la même photo. Le taux de TVA tombe parfois sur
     * sa propre ligne, et cette ligne-là ne dit rien : elle effaçait le plat
     * dont la ligne suivante donnait le prix. Et une caisse thermique espace
     * ses caractères — « 6, 50 » — ce qui ne ressemblait plus à un prix du
     * tout, donc à rien.
     */
    @Test("un taux seul et une virgule espacée ne coûtent pas l'article")
    func readsASpacedPriceUnderALoneVatRate() {
        let items = ReceiptParser.items(from: [
            "DESCRIZIONE IVA EURO",
            "008 RAVIOLI POLLO VAPORE 5PZ",
            "10%",
            "6, 50",
            "2 X 4,80",
            "018 BAO ALLA PIASTRA 3PZ",
            "10% 9,60",
            "ACQUA 10% 1,50",
            "SUBTOTALE 17,60",
            "SCONTO -3,10",
            "TOTALE COMPLESSIVO 14,50",
            "DI CUI IVA 1,32",
            "IMPORTO PAGATO 14,50",
        ], total: -14.50)
        #expect(items == [
            .init(label: "RAVIOLI POLLO VAPORE 5PZ", amount: 6.50),
            .init(label: "BAO ALLA PIASTRA 3PZ ×2", amount: 9.60),
            .init(label: "ACQUA", amount: 1.50),
            .init(label: "SCONTO", amount: -3.10),
        ])
        // 6,50 + 9,60 + 1,50 - 3,10 vaut 14,499999999999998 en binaire : le
        // ticket tombe juste, l'égalité stricte entre flottants ne tombe
        // jamais. La liste ci-dessus dit déjà chaque article au centime.
        #expect(abs(items.reduce(0) { $0 + $1.amount } - 14.50) < 0.005)
    }

    /*
     * Un récapitulatif reste un récapitulatif quand la caisse l'abîme.
     *
     * Trois façons d'échapper au filtre, toutes sur le même ticket : le mot
     * d'en-tête arrive derrière du bruit de reconnaissance au lieu d'ouvrir
     * la ligne, l'en-tête lui-même est mal lu (« TetalE » pour « TOTALE »)
     * et deux colonnes voisines sont recollées, si bien que le libellé d'un
     * article se termine par le sous-total imprimé à côté. Les trois
     * entraient dans le détail, et le « reste à détailler » mentait d'autant.
     */
    @Test("un récapitulatif abîmé ou recollé n'est pas un article")
    func mangledSummariesAreNotItems() {
        let items = ReceiptParser.items(from: [
            "FARINE TYPE 55 1,20",
            "XXW HAI RISPARMIATO WEN 1,70",
            "TetalE ART. NON SCONTABIL 0,13",
            "SACHET REUTILISABLE 20X40 0A K 22,00% T.PARZIRLE: 9,99 0,30",
            "TOTALE COMPLESSIVO 1,50",
        ], total: -1.50)
        #expect(items == [.init(label: "FARINE TYPE 55", amount: 1.20)])
    }

    @Test("un récapitulatif chiffré clôt le nom resté sans prix")
    func summariesEndAPendingName() {
        // Sans quoi le nom en attente irait chercher un prix bien plus bas.
        #expect(ReceiptParser.items(from: ["NET A PAYER", "SOUS-TOTAL 3,00", "2,40"]).isEmpty)
    }

    @Test("un prix seul ne se recolle qu'à la ligne juste au-dessus")
    func stitchesOnlyTheLineAbove() {
        // La ligne de quantité dit le prix d'une pièce : elle ne vole pas le
        // nom au prix de la ligne, qui est celui qu'on a payé.
        #expect(ReceiptParser.items(from: ["Pain complet", "2 X 1,20", "2,40"])
            == [.init(label: "Pain complet ×2", amount: 2.40)])
        // Et un total resté sans son prix n'en devient pas un achat.
        #expect(ReceiptParser.items(from: ["NET A PAYER", "12,00"]).isEmpty)
    }

    /*
     * « 2 X 4,80 » dit ce que la banque ne dira jamais : le prix à la pièce.
     *
     * La caisse pose cette ligne où elle veut — avant l'article chez l'une,
     * après chez l'autre — et le ticket ne dit pas à qui elle appartient.
     * C'est la multiplication qui le dit : deux fois 4,80 font les 9,60 de
     * la ligne voisine, et ne font pas les 6,50 de l'autre.
     */
    @Test("la quantité s'écrit sur l'article dont elle fait le prix")
    func marksTheMultipliedItem() {
        #expect(ReceiptParser.items(from: ["Café 1,50", "3 X 2,00", "Thé 6,00"]) == [
            .init(label: "Café", amount: 1.50),
            .init(label: "Thé ×3", amount: 6.00),
        ])
        // Posée après, elle revient sur l'article qu'elle chiffre.
        #expect(ReceiptParser.items(from: ["Thé 6,00", "3 X 2,00", "Café 1,50"]) == [
            .init(label: "Thé ×3", amount: 6.00),
            .init(label: "Café", amount: 1.50),
        ])
        // Et un compte qui ne tombe sur rien ne s'écrit nulle part.
        #expect(ReceiptParser.items(from: ["2 X 4,80", "Thé 6,00"])
            == [.init(label: "Thé", amount: 6.00)])
    }

    @Test("les milliers ne se lisent pas comme des centimes")
    func readsThousands() {
        #expect(ReceiptParser.number("1 234,56") == 1234.56)
        #expect(ReceiptParser.number("1.234,56") == 1234.56)
        #expect(ReceiptParser.number("3.49") == 3.49)
    }

    // MARK: - Rangé, puis cherché

    private func ledger() throws -> (LocalStore, tx: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-receipt-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        let tx = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency, current_balance, opening_balance, display_order)
          VALUES ('\(account)', 'Compte courant', 'checking', 'EUR', 500, 500, 0);
        INSERT INTO transactions
            (id, account_id, amount, payee, normalized_payee, occurred_at, status, source)
          VALUES ('\(tx)', '\(account)', -39, 'Le Comptoir', 'le comptoir',
                  '2026-09-02T12:00:00Z', 'cleared', 'manual');
        """)
        return (store, tx)
    }

    private func page(_ store: LocalStore, _ search: String) throws -> TransactionPage {
        var filter = TxFilter()
        filter.search = search
        return try LocalLedger.page(store: store, filter: filter, offset: 0, limit: 20)
    }

    @Test("un article se retrouve par son nom et par son prix")
    func searchable() throws {
        let (store, tx) = try ledger()
        try LocalReceipts.save(
            store: store, transactionId: tx, image: nil,
            text: "Vin rouge 8,90",
            items: [.init(label: "Vin rouge", amount: 8.90)]
        )

        #expect(try page(store, "vin").transactions.count == 1)
        #expect(try page(store, "8,90").transactions.count == 1)
        // Le prix d'un article, pas celui de l'opération : « 39 » marchait déjà.
        #expect(try page(store, "pressing").transactions.isEmpty)
        #expect(try page(store, "12,00").transactions.isEmpty)
    }

    @Test("plusieurs tickets s'additionnent, et le reste se voit")
    func addsUp() throws {
        let (store, tx) = try ledger()
        try LocalReceipts.save(
            store: store, transactionId: tx, image: nil, text: "",
            items: [.init(label: "Vin rouge", amount: 8.90)]
        )
        try LocalReceipts.save(
            store: store, transactionId: tx, image: nil, text: "",
            items: [.init(label: "Pain complet", amount: 2.40)]
        )

        let receipts = try LocalReceipts.receipts(store: store, transactionId: tx)
        #expect(receipts.count == 2)
        let items = receipts.flatMap(\.items)
        #expect(items.count == 2)
        // 39 dépensés, 11,30 expliqués : le ticket du pressing manque encore.
        #expect(abs(LocalReceipts.unexplained(total: -39, items: items) - 27.70) < 0.005)
    }

    @Test("un ticket retiré emporte ses articles")
    func deletes() throws {
        let (store, tx) = try ledger()
        let receipt = try LocalReceipts.save(
            store: store, transactionId: tx, image: nil, text: "",
            items: [.init(label: "Vin rouge", amount: 8.90)]
        )
        try LocalReceipts.delete(store: store, receiptId: receipt.id)

        #expect(try LocalReceipts.receipts(store: store, transactionId: tx).isEmpty)
        #expect(try page(store, "vin").transactions.isEmpty)
    }
}

// MARK: - La confirmation d'un ordre

/*
 * Trois chiffres sur une capture d'écran, et lesquels.
 *
 * Le piège n'est pas de trouver des nombres — il y en a partout sur ces
 * écrans — mais de ne pas prendre les frais pour le total, ni le cours pour
 * la somme placée. Et une quantité fractionnée porte quatre décimales là où
 * un montant en porte deux, donc la même règle ne peut pas servir aux deux.
 */
@Suite("Une confirmation d'ordre")
struct OrderSlipTests {
    @Test("chaque chiffre va au champ que son mot annonce")
    func readsTheThree() {
        let order = OrderSlip.read([
            "Achat",
            "Quantité 55,5555",
            "Prix d'exécution 4,50 €",
            "Frais 1,00 €",
            "Montant total 250,00 €",
        ])
        #expect(order.quantity == 55.5555)
        #expect(order.unitPrice == 4.50)
        #expect(order.total == 250.00)
    }

    @Test("les frais ne passent pas pour le total")
    func skipsFees() {
        let order = OrderSlip.read(["Commission 1,00 €", "Total 250,00 €"])
        #expect(order.total == 250.00)
    }

    @Test("un mot inconnu ne remplit rien plutôt que de deviner")
    func guessesNothing() {
        #expect(OrderSlip.read(["Référence 12,34", "Bla 9,99 €"]).isEmpty)
    }

    @Test("l'allemand et l'anglais se lisent aussi")
    func otherLanguages() {
        let order = OrderSlip.read(["Anzahl 12,5", "Kurs 20,00 €", "Gesamtbetrag 250,00 €"])
        #expect(order.quantity == 12.5)
        #expect(order.unitPrice == 20.00)
        #expect(order.total == 250.00)
    }
}

// MARK: - Défaire un achat de titres

/*
 * Un achat qu'on ne peut pas défaire.
 *
 * Un achat n'écrit pas d'opération — voir `LocalHoldings.record` — donc rien
 * ne le listait et rien ne pouvait l'annuler : une quantité de travers
 * restait, et il fallait retrancher des parts à la main. Ces tests tiennent
 * les trois cas de l'annulation, dont le seul délicat : la ligne ouverte par
 * cet achat disparaît, mais seulement si aucun autre ne s'y rattache.
 */
@Suite("Annuler un achat de titres")
struct HoldingUndoTests {
    private func broker() throws -> (LocalStore, account: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-buy-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO accounts (id, name, kind, currency, current_balance)
            VALUES (?, 'Enveloppe', 'broker_portfolio', 'EUR', 1000)
            """,
            [.text(account)]
        )
        return (store, account)
    }

    private func holding(_ store: LocalStore, _ id: String) throws -> (Double, Double, Double?) {
        let row = try store.database.query(
            "SELECT quantity, cost_basis, last_price FROM holdings WHERE id = ?", [.text(id)]
        ).first
        return (row?.double("quantity") ?? 0, row?.double("cost_basis") ?? 0,
                row?.double("last_price"))
    }

    private func cash(_ store: LocalStore, _ account: String) throws -> Double {
        try store.database.scalar(
            "SELECT current_balance FROM accounts WHERE id = ?", [.text(account)]
        )?.double ?? 0
    }

    @Test("l'achat se voit, l'annulation rend les parts et l'argent")
    func undoGivesBackSharesAndCash() throws {
        let (store, account) = try broker()
        try LocalHoldings.record(
            store: store, accountId: account,
            purchase: .init(
                holdingId: nil, label: "Tracker Monde", quantity: 12.5,
                unitPrice: 20, total: 250
            )
        )
        let listed = try LocalHoldings.purchases(store: store, accountId: account)
        #expect(listed.count == 1, "l'achat est listé")
        #expect(listed.first?.quantity == 12.5)
        #expect(try cash(store, account) == 750)

        // Et il se lit dans l'historique du compte, comme le virement qui
        // l'a financé : un « +500 » sans son « −500 » ne s'explique pas.
        let written = try store.database.query(
            """
            SELECT amount, payee FROM transactions
            WHERE account_id = ? AND deleted_at IS NULL
            """,
            [.text(account)]
        )
        #expect(written.count == 1)
        #expect(written.first?.double("amount") == -250)
        #expect(written.first?.string("payee")?.contains("Tracker Monde") == true)

        try LocalHoldings.undo(store: store, purchaseId: listed[0].id)
        #expect(try cash(store, account) == 1000, "les liquidités reviennent")
        #expect(
            try store.database.scalar(
                "SELECT count(*) FROM holdings WHERE account_id = ?", [.text(account)]
            )?.double == 0,
            "la ligne ouverte par cet achat disparaît"
        )
        #expect(try LocalHoldings.purchases(store: store, accountId: account).isEmpty)
        #expect(
            try store.database.scalar(
                """
                SELECT count(*) FROM transactions
                WHERE account_id = ? AND deleted_at IS NULL
                """,
                [.text(account)]
            )?.double == 0,
            "l'opération de l'achat part avec lui"
        )
    }

    @Test("supprimer l'opération de l'achat défait l'achat")
    func deletingTheRowUndoesThePurchase() throws {
        let (store, account) = try broker()
        try LocalHoldings.record(
            store: store, accountId: account,
            purchase: .init(
                holdingId: nil, label: "Tracker Monde", quantity: 12.5,
                unitPrice: 20, total: 250
            )
        )
        let txId = try store.database.scalar(
            "SELECT id FROM transactions WHERE account_id = ?", [.text(account)]
        )?.string
        try LocalLedger.delete(store: store, id: #require(txId))

        #expect(try cash(store, account) == 1000, "les liquidités reviennent")
        #expect(try LocalHoldings.lines(store: store, accountId: account).isEmpty)
        #expect(try LocalHoldings.purchases(store: store, accountId: account).isEmpty)
    }

    @Test("un second achat sur la même ligne la garde, et le prix d'avant revient")
    func undoKeepsALineAnotherPurchaseNeeds() throws {
        let (store, account) = try broker()
        try LocalHoldings.record(
            store: store, accountId: account,
            purchase: .init(
                holdingId: nil, label: "Tracker Monde", quantity: 10,
                unitPrice: 20, total: 200
            )
        )
        let line = try LocalHoldings.lines(store: store, accountId: account)[0]
        try LocalHoldings.record(
            store: store, accountId: account,
            purchase: .init(
                holdingId: line.id, label: line.label, quantity: 5,
                unitPrice: 22, total: 110
            )
        )
        #expect(try holding(store, line.id) == (15, 310, 22))

        let second = try LocalHoldings.purchases(store: store, accountId: account)[0]
        #expect(second.unitPrice == 22, "le dernier d'abord")
        try LocalHoldings.undo(store: store, purchaseId: second.id)

        let (quantity, basis, price) = try holding(store, line.id)
        #expect(quantity == 10, "la ligne reste, allégée du second achat")
        #expect(basis == 200)
        #expect(price == 20, "et affiche de nouveau le prix d'avant")
        #expect(try cash(store, account) == 800)
    }

    @Test("annuler l'achat d'avant ne ressuscite pas son cours")
    func undoingAnOlderPurchaseKeepsTheLatestPrice() throws {
        let (store, account) = try broker()
        try LocalHoldings.record(
            store: store, accountId: account,
            purchase: .init(
                holdingId: nil, label: "Tracker Monde", quantity: 10,
                unitPrice: 20, total: 200
            )
        )
        let line = try LocalHoldings.lines(store: store, accountId: account)[0]
        try LocalHoldings.record(
            store: store, accountId: account,
            purchase: .init(
                holdingId: line.id, label: line.label, quantity: 5,
                unitPrice: 22, total: 110
            )
        )
        // Le premier des deux : il avait ouvert la ligne, mais le second s'y
        // rattache, donc elle survit — et c'est le cours du second qui vaut.
        let first = try LocalHoldings.purchases(store: store, accountId: account)[1]
        #expect(first.unitPrice == 20)
        try LocalHoldings.undo(store: store, purchaseId: first.id)

        let (quantity, basis, price) = try holding(store, line.id)
        #expect(quantity == 5)
        #expect(basis == 110)
        #expect(price == 22, "le cours le plus récent reste")
        #expect(try cash(store, account) == 890)
    }

    @Test("la valeur du compte suit l'annulation")
    func undoRevaluesTheAccount() throws {
        let (store, account) = try broker()
        try LocalHoldings.record(
            store: store, accountId: account,
            purchase: .init(
                holdingId: nil, label: "Tracker Monde", quantity: 10,
                unitPrice: 20, total: 200
            )
        )
        #expect(
            try store.database.scalar(
                "SELECT market_value FROM accounts WHERE id = ?", [.text(account)]
            )?.double == 200
        )
        let listed = try LocalHoldings.purchases(store: store, accountId: account)
        try LocalHoldings.undo(store: store, purchaseId: listed[0].id)
        #expect(
            try store.database.scalar(
                "SELECT market_value FROM accounts WHERE id = ?", [.text(account)]
            )?.double == 0,
            "plus de titres, plus de valeur de marché"
        )
    }

    /*
     * Une ligne ouverte sans symbole ne se recote jamais.
     *
     * `LocalPricing` ne va chercher que les lignes dont `quote_symbol` est
     * rempli. L'insertion n'écrivait pas la colonne : une ligne créée depuis la
     * feuille d'achat gardait le prix de son premier achat indéfiniment, et
     * rien à l'écran ne le disait.
     */
    @Test("le symbole choisi à l'achat ouvre une ligne qui se recote")
    func buyingCarriesTheQuoteSymbol() throws {
        let (store, account) = try broker()
        try LocalHoldings.record(
            store: store, accountId: account,
            purchase: .init(
                holdingId: nil, label: "Tracker Monde", quantity: 10,
                unitPrice: 20, total: 200, symbol: "ZZZ.PA"
            )
        )
        #expect(
            try store.database.scalar(
                "SELECT quote_symbol FROM holdings WHERE account_id = ?", [.text(account)]
            )?.string == "ZZZ.PA"
        )

        // Et sans symbole la colonne reste vide plutôt que de porter une chaîne
        // que le fournisseur irait interroger pour rien.
        try LocalHoldings.record(
            store: store, accountId: account,
            purchase: .init(
                holdingId: nil, label: "Titre non coté", quantity: 1,
                unitPrice: 10, total: 10, symbol: ""
            )
        )
        #expect(
            try store.database.scalar(
                """
                SELECT count(*) FROM holdings
                WHERE account_id = ? AND quote_symbol IS NULL
                """,
                [.text(account)]
            )?.double == 1
        )
    }
}

/*
 * Les miettes d'après-achat, retrouvées sur l'autre compte.
 *
 * Elles restaient affichées dans l'enveloppe alors que la banque avait déjà vu
 * l'argent revenir : l'entrée existait, rattachée à rien. `repatriation` la
 * propose, et ces tests tiennent surtout ce qu'elle doit refuser — un montant
 * qui ne colle pas, une entrée d'avant l'achat, une déjà appariée.
 */
@Suite("Les liquidités déjà reprises")
struct RepatriationTests {
    private func ledger() throws -> (LocalStore, broker: String, ccp: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-cashout-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let broker = UUID().uuidString, ccp = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO accounts (id, name, kind, currency, current_balance)
            VALUES (?, 'Enveloppe', 'broker_portfolio', 'EUR', 6)
            """,
            [.text(broker)]
        )
        try store.database.run(
            """
            INSERT INTO accounts (id, name, kind, currency)
            VALUES (?, 'Compte courant', 'checking', 'EUR')
            """,
            [.text(ccp)]
        )
        // Un achat daté, qui ouvre la fenêtre de recherche.
        try store.database.run(
            """
            INSERT INTO holdings (id, account_id, label, quantity, cost_basis, currency,
                                  last_price, last_price_at, created_at)
            VALUES (?, ?, 'Tracker Monde', 10, 200, 'EUR', 20,
                    '2026-10-06 10:00:00', '2026-10-06 10:00:00')
            """,
            [.text(UUID().uuidString), .text(broker)]
        )
        return (store, broker, ccp)
    }

    private func credit(
        _ store: LocalStore, _ account: String, _ amount: Double, _ day: String,
        paired: Bool = false
    ) throws {
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 transfer_pair_id, source, status, needs_review)
            VALUES (?, ?, ?, ?, 'EUR', 'Virement reçu', 'virement recu', ?,
                    'manual', 'cleared', 0)
            """,
            [
                .text(UUID().uuidString), .text(account), .text(day), .real(amount),
                paired ? .text(UUID().uuidString) : .null,
            ]
        )
    }

    @Test("le virement du bon montant, depuis l'achat, est proposé")
    func findsTheReturningTransfer() throws {
        let (store, broker, ccp) = try ledger()
        try credit(store, ccp, 6, "2026-10-09")
        let found = try LocalHoldings.repatriation(store: store, accountId: broker, cash: 6)
        #expect(found?.amount == 6)
        #expect(found?.accountName == "Compte courant")
    }

    @Test("un autre montant, une entrée d'avant l'achat, une déjà appariée : rien")
    func ignoresWhatCannotBeIt() throws {
        let (store, broker, ccp) = try ledger()
        try credit(store, ccp, 42, "2026-10-09")
        try credit(store, ccp, 6, "2026-10-01")
        try credit(store, ccp, 6, "2026-10-09", paired: true)
        #expect(try LocalHoldings.repatriation(store: store, accountId: broker, cash: 6) == nil)
    }

    @Test("sans liquidités, on ne propose rien")
    func saysNothingWithoutIdleCash() throws {
        let (store, broker, ccp) = try ledger()
        try credit(store, ccp, 6, "2026-10-09")
        #expect(try LocalHoldings.repatriation(store: store, accountId: broker, cash: 0) == nil)
    }
}

/*
 * Une ligne de titres se reprend.
 *
 * Elle était en écriture seule : on pouvait y ajouter des parts et jamais
 * corriger une quantité ni effacer une ligne ouverte par méprise. Le partage
 * tenu ici est celui qui compte — corriger la quantité ne déplace aucune
 * liquidité (l'argent est bien parti, c'est le décompte qui était faux),
 * tandis que supprimer la ligne rend le versé.
 */
@Suite("Corriger une ligne de titres")
struct HoldingEditTests {
    private func line() throws -> (LocalStore, account: String, holding: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-line-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO accounts (id, name, kind, currency, current_balance)
            VALUES (?, 'Enveloppe', 'broker_portfolio', 'EUR', 1000)
            """,
            [.text(account)]
        )
        try LocalHoldings.record(
            store: store, accountId: account,
            purchase: .init(
                holdingId: nil, label: "Tracker Monde", quantity: 58.8,
                unitPrice: 4.25, total: 250
            )
        )
        let holding = try LocalHoldings.lines(store: store, accountId: account)[0].id
        return (store, account, holding)
    }

    @Test("corriger la quantité ne touche pas aux liquidités")
    func fixingTheCountMovesNoCash() throws {
        let (store, account, holding) = try line()
        try LocalHoldings.update(
            store: store, holdingId: holding, label: "Tracker Monde",
            quantity: 5.88, unitPrice: 4.25, costBasis: 250
        )
        let row = try store.database.query(
            "SELECT quantity, cost_basis FROM holdings WHERE id = ?", [.text(holding)]
        ).first
        #expect(row?.double("quantity") == 5.88)
        #expect(row?.double("cost_basis") == 250, "le versé est resté le versé")
        #expect(
            try store.database.scalar(
                "SELECT current_balance FROM accounts WHERE id = ?", [.text(account)]
            )?.double == 750,
            "aucun euro n'a bougé"
        )
    }

    @Test("supprimer la ligne rend le versé et emporte ses achats")
    func removingTheLineGivesTheMoneyBack() throws {
        let (store, account, holding) = try line()
        try LocalHoldings.remove(store: store, holdingId: holding)
        #expect(
            try store.database.scalar(
                "SELECT current_balance FROM accounts WHERE id = ?", [.text(account)]
            )?.double == 1000
        )
        #expect(try LocalHoldings.lines(store: store, accountId: account).isEmpty)
        #expect(try LocalHoldings.purchases(store: store, accountId: account).isEmpty)
        #expect(
            try store.database.scalar(
                "SELECT market_value FROM accounts WHERE id = ?", [.text(account)]
            )?.double == 0
        )
    }
}

// MARK: - Ce que le mois a coûté

/*
 * Une carte en attente est de l'argent parti.
 *
 * Le total du mois écartait ce que la banque n'avait pas encore comptabilisé,
 * si bien qu'un achat du jour manquait à « Dépensé » alors que la somme était
 * déjà retenue sur le compte — et que le calendrier, lui, la comptait depuis
 * toujours. Reste dehors ce qui n'est qu'une prévision : une ligne saisie à la
 * main pour plus tard, ou devinée du Wallet, porte `status = 'scheduled'`.
 */
@Suite("What the month cost")
struct MonthBurnTests {
    private func ledger() throws -> (LocalStore, account: String, category: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-burn-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        let group = UUID().uuidString
        let category = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        INSERT INTO category_groups (id, name, kind)
          VALUES ('\(group)', 'Vie courante', 'expense');
        INSERT INTO categories (id, group_id, name) VALUES ('\(category)', '\(group)', 'Courses');
        """)
        return (store, account, category)
    }

    private func spend(
        _ store: LocalStore, on account: String, category: String,
        _ amount: Double, pending: Bool = false, status: String = "cleared"
    ) throws {
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 category_id, source, status, needs_review, is_pending)
            VALUES (?, ?, ?, ?, 'EUR', 'SUPERETTE EXEMPLE', 'superette exemple',
                    ?, 'enable_banking', ?, 0, ?)
            """,
            [
                .text(UUID().uuidString), .text(account),
                .text(LocalQueries.dayFormatter.string(from: Date())),
                .real(amount), .text(category), .text(status),
                .integer(pending ? 1 : 0),
            ]
        )
    }

    @Test("a charge the bank has not booked yet still counts in the month")
    func pendingCounts() throws {
        let (store, account, category) = try ledger()
        try spend(store, on: account, category: category, -10)
        try spend(store, on: account, category: category, -5, pending: true)
        #expect(try LocalQueries.burn(store.database, monthsBack: 0) == 15)
    }

    /// Une prévision n'est pas une dépense : elle n'a pas eu lieu.
    @Test("a row that is only forecast stays out")
    func scheduledStaysOut() throws {
        let (store, account, category) = try ledger()
        try spend(store, on: account, category: category, -10)
        try spend(store, on: account, category: category, -40,
                  pending: true, status: "scheduled")
        #expect(try LocalQueries.burn(store.database, monthsBack: 0) == 10)
    }
}

/*
 * Une carte présentée ce matin est une opération du jour.
 *
 * « Dernières opérations » la tenait pour une attente : elle sortait des
 * douze dernières et revenait derrière elles, donc hors de l'écran, pendant
 * que le pli « en prévision » ne garde que les dates à venir. Elle n'était
 * plus nulle part.
 */
@Suite("Today's pending charges are recent operations")
struct RecentPendingTests {
    @Test("a charge pending today is among the latest operations")
    func pendingTodayIsRecent() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-recent-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        """)
        func add(_ payee: String, _ day: String, pending: Bool, status: String) throws {
            try store.database.run(
                """
                INSERT INTO transactions
                    (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                     source, status, needs_review, is_pending)
                VALUES (?, ?, ?, -7, 'EUR', ?, ?, 'enable_banking', ?, 0, ?)
                """,
                [
                    .text(UUID().uuidString), .text(account), .text(day),
                    .text(payee), .text(payee.lowercased()), .text(status),
                    .integer(pending ? 1 : 0),
                ]
            )
        }
        let today = LocalQueries.dayFormatter.string(from: Date())
        let tomorrow = LocalQueries.dayFormatter.string(
            from: Date().addingTimeInterval(86_400)
        )
        // Twelve settled rows before it: the list keeps only that many, and
        // anything appended after them never reaches the screen.
        for n in 1...12 {
            try add("BOULANGERIE \(n)", "2026-01-\(String(format: "%02d", n))",
                    pending: false, status: "cleared")
        }
        try add("SUPERETTE EXEMPLE", today, pending: true, status: "cleared")
        try add("ABONNEMENT EXEMPLE", tomorrow, pending: true, status: "cleared")

        let settled = try LocalQueries.readSettled(store.database, limit: 12)
        #expect(settled.first?.payee == "SUPERETTE EXEMPLE")
        // Demain reste une prévision, et personne ne la compte deux fois.
        #expect(!settled.contains { $0.payee == "ABONNEMENT EXEMPLE" })
        let waiting = try LocalQueries.readWaiting(store.database)
        #expect(waiting.map(\.payee) == ["ABONNEMENT EXEMPLE"])
    }
}

// MARK: - La tape et sa ligne de banque

/*
 * Un achat répété au même prix décalait tout le monde d'un cran.
 *
 * Chaque paiement noté d'avance prenait, dans sa fenêtre d'une semaine, la
 * ligne libre la plus proche — en commençant par le plus ancien. Un café
 * quotidien à prix fixe faisait donc prendre au paiement du 9 la ligne du 13,
 * à celui du 13 la ligne du 14, et celui du 14 ne trouvait plus rien : il
 * restait « en prévision » à vie en doublant une dépense déjà comptabilisée.
 */
@Suite("Taps and their bank lines")
struct WalletSettleTests {
    private func ledger() throws -> (LocalStore, account: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-settle-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'CCP', 'checking', 'EUR');
        """)
        return (store, account)
    }

    private func tap(_ store: LocalStore, _ account: String, _ day: String) throws {
        try LocalWallet.recordUpcoming(store: store, NewTransaction(
            accountId: account, amount: -3.70, payee: "Nonna",
            occurredAt: "\(day)T10:00:00Z", memo: nil, categoryId: nil, upcoming: true
        ))
    }

    /// Le libellé de la banque ne nomme pas la boutique : c'est la passe à
    /// l'aveugle qui tranche, celle qui ne regarde que la date et le montant.
    private func booked(_ store: LocalStore, _ account: String, _ day: String) throws {
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, is_pending)
            VALUES (?, ?, ?, -3.70, 'EUR', ?, ?, 'enable_banking', 'cleared', 0, 0)
            """,
            [
                .text(UUID().uuidString), .text(account), .text("\(day)T00:00:00Z"),
                .text("ACHAT CB P.A.S. COMMERC \(day)"),
                .text("achat cb p.a.s. commerc \(day)"),
            ]
        )
    }

    @Test("the line of a day goes to the payment of that day")
    func closestPairFirst() throws {
        let (store, account) = try ledger()
        for day in ["2026-10-09", "2026-10-13", "2026-10-14"] {
            try tap(store, account, day)
        }
        for day in ["2026-10-13", "2026-10-14"] { try booked(store, account, day) }

        #expect(try LocalWallet.settle(store: store) == 2)
        let left = try store.database.query(
            """
            SELECT substr(occurred_at, 1, 10) AS day FROM transactions
            WHERE source = 'ios_shortcut' AND deleted_at IS NULL
            """
        ).compactMap { $0.string("day") }
        // Celui du 9 n'a pas de ligne du 9 : c'est lui qui attend, pas celui
        // du 14 dont la ligne était là, sous son nez.
        #expect(left == ["2026-10-09"])

        for day in ["2026-10-13", "2026-10-14"] {
            let pairedWith = try store.database.scalar(
                """
                SELECT substr(b.occurred_at, 1, 10) FROM transactions t
                JOIN transactions b ON b.id = t.merge_suggested_tx_id
                WHERE t.source = 'ios_shortcut' AND substr(t.occurred_at, 1, 10) = ?
                """,
                [.text(day)]
            )?.string
            #expect(pairedWith == day)
        }
    }

    /*
     * Deux saisies identiques du même jour sont deux dépenses.
     *
     * Un filet a existé ici, et il refusait deux courses de 1,50 € chez le
     * même commerçant le même jour : la date d'une saisie à la main est midi,
     * une constante, donc sa fenêtre valait la journée entière. C'est la
     * feuille qui refuse le deuxième envoi d'une même présentation ; le grand
     * livre, lui, écrit ce qu'on lui dit. Le chemin de Wallet garde son filet
     * à la seconde, et il a ses propres épreuves.
     */
    @Test("deux saisies identiques du même jour font deux lignes")
    func keepsBothOfTwoIdenticalEntries() throws {
        let (store, account) = try ledger()
        try tap(store, account, "2026-10-19")
        try tap(store, account, "2026-10-19")
        #expect(try store.database.scalar(
            "SELECT count(*) FROM transactions WHERE deleted_at IS NULL"
        )?.int == 2)
    }
}

// MARK: - L'année à venir

/*
 * Ce que la prévision promet, et ce qu'elle ne promet pas.
 *
 * Elle prolonge la courbe au rythme des mois complets déjà vécus. Deux
 * choses sont donc à tenir : le rythme — une moyenne, pas la somme — et le
 * refus de compter le mois en cours, qui a ses dépenses et pas son salaire.
 */
/*
 * La pente des pointillés, en euros par mois — mesurée SUR les pointillés.
 *
 * Et non depuis le dernier point réel : depuis que la droite passe au milieu
 * des dents de scie au lieu de leur crête, son premier point n'est plus le
 * solde du jour. Ce qui les sépare dit la forme du passé, pas le rythme, et
 * toutes les épreuves d'ici le lisaient comme la pente.
 */
private func monthlyRise(_ ahead: [PatrimonyPoint]) -> Double {
    guard ahead.count > 1, let first = ahead.first, let last = ahead.last else { return 0 }
    return (last.balance - first.balance) / Double(ahead.count - 1) * 30.44
}

@Suite("La prévision du patrimoine")
struct PatrimonyForecastTests {
    private func ledger() throws -> (LocalStore, account: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-forecast-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        try store.database.run(
            "INSERT INTO accounts (id, name, kind, currency) VALUES (?, 'CCP', 'checking', 'EUR')",
            [.text(account)]
        )
        return (store, account: account)
    }

    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Le dix du mois situé `monthsAgo` mois en arrière — calculé, pas écrit,
    /// pour qu'un test qui passe en octobre passe encore en janvier.
    private func tenth(monthsAgo: Int) -> String {
        let calendar = Calendar(identifier: .gregorian)
        let date = calendar.date(byAdding: .month, value: -monthsAgo, to: Date()) ?? Date()
        var parts = calendar.dateComponents([.year, .month], from: date)
        parts.day = 10
        return Self.day.string(from: calendar.date(from: parts) ?? date)
    }

    private func credit(_ store: LocalStore, _ account: String, _ amount: Double, on day: String)
        throws
    {
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, is_pending)
            VALUES (?, ?, ?, ?, 'EUR', 'Virement', 'virement', 'manual', 'cleared', 0, 0)
            """,
            [.text(UUID().uuidString), .text(account), .text(day), .real(amount)]
        )
    }

    @Test("l'horizon en pointillés, à la pente des mois complets")
    func projectsAYearAtTheAverageMargin() throws {
        let (store, account) = try ledger()
        for offset in 1...3 { try credit(store, account, 120, on: tenth(monthsAgo: offset)) }

        let accounts = try LocalQueries.readAccounts(store.database)
        let series = try LocalQueries.netWorthSeries(store.database, accounts: accounts).net
        let ahead = series.filter { $0.projected == true }
        let real = series.filter { $0.projected != true }

        #expect(ahead.count == LocalQueries.forecastDays, "l'horizon, jour par jour")
        // Une moyenne de 120 par mois, étalée : la pente, pas trois marches.
        // L'horizon est celui du code : il est passé de douze mois à six le
        // jour même où ces épreuves ont été écrites, et aucun simulateur
        // n'était là pour le dire.
        #expect(abs(monthlyRise(ahead) - 120) < 0.5)
        #expect(abs(ahead[11].balance - ahead[0].balance - 120 / 30.44 * 11) < 0.1,
                "le douzième jour vaut douze pas, pas un saut de fin de mois")
        #expect(real.allSatisfy { $0.projected != true }, "le passé reste du passé")
    }

    @Test("le mois en cours ne pèse pas sur la pente")
    func ignoresTheMonthInProgress() throws {
        let (store, account) = try ledger()
        for offset in 1...2 { try credit(store, account, 90, on: tenth(monthsAgo: offset)) }
        // Une grosse dépense ce mois-ci, dont le salaire n'est pas encore là.
        try credit(store, account, -600, on: tenth(monthsAgo: 0))

        let accounts = try LocalQueries.readAccounts(store.database)
        let series = try LocalQueries.netWorthSeries(store.database, accounts: accounts).net
        let ahead = series.filter { $0.projected == true }

        #expect(ahead.count == LocalQueries.forecastDays)
        // 90 de moyenne, et non (90 + 90 - 600) / 3 = -140.
        #expect(abs(monthlyRise(ahead) - 90) < 0.5,
                "la pente reste montante malgré le trou du mois courant")
    }

    @Test("sans un seul mois complet, pas de pointillés")
    func drawsNothingWithoutACompleteMonth() throws {
        let (store, account) = try ledger()
        try credit(store, account, 40, on: tenth(monthsAgo: 0))

        let accounts = try LocalQueries.readAccounts(store.database)
        let series = try LocalQueries.netWorthSeries(store.database, accounts: accounts).net
        #expect(series.filter { $0.projected == true }.isEmpty,
                "mieux vaut aucune prévision qu'une prévision tirée d'un mois à moitié vécu")
    }

    @Test("un mois creux dans l'histoire compte pour zéro")
    func countsAHollowMonthAsZero() throws {
        let (store, account) = try ledger()
        // Rien au troisième mois : le prélèvement de ce mois-là est tombé un
        // peu plus tard, ou pas du tout. C'est un vrai mois à zéro.
        for offset in [1, 2, 4] { try credit(store, account, 100, on: tenth(monthsAgo: offset)) }

        let accounts = try LocalQueries.readAccounts(store.database)
        let series = try LocalQueries.netWorthSeries(store.database, accounts: accounts).net
        let ahead = series.filter { $0.projected == true }

        // Trois cents sur quatre mois, et non sur les trois mois servis : ne
        // moyenner que les mois qui portent un mouvement donnait un rythme d'un
        // quart trop rapide, et douze fois trop rapide sur une mensualité dont
        // un seul mois manque.
        #expect(abs(monthlyRise(ahead) - 75) < 0.5)
    }

    @Test("un mois d'avant l'histoire ne dilue pas la pente")
    func ignoresMonthsBeforeTheLedgerBegins() throws {
        let (store, account) = try ledger()
        for offset in [1, 2] { try credit(store, account, 100, on: tenth(monthsAgo: offset)) }

        let accounts = try LocalQueries.readAccounts(store.database)
        let series = try LocalQueries.netWorthSeries(store.database, accounts: accounts).net
        let ahead = series.filter { $0.projected == true }

        // Cent, et non deux cents sur douze : les dix mois d'avant l'ouverture
        // du compte ne sont pas dix mois sans marge.
        #expect(abs(monthlyRise(ahead) - 100) < 0.5)
    }
}

// MARK: - Le brut, le net, et la dette qui fond

/*
 * Deux courbes, deux pentes.
 *
 * Le bouton de l'en-tête bascule entre le patrimoine net et le brut, et les
 * deux ne diffèrent que de la dette. Il reste donc deux choses à tenir :
 *
 *  - l'histoire, où la dette est reconstruite date par date — le brut ne doit
 *    pas porter une dette figée à sa valeur du jour ;
 *  - l'année à venir, où le capital remboursé fait monter le net et laisse le
 *    brut où il est. C'est l'erreur que ce fichier garde : la prévision prenait
 *    sa pente sur les seuls actifs et l'accrochait au net, donc elle oubliait
 *    une mensualité par mois.
 */
@Suite("Le brut et le net")
struct PatrimonyGrossSeriesTests {
    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private func tenth(monthsAgo: Int) -> String {
        let calendar = Calendar(identifier: .gregorian)
        let date = calendar.date(byAdding: .month, value: -monthsAgo, to: Date()) ?? Date()
        var parts = calendar.dateComponents([.year, .month], from: date)
        parts.day = 10
        return Self.day.string(from: calendar.date(from: parts) ?? date)
    }

    /// Un compte courant, et un prêt dont l'échéancier est connu — sans quoi la
    /// dette se devine au lieu de se calculer.
    private func ledger() throws -> (LocalStore, cash: String, loan: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-gross-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let cash = UUID().uuidString
        let loan = UUID().uuidString
        try store.database.run(
            "INSERT INTO accounts (id, name, kind, currency) VALUES (?, 'CCP', 'checking', 'EUR')",
            [.text(cash)]
        )
        try store.database.run(
            """
            INSERT INTO accounts
                (id, name, kind, currency, loan_original_principal, loan_interest_rate,
                 loan_term_months, loan_monthly_payment)
            VALUES (?, 'Prêt vélo', 'loan', 'EUR', 4800, 0, 48, 100)
            """,
            [.text(loan)]
        )
        return (store, cash: cash, loan: loan)
    }

    /// `pair` apparie la ligne, ce qu'une mensualité est toujours : le grand
    /// livre ne compte comme échéance qu'une ligne dont l'autre jambe existe,
    /// et c'est ce compte qui donne le capital restant dû.
    private func move(
        _ store: LocalStore, _ account: String, _ amount: Double, on day: String,
        pair: String? = nil
    ) throws {
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, is_pending, transfer_pair_id)
            VALUES (?, ?, ?, ?, 'EUR', 'Mouvement', 'mouvement', 'manual', 'cleared', 0, 0, ?)
            """,
            [
                .text(UUID().uuidString), .text(account), .text(day), .real(amount),
                pair.map { SQLiteValue.text($0) } ?? .null,
            ]
        )
    }

    /// Une mensualité : la jambe du prêt, appariée.
    private func instalment(
        _ store: LocalStore, _ loan: String, _ amount: Double, on day: String
    ) throws {
        try move(store, loan, amount, on: day, pair: UUID().uuidString)
    }

    @Test("le brut, c'est le net plus la dette du jour")
    func grossCarriesTheDebtOfThatDay() throws {
        let (store, cash, loan) = try ledger()
        for offset in 1...6 {
            try move(store, cash, 200, on: tenth(monthsAgo: offset))
            try instalment(store, loan, 100, on: tenth(monthsAgo: offset))
        }

        let accounts = try LocalQueries.readAccounts(store.database)
        let curves = try LocalQueries.netWorthSeries(store.database, accounts: accounts)
        let net = curves.net.filter { $0.projected != true }
        let gross = curves.gross.filter { $0.projected != true }
        let debtToday = accounts
            .filter(\.isLoan)
            .reduce(0) { $0 + abs($1.debt ?? $1.total) }

        #expect(net.count == gross.count, "une date, deux lectures")
        #expect(debtToday > 0, "l'échéancier doit rendre une dette")
        let gapToday = (gross.last?.balance ?? 0) - (net.last?.balance ?? 0)
        #expect(abs(gapToday - debtToday) < 0.02, "aujourd'hui, l'écart est la dette")

        /*
         * Et plus tôt, l'écart est plus grand.
         *
         * C'est tout l'intérêt de la seconde courbe : une dette figée aurait
         * donné deux traits parallèles, c'est-à-dire la même information deux
         * fois. Six mensualités de cent séparent le début de la fin.
         */
        let gapThen = (gross.first?.balance ?? 0) - (net.first?.balance ?? 0)
        /*
         * Cinq mensualités séparent les deux bouts, pas six : le premier jour
         * dessiné est celui de la première échéance, et il la porte déjà.
         */
        #expect(abs((gapThen - gapToday) - 500) < 0.02,
                "la dette était plus lourde avant d'être remboursée")
    }

    @Test("le capital remboursé fait monter le net, pas le brut")
    func onlyTheNetForecastGainsTheRepayments() throws {
        let (store, cash, loan) = try ledger()
        for offset in 1...12 {
            try move(store, cash, 300, on: tenth(monthsAgo: offset))
            try instalment(store, loan, 100, on: tenth(monthsAgo: offset))
        }

        let curves = try LocalQueries.netWorthSeries(
            store.database, accounts: try LocalQueries.readAccounts(store.database)
        )
        func rhythm(_ points: [PatrimonyPoint]) -> Double {
            monthlyRise(points.filter { $0.projected == true })
        }

        // Trois cents d'actifs par mois pour le brut ; quatre cents pour le
        // net, parce que la dette fond de cent de plus chaque mois.
        #expect(abs(rhythm(curves.gross) - 300) < 0.5)
        #expect(abs(rhythm(curves.net) - 400) < 0.5)
    }

    @Test("un prêt presque soldé ne rend pas plus qu'il ne doit")
    func capsTheRepaymentAtWhatIsStillOwed() throws {
        let (store, cash, loan) = try ledger()
        // Quarante-sept mensualités sur quarante-huit : il reste une centaine
        // à rendre, pas douze.
        for offset in 1...12 {
            try move(store, cash, 300, on: tenth(monthsAgo: offset))
            try instalment(store, loan, 100, on: tenth(monthsAgo: offset))
        }
        for extra in 13...47 { try instalment(store, loan, 100, on: tenth(monthsAgo: extra)) }

        let accounts = try LocalQueries.readAccounts(store.database)
        let curves = try LocalQueries.netWorthSeries(store.database, accounts: accounts)
        let debtToday = accounts
            .filter(\.isLoan)
            .reduce(0) { $0 + abs($1.debt ?? $1.total) }
        let ahead = curves.net.filter { $0.projected == true }

        // L'année ne peut pas rendre plus que le capital restant. Sans le
        // déroulé qui s'arrête au zéro, douze mensualités de cent auraient fait
        // monter le net de mille deux cents là où le prêt n'en doit plus que
        // cent — onze fois trop.
        // Tout ce que l'horizon ajoute au-delà des actifs, à la pente mesurée.
        let fromLoan = (monthlyRise(ahead) - 300)
            * Double(LocalQueries.forecastDays) / 30.44
        #expect(debtToday < 150, "l'échéancier doit être presque soldé")
        #expect(fromLoan <= debtToday + 0.5, "le prêt soldé ne rembourse plus rien")
        #expect(fromLoan > debtToday - 5, "mais il rend bien ce qu'il doit encore")
    }

    /*
     * Une mensualité n'efface pas son propre montant.
     *
     * Les intérêts du mois en prennent leur part, et c'est la seule part du
     * virement qui ne devient pas du patrimoine. Compter l'échéance entière
     * surestime l'année de douze fois cet écart.
     *
     * Le taux est aussi la chose à ne pas lire dans la colonne : une banque y
     * écrit son TAEG et amortit sur le taux débiteur, qui est plus bas. Il se
     * retrouve exactement depuis capital, mensualité et durée, et c'est ce que
     * fait `LocalLoan.solveAnnualRate` — ici 4,73 % pour huit mille euros rendus
     * en soixante fois cent cinquante.
     */
    @Test("les intérêts ne deviennent pas du patrimoine")
    func theInterestShareIsNotWealth() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-interest-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let cash = UUID().uuidString
        let loan = UUID().uuidString
        try store.database.run(
            "INSERT INTO accounts (id, name, kind, currency) VALUES (?, 'Courant', 'checking', 'EUR')",
            [.text(cash)]
        )
        // Le taux écrit ici est le TAEG, volontairement faux pour l'amortissement :
        // le calcul doit le redécouvrir et non le croire.
        try store.database.run(
            """
            INSERT INTO accounts
                (id, name, kind, currency, loan_original_principal, loan_interest_rate,
                 loan_term_months, loan_monthly_payment)
            VALUES (?, 'Prêt cuisine', 'loan', 'EUR', 8000, 0.052, 60, 150)
            """,
            [.text(loan)]
        )
        for offset in 1...12 {
            try move(store, cash, 500, on: tenth(monthsAgo: offset))
            try instalment(store, loan, 150, on: tenth(monthsAgo: offset))
        }
        // Les douze d'avant la fenêtre : elles comptent dans le capital déjà
        // rendu, pas dans la moyenne des douze mois.
        for offset in 13...24 { try instalment(store, loan, 150, on: tenth(monthsAgo: offset)) }

        let curves = try LocalQueries.netWorthSeries(
            store.database, accounts: try LocalQueries.readAccounts(store.database)
        )
        func rhythm(_ points: [PatrimonyPoint]) -> Double {
            monthlyRise(points.filter { $0.projected == true })
        }
        let fromLoan = rhythm(curves.net) - rhythm(curves.gross)

        #expect(fromLoan < 150, "la part d'intérêts n'enrichit personne")
        /*
         * 131,47 € de capital par mois, pas les 150 € prélevés.
         *
         * Le reste part en intérêts, et des intérêts n'enrichissent personne.
         * Le chiffre dépend de l'horizon : la prévision amortit sur les mois
         * qu'elle dessine, et la part de capital d'un début d'échéancier monte
         * à mesure qu'on avance. Sur douze mois c'était 133,04 — l'horizon est
         * passé à six sans que ces épreuves le sachent.
         */
        #expect(abs(fromLoan - 131.47) < 0.5,
                "capital par mois mesuré : \(fromLoan)")
    }
}

// MARK: - Un mouvement, une ligne

/*
 * Ce qu'un virement replié doit garder, et ce qu'il n'a pas le droit
 * d'inventer.
 *
 * Le grand livre garde ses deux jambes — c'est elles qui font bouger les deux
 * soldes. L'affichage, lui, n'en montre qu'une, porteuse du trajet. Deux
 * pièges : garder la mauvaise (celle qui arrive, qui dirait « CCP → CCP »),
 * et replier une paire dont une seule jambe est là, ce qui ferait disparaître
 * une opération d'une liste filtrée.
 */
@Suite("Le pli des virements")
struct TransferPairCollapseTests {
    private func leg(
        _ id: String, _ amount: Double, account: String, pair: String?,
        payee: String = "Virement", kind: String = "checking"
    ) -> Transaction {
        Transaction(
            id: id, date: "2026-10-28", amount: amount, payee: payee, memo: nil,
            categoryName: nil, categoryEmoji: nil, accountName: account,
            isTransfer: pair != nil, needsReview: false, isPending: false, isScheduled: false,
            accountKind: kind, transferPairId: pair
        )
    }

    @Test("les deux jambes deviennent une ligne qui dit le trajet")
    func foldsBothLegsIntoOne() throws {
        let rows = [
            leg("out", -8.50, account: "LIVRET A", pair: "p1"),
            leg("in", 8.50, account: "CCP", pair: "p1"),
        ]
        let folded = TransferPairs.collapsed(rows)

        #expect(folded.count == 1)
        #expect(folded.first?.id == "out", "on garde la jambe qui sort")
        #expect(folded.first?.accountName == "LIVRET A")
        #expect(folded.first?.transferCounterAccount == "CCP")
        #expect(folded.first?.isPairedTransfer == true)
        // Le montant du grand livre n'est pas réécrit : seul son affichage
        // perd son signe, et c'est la ligne qui s'en charge.
        #expect(folded.first?.amount == -8.50)
    }

    @Test("une jambe seule reste une jambe seule")
    func leavesAHalfPairAlone() throws {
        let rows = [leg("out", -8.50, account: "LIVRET A", pair: "p1")]
        let folded = TransferPairs.collapsed(rows)

        #expect(folded.count == 1)
        #expect(folded.first?.transferCounterAccount == nil,
                "sans l'autre bout, il n'y a pas de trajet à annoncer")
        #expect(folded.first?.isPairedTransfer == false)
    }

    @Test("le reste de la liste ne bouge pas, ni en nombre ni en ordre")
    func keepsEverythingElseInPlace() throws {
        let rows = [
            leg("a", -6.80, account: "CCP", pair: nil, payee: "Boulangerie"),
            leg("out", -8.50, account: "LIVRET A", pair: "p1"),
            leg("in", 8.50, account: "CCP", pair: "p1"),
            leg("b", -11.33, account: "CCP", pair: nil, payee: "Épicerie"),
        ]
        let folded = TransferPairs.collapsed(rows)

        #expect(folded.map(\.id) == ["a", "out", "b"], "le pli se fait sur place")
        #expect(folded.filter { $0.isPairedTransfer }.count == 1)
    }

    @Test("deux virements le même jour ne se mélangent pas")
    func keepsTwoPairsApart() throws {
        let rows = [
            leg("out1", -8.50, account: "LIVRET A", pair: "p1"),
            leg("out2", -40, account: "CCP", pair: "p2"),
            leg("in1", 8.50, account: "CCP", pair: "p1"),
            leg("in2", 40, account: "LEP", pair: "p2"),
        ]
        let folded = TransferPairs.collapsed(rows)

        #expect(folded.map(\.id) == ["out1", "out2"])
        #expect(folded.first?.transferCounterAccount == "CCP")
        #expect(folded.last?.transferCounterAccount == "LEP")
    }
}

extension TransferPairCollapseTests {
    @Test("une mensualité garde son nom et gagne son trajet")
    func aRepaymentKeepsItsName() throws {
        let rows = [
            leg("out", -135.91, account: "Compte courant", pair: "p1",
                payee: "Mensualité du prêt"),
            leg("in", 135.91, account: "Prêt", pair: "p1",
                payee: "Mensualité du prêt", kind: "loan"),
        ]
        let folded = TransferPairs.collapsed(rows)

        #expect(folded.count == 1)
        #expect(folded.first?.transferCounterAccount == "Prêt")
        #expect(folded.first?.isPairedRepayment == true,
                "le côté d'en face est une dette, pas un autre porte-monnaie")
        // Rembourser n'est pas déplacer : la ligne doit pouvoir garder son nom.
        #expect(folded.first?.payee == "Mensualité du prêt")
    }

    @Test("un virement ordinaire n'est pas pris pour un remboursement")
    func aPlainTransferIsNotARepayment() throws {
        let rows = [
            leg("out", -8.50, account: "Livret", pair: "p1"),
            leg("in", 8.50, account: "Compte courant", pair: "p1"),
        ]
        #expect(TransferPairs.collapsed(rows).first?.isPairedRepayment == false)
    }
}

/*
 * Ce qu'une mensualité coûte, par opposition à ce qu'elle déplace.
 *
 * Le bandeau sommait des prélèvements entiers, et lisait donc un
 * remboursement comme une dépense. Ces tests fixent l'autre moitié : chaque
 * échéance porte la part d'intérêts de son rang dans l'échéancier, et un
 * virement ordinaire n'en porte aucune.
 */
@Suite("La part d'intérêts d'une mensualité")
struct RepaymentSplitTests {
    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private func dayString(monthsAgo: Int) -> String {
        let calendar = Calendar(identifier: .gregorian)
        let date = calendar.date(byAdding: .month, value: -monthsAgo, to: Date()) ?? Date()
        var parts = calendar.dateComponents([.year, .month], from: date)
        parts.day = 5
        return Self.day.string(from: calendar.date(from: parts) ?? date)
    }

    /// Un prêt inventé qui porte de vrais intérêts — à taux nul il n'y aurait
    /// rien à partager, et le test passerait sans rien vérifier.
    private func ledger() throws -> (LocalStore, cash: String, savings: String, loan: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-split-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let cash = UUID().uuidString
        let savings = UUID().uuidString
        let loan = UUID().uuidString
        try store.database.run(
            "INSERT INTO accounts (id, name, kind, currency) VALUES (?, 'CCP', 'checking', 'EUR')",
            [.text(cash)]
        )
        try store.database.run(
            "INSERT INTO accounts (id, name, kind, currency) VALUES (?, 'Épargne', 'savings', 'EUR')",
            [.text(savings)]
        )
        try store.database.run(
            """
            INSERT INTO accounts
                (id, name, kind, currency, loan_original_principal, loan_interest_rate,
                 loan_term_months, loan_monthly_payment)
            VALUES (?, 'Prêt inventé', 'loan', 'EUR', 6000, 0.12, 48, 150)
            """,
            [.text(loan)]
        )
        return (store, cash: cash, savings: savings, loan: loan)
    }

    private func move(
        _ store: LocalStore, _ account: String, _ amount: Double, on day: String,
        pair: String? = nil
    ) throws {
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, is_pending, transfer_pair_id)
            VALUES (?, ?, ?, ?, 'EUR', 'Mouvement', 'mouvement', 'manual', 'cleared', 0, 0, ?)
            """,
            [
                .text(UUID().uuidString), .text(account), .text(day), .real(amount),
                pair.map { SQLiteValue.text($0) } ?? .null,
            ]
        )
    }

    /// Les deux jambes d'une mensualité, appariées — c'est la contrepartie qui
    /// fait exister l'échéance, donc son rang.
    private func instalment(
        _ store: LocalStore, _ cash: String, _ loan: String, on day: String
    ) throws {
        let pair = UUID().uuidString
        try move(store, cash, -150, on: day, pair: pair)
        try move(store, loan, 150, on: day, pair: pair)
    }

    private func split(_ store: LocalStore) throws -> [Transaction] {
        try LocalQueries.withRepaymentSplit(
            store.database, try LocalQueries.readSettled(store.database, limit: 50)
        )
    }

    @Test("les intérêts et le capital font le prélèvement, pas plus")
    func theTwoHalvesMakeTheInstalment() throws {
        let (store, cash, _, loan) = try ledger()
        try instalment(store, cash, loan, on: dayString(monthsAgo: 1))

        let rows = try split(store)
        let shares = rows.compactMap(\.repaymentInterest)
        #expect(shares.count == 2)  // les deux jambes la portent
        let interest = try #require(shares.first)
        /*
         * 46,21 € — la première échéance d'un prêt de 6 000 € rendu en
         * quarante-huit fois cent cinquante, soit 9,24 % l'an.
         *
         * La colonne du compte annonce 12 % : c'est un TAEG, et un échéancier
         * n'amortit pas dessus. Le taux est donc résolu depuis le trio
         * capital / mensualité / durée, et ce chiffre le prouve — sur 12 % la
         * première échéance porterait soixante euros.
         */
        #expect(abs(interest - 46.21) < 0.02)
        #expect(150 - interest > interest)  // le capital pèse plus que les intérêts
    }

    @Test("la part d'intérêts décroît d'une échéance à la suivante")
    func interestFallsAlongTheSchedule() throws {
        let (store, cash, _, loan) = try ledger()
        for monthsAgo in [3, 2, 1] {
            try instalment(store, cash, loan, on: dayString(monthsAgo: monthsAgo))
        }

        let rows = try split(store)
        // Une jambe par date suffit : les deux portent la même part.
        let byDay = Dictionary(
            rows.compactMap { tx in tx.repaymentInterest.map { (tx.date, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        #expect(byDay.count == 3)
        let ordered = byDay.sorted { $0.key < $1.key }.map(\.value)
        #expect(ordered[0] > ordered[1])
        #expect(ordered[1] > ordered[2])
    }

    @Test("un virement entre deux comptes ne rembourse rien")
    func aPlainTransferCarriesNoInterest() throws {
        let (store, cash, savings, loan) = try ledger()
        let pair = UUID().uuidString
        try move(store, cash, -80, on: dayString(monthsAgo: 1), pair: pair)
        try move(store, savings, 80, on: dayString(monthsAgo: 1), pair: pair)
        try instalment(store, cash, loan, on: dayString(monthsAgo: 1))

        let rows = try split(store)
        #expect(rows.filter { abs($0.amount) == 80 }.allSatisfy { $0.repaymentInterest == nil })
        #expect(rows.compactMap(\.repaymentInterest).count == 2)
    }

    /*
     * Un mois sans prélèvement suivi d'un mois à deux ne doit rien décaler.
     *
     * Le rang se compte en lignes, pas en mois écoulés : c'est ce qui fait
     * qu'un rattrapage se lit comme deux échéances consécutives de
     * l'échéancier, et non comme un trou qui les renumérote.
     */
    @Test("un rattrapage prend les deux échéances qui suivent")
    func aCatchUpMonthTakesTwoRows() throws {
        let (store, cash, _, loan) = try ledger()
        try instalment(store, cash, loan, on: dayString(monthsAgo: 3))
        try instalment(store, cash, loan, on: dayString(monthsAgo: 1))
        try move(store, cash, -150, on: dayString(monthsAgo: 1), pair: "rattrapage")
        try move(store, loan, 150, on: dayString(monthsAgo: 1), pair: "rattrapage")

        let shares = Set(try split(store).compactMap(\.repaymentInterest))
        // Trois échéances distinctes, aucun doublon. Avec le rang qui
        // comptait les ex æquo, il n'y en avait que deux — 46,21 et 44,60,
        // soit les rangs un et trois, le deuxième jamais lu.
        #expect(shares.count == 3, "parts d'intérêts distinctes : \(shares.sorted())")
    }
}

/*
 * Une ligne livrée que le solde ne connaît pas encore.
 *
 * La banque écrit un virement entrant avant de le comptabiliser, et le nomme
 * alors d'après le compte d'arrivée — le libellé *est* le numéro de compte.
 * Défaire ce jour-là pour atteindre la veille retranchait une somme jamais
 * ajoutée, et toute l'histoire d'avant descendait d'un salaire entier.
 */
@Suite("Le salaire annoncé ne creuse plus le passé")
struct AnnouncedNotBookedTests {
    private static let iban = "FR7630001007941234567890185"

    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private func dayString(daysAgo: Int) -> String {
        let calendar = Calendar(identifier: .gregorian)
        let date = calendar.date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
        return Self.day.string(from: calendar.startOfDay(for: date))
    }

    /// Un compte courant qui porte son IBAN, et un solde relevé aujourd'hui —
    /// c'est ce relevé qui sert d'ancre à la remontée.
    private func ledger(balance: Double) throws -> (LocalStore, String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-announced-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let cash = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO accounts (id, name, kind, currency, current_balance, iban)
            VALUES (?, 'CCP', 'checking', 'EUR', ?, ?)
            """,
            [.text(cash), .real(balance), .text(Self.iban)]
        )
        try store.database.run(
            "INSERT INTO account_balances (account_id, day, balance) VALUES (?, ?, ?)",
            [.text(cash), .text(dayString(daysAgo: 0)), .real(balance)]
        )
        return (store, cash)
    }

    private func move(
        _ store: LocalStore, _ account: String, _ amount: Double, payee: String, on day: String
    ) throws {
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, is_pending)
            VALUES (?, ?, ?, ?, 'EUR', ?, 'x', 'manual', 'cleared', 0, 0)
            """,
            [
                .text(UUID().uuidString), .text(account), .text(day), .real(amount),
                .text(payee),
            ]
        )
    }

    private func series(_ store: LocalStore) throws -> [PatrimonyPoint] {
        let accounts = try LocalQueries.readAccounts(store.database)
        return try LocalQueries.netWorthSeries(store.database, accounts: accounts)
            .net.filter { $0.projected != true }
    }

    @Test("le jour d'avant ne perd pas un salaire que la banque n'a pas compté")
    func yesterdayKeepsItsLevel() throws {
        let (store, cash) = try ledger(balance: 1_200)
        try move(store, cash, -40, payee: "Boulangerie", on: dayString(daysAgo: 3))
        // Livrée aujourd'hui, nommée d'après le compte d'arrivée : pas comptée.
        try move(store, cash, 3_000, payee: "\(Self.iban) DUPONT", on: dayString(daysAgo: 0))

        let points = try series(store)
        let today = try #require(points.last)
        let yesterday = try #require(points.dropLast().last)
        #expect(abs(today.balance - 1_200) < 0.005)
        // Sans le correctif : 1 200 − 3 000 = −1 800, et la falaise.
        #expect(abs(yesterday.balance - 1_200) < 0.005)
    }

    @Test("une vieille ligne au même libellé reste défaite")
    func anOldOneIsStillUndone() throws {
        let (store, cash) = try ledger(balance: 1_200)
        /*
         * Une ligne plus vieille encore, pour qu'il y ait une veille à lire.
         *
         * La courbe part du premier mouvement du grand livre — elle n'invente
         * pas de jour avant lui, et une autre épreuve l'exige. Sans ce
         * mouvement-là, le trente-et-unième jour n'existait pas, et ce que
         * cette épreuve voulait voir n'avait nulle part où se voir. Dix euros
         * dix jours plus tôt ne changent rien aux deux niveaux vérifiés.
         */
        try move(store, cash, -10, payee: "Boulangerie", on: dayString(daysAgo: 40))
        // Trente jours : la banque l'a comptée depuis longtemps, et le solde
        // d'aujourd'hui la contient — la remontée doit la retrancher.
        try move(store, cash, 3_000, payee: "\(Self.iban) DUPONT", on: dayString(daysAgo: 30))

        let points = try series(store)
        let onTheDay = try #require(points.first { $0.date == dayString(daysAgo: 30) })
        let before = try #require(points.first { $0.date == dayString(daysAgo: 31) })
        #expect(abs(onTheDay.balance - 1_200) < 0.005)
        #expect(abs(before.balance - (1_200 - 3_000)) < 0.005)
    }

    @Test("un libellé qui n'est pas un numéro de compte ne change rien")
    func aNormalPayeeIsUndoneAsBefore() throws {
        let (store, cash) = try ledger(balance: 1_200)
        // De quoi avoir une veille : la courbe commence au premier mouvement.
        try move(store, cash, -10, payee: "Boulangerie", on: dayString(daysAgo: 10))
        try move(store, cash, 3_000, payee: "ACME PAIE OCTOBRE", on: dayString(daysAgo: 0))

        let points = try series(store)
        let yesterday = try #require(points.dropLast().last)
        #expect(abs(yesterday.balance - (1_200 - 3_000)) < 0.005)
    }

    private func forecast(_ store: LocalStore) throws -> [PatrimonyPoint] {
        let accounts = try LocalQueries.readAccounts(store.database)
        return try LocalQueries.netWorthSeries(store.database, accounts: accounts)
            .net.filter { $0.projected == true }
    }

    /// Un mois complet qui porte un mouvement, pour que la pente existe : sans
    /// lui la moyenne est nulle et la prévision ne rend aucun point.
    private func pastMonth(_ store: LocalStore, _ cash: String) throws {
        try move(store, cash, -600, payee: "Loyer", on: dayString(daysAgo: 45))
    }

    /*
     * Une paie le 1er, des dépenses qui la mangent : le relevé monte d'un coup
     * puis redescend, et le dernier point dépend du jour qu'on est.
     *
     * La paie ne doit PAS être mangée jusqu'au dernier euro. Les dents
     * étaient posées tous les 30 jours et pesées, elles, par mois civil :
     * selon la date du jour un mois attrapait quatre courses ou trois, et le
     * mois où il en attrapait exactement quatre valait zéro net — or une
     * prévision à pente nulle ne rend aucun point et les deux tests
     * tombaient, quelques jours par an, sans que rien ait changé dans le
     * code. Une paie qui laisse deux cents euros donne une pente que le
     * calendrier ne peut pas annuler.
     */
    private func sawtooth(_ store: LocalStore, _ cash: String) throws {
        for month in 0..<5 {
            try move(store, cash, 2_000, payee: "Paie", on: dayString(daysAgo: month * 30 + 28))
            for week in 0..<4 {
                try move(
                    store, cash, -450, payee: "Courses",
                    on: dayString(daysAgo: month * 30 + 28 - week * 7 - 1)
                )
            }
        }
    }

    @Test("la tendance passe au milieu des dents, pas sur leur crête")
    func trendSitsInsideTheCloud() throws {
        let (store, cash) = try ledger(balance: 1_200)
        try sawtooth(store, cash)

        let measured = try series(store)
        let ahead = try forecast(store)
        let start = try #require(ahead.first)
        let low = try #require(measured.map(\.balance).min())
        let high = try #require(measured.map(\.balance).max())

        // Accrochée au dernier relevé, la droite héritait du jour qu'on est :
        // un sommet le lendemain de la paie, un creux la veille.
        #expect(start.balance > low)
        #expect(start.balance < high)
    }

    @Test("une ligne livrée la veille ne déplace plus le départ du trait")
    func oneLateRowNoLongerMovesTheTrend() throws {
        let (plain, plainCash) = try ledger(balance: 1_200)
        try sawtooth(plain, plainCash)
        let (announced, announcedCash) = try ledger(balance: 1_200)
        try sawtooth(announced, announcedCash)
        try move(
            announced, announcedCash, 3_000,
            payee: "\(Self.iban) DUPONT", on: dayString(daysAgo: 0)
        )

        let before = try #require(try forecast(plain).first).balance
        let after = try #require(try forecast(announced).first).balance
        // Une moyenne sur six mois ne se laisse pas déplacer par un point :
        // trois mille euros livrés hier en bougent au plus quelques dizaines.
        #expect(abs(after - before) < 60)
    }
}

/*
 * Les palettes, vérifiées sur leur forme.
 *
 * `Florin.series` indexe `Palette.current.series[rang]` de 0 à 7 : une palette
 * ajoutée avec sept encres ne produit pas une couleur fade, elle fait tomber
 * le process au premier graphique. Pareil pour les sept fonds. Rien ici ne
 * juge le goût — seulement qu'un thème est complet.
 */
@Suite("Thèmes")
struct PaletteTests {
    @Test("chaque thème porte huit séries et sept fonds")
    func everyPaletteIsComplete() {
        for choice in FlorinPalette.allCases {
            let palette = choice.palette
            #expect(palette.series.count == 8, "\(choice.rawValue) : séries")
            #expect(palette.grounds.count == 7, "\(choice.rawValue) : fonds")
            #expect((0...1).contains(palette.ground), "\(choice.rawValue) : poids du fond")
        }
    }

    @Test("les thèmes plats éteignent le fond coloré")
    func flatThemesHaveNoColouredGround() {
        // Un voile violet très pâle reste un voile violet : le minimal se
        // joue sur zéro, pas sur « presque rien ».
        #expect(Palette.papier.ground == 0)
        // Éditorial non plus : sa maquette ne porte ni dégradé ni voile.
        #expect(Palette.editorial.ground == 0)
    }

    @Test("le thème choisi est celui qu'on relit")
    func theChoiceRoundTrips() {
        let before = FlorinPalette.selected
        defer { FlorinPalette.use(before) }
        for choice in FlorinPalette.allCases {
            FlorinPalette.use(choice)
            #expect(FlorinPalette.selected == choice)
            // Et la palette active suit, sans attendre un relancement.
            #expect(Palette.current.ground == choice.palette.ground)
        }
    }
}

/*
 * Le panier, et les deux arithmétiques qui l'ont fait mentir.
 *
 * Un libellé de caisse se replie en Swift et se range en SQL : si les deux
 * repliages divergent, la famille d'un article est perdue sans que rien ne
 * casse. Et un prix « qui a bougé » ne doit pas compter deux unités achetées
 * le même jour comme une évolution.
 */
@Suite("Le panier")
struct BasketTests {
    private func store() throws -> LocalStore {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-basket-\(UUID().uuidString).db")
        return try LocalStore(url: url)
    }

    private func day(_ back: Int) -> String {
        let date = Calendar(identifier: .gregorian)
            .date(byAdding: .day, value: -back, to: Date()) ?? Date()
        return LocalQueries.dayFormatter.string(from: date)
    }

    /// Deux achats du même article à deux dates, un troisième article, et un
    /// libellé que personne n'a encore fait lire.
    private func seeded() throws -> LocalStore {
        let store = try store()
        let account = UUID().uuidString, group = UUID().uuidString
        let category = UUID().uuidString
        let old = UUID().uuidString, new = UUID().uuidString
        try store.database.exec("""
        INSERT INTO category_groups (id, name, kind) VALUES ('\(group)', 'Dépenses', 'expense');
        INSERT INTO categories (id, group_id, name) VALUES ('\(category)', '\(group)', 'Courses');
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'Compte exemple', 'checking', 'EUR');
        INSERT INTO transactions (id, account_id, category_id, occurred_at, amount, currency, payee, source)
          VALUES ('\(old)', '\(account)', '\(category)', '\(day(40))', -30.00, 'EUR', 'Épicerie exemple', 'manual');
        INSERT INTO transactions (id, account_id, category_id, occurred_at, amount, currency, payee, source)
          VALUES ('\(new)', '\(account)', '\(category)', '\(day(2))', -24.00, 'EUR', 'Épicerie exemple', 'manual');
        INSERT INTO receipts (id, transaction_id, raw_text) VALUES ('r1', '\(old)', '');
        INSERT INTO receipts (id, transaction_id, raw_text) VALUES ('r2', '\(new)', '');
        INSERT INTO receipt_items (id, receipt_id, transaction_id, label, amount, line_no)
          VALUES ('i1', 'r1', '\(old)', 'CAFE MOULU 250', 4.00, 0);
        INSERT INTO receipt_items (id, receipt_id, transaction_id, label, amount, line_no)
          VALUES ('i2', 'r1', '\(old)', 'POLO FERM', 7.50, 1);
        INSERT INTO receipt_items (id, receipt_id, transaction_id, label, amount, line_no)
          VALUES ('i3', 'r2', '\(new)', 'CAFE MOULU 250', 5.00, 0);
        INSERT INTO receipt_items (id, receipt_id, transaction_id, label, amount, line_no)
          VALUES ('i4', 'r2', '\(new)', 'POLO FERM', 7.50, 1);
        INSERT INTO receipt_items (id, receipt_id, transaction_id, label, amount, line_no)
          VALUES ('i5', 'r2', '\(new)', 'SACHET INCONNU', 0.30, 2);
        """)
        // Les lectures, avec accents et casse de travers exprès : c'est le
        // repliage de `ProductNames.key` qui doit les rattraper.
        try ProductNames.remember(
            store: store, label: "café moulu 250",
            ProductNames.Reading(name: "café moulu", category: "café", family: "épicerie")
        )
        try ProductNames.remember(
            store: store, label: "POLO ferm",
            ProductNames.Reading(name: "poulet fermier", category: "poulet", family: "viande")
        )
        return store
    }

    @Test("une famille se compte même quand la caisse écrit sans accent")
    func familiesFoldLabels() throws {
        let basket = try LocalBasket.data(store: try seeded())
        #expect(basket.items == 5)
        #expect(basket.receipts == 2)
        #expect(basket.detailed == 24.30)
        // Épicerie : 4,00 + 5,00. Viande : 7,50 × 2. Et les 0,30 du libellé
        // que personne n'a fait lire tombent dans « à ranger », pas dans le
        // vide — sinon le total des familles ne ferait plus le détail.
        let byName = Dictionary(uniqueKeysWithValues: basket.families.map { ($0.name, $0.total) })
        #expect(byName["viande"] == 15.00)
        #expect(byName["épicerie"] == 9.00)
        #expect(byName[LocalBasket.unsortedFamily] == 0.30)
        #expect(basket.families.reduce(0) { $0 + $1.total } == basket.detailed)
    }

    @Test("un prix a bougé s'il a bougé entre deux jours, pas dans un panier")
    func priceMovesNeedTwoDays() throws {
        let basket = try LocalBasket.data(store: try seeded())
        // Le poulet est passé deux fois, au même prix : rien n'a bougé, et il
        // n'a rien à faire dans cette liste. Le café a pris 25 %.
        #expect(basket.movers.count == 1)
        #expect(basket.movers.first?.name == "café moulu")
        #expect(basket.movers.first?.first == 4.00)
        #expect(basket.movers.first?.last == 5.00)
        #expect(basket.products.first { $0.name == "poulet fermier" }?.count == 2)
    }

    @Test("la part des dépenses que les tickets expliquent")
    func coverage() throws {
        let basket = try LocalBasket.data(store: try seeded())
        // 54 € sortis, 24,30 € détaillés : l'écran doit pouvoir dire 45 %, pas
        // laisser croire que le panier est le budget.
        #expect(basket.spent == 54.00)
        #expect(Int((basket.coverage * 100).rounded()) == 45)
    }

    @Test("un remboursement ne fait pas deux totaux pour le même mois")
    func refundNetsTheSameWayEverywhere() throws {
        let store = try store()
        let account = UUID().uuidString, group = UUID().uuidString
        let category = UUID().uuidString
        try store.database.exec("""
        INSERT INTO category_groups (id, name, kind) VALUES ('\(group)', 'Dépenses', 'expense');
        INSERT INTO categories (id, group_id, name) VALUES ('\(category)', '\(group)', 'Courses');
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'Compte exemple', 'checking', 'EUR');
        INSERT INTO transactions (id, account_id, category_id, occurred_at, amount, currency, payee, source)
          VALUES ('\(UUID().uuidString)', '\(account)', '\(category)', '\(day(1))', -60.00, 'EUR', 'Magasin exemple', 'manual');
        INSERT INTO transactions (id, account_id, category_id, occurred_at, amount, currency, payee, source)
          VALUES ('\(UUID().uuidString)', '\(account)', '\(category)', '\(day(1))', 10.00, 'EUR', 'Magasin exemple', 'manual');
        """)
        let months = LocalAnalysis.recentMonths(12)
        let month = String(day(1).prefix(7))
        let shares = try LocalAnalysis.monthlyShares(store.database, months: months)
        let series = try LocalAnalysis.categorySeries(store.database, months: months)
        guard let index = months.firstIndex(of: month) else { return }
        let fromShares = (shares[month] ?? []).reduce(0) { $0 + $1.total }
        let fromSeries = series.categories.reduce(0) {
            $0 + ($1.monthly.indices.contains(index) ? $1.monthly[index] : 0)
        }
        // L'en-tête disait 60 et la phrase 50 : c'est le même mois.
        #expect(fromShares == 50.00)
        #expect(fromShares == fromSeries)
    }
}

/*
 * Revenir dans l'app : la même règle vue de deux côtés.
 *
 * Trop court et on efface le scroll de quelqu'un qui est sorti payer ; trop
 * permissif et on efface une saisie d'opération à moitié remplie.
 */
@Suite("Le retour dans l'app")
struct ColdReturnTests {
    @Test("une sortie courte ne remonte rien")
    func shortTripKeepsEverything() {
        #expect(ColdReturn.resets(afterAway: 20, sheetOpen: false) == false)
        #expect(ColdReturn.resets(afterAway: ColdReturn.staleAfter, sheetOpen: false) == false)
    }

    @Test("une longue absence rouvre sur l'accueil")
    func longTripResets() {
        #expect(ColdReturn.resets(afterAway: ColdReturn.staleAfter + 1, sheetOpen: false))
        #expect(ColdReturn.resets(afterAway: 8 * 3600, sheetOpen: false))
    }

    @Test("une feuille ouverte est un travail en cours, pas une vue périmée")
    func anOpenSheetIsNeverDiscarded() {
        #expect(ColdReturn.resets(afterAway: 8 * 3600, sheetOpen: true) == false)
    }
}

/*
 * Une journée ne s'ouvre qu'une fois.
 *
 * La requête trie sur le texte de l'horodatage, lu en TU ; l'écran groupe
 * sur la journée locale. Les deux ne tombent pas toujours d'accord, et le
 * découpage par tranches consécutives ouvrait alors un second
 * « Aujourd'hui » plus bas — deux sections de même identité, que SwiftUI
 * rend en blocs blancs et en sections fantômes.
 */
@MainActor
struct ActivityGroupingTests {
    private func row(_ payee: String, on day: String) -> Transaction {
        Transaction(
            id: UUID().uuidString, date: day, amount: -12.40, payee: payee, memo: nil,
            categoryName: nil, categoryEmoji: nil, accountName: "Compte courant",
            isTransfer: false, needsReview: false, isPending: false, isScheduled: false
        )
    }

    @Test("une journée qui revient plus bas rejoint son groupe, elle n'en ouvre pas un second")
    func oneGroupPerDay() {
        let rows = [
            row("Boulangerie du Parc", on: "2026-11-07"),
            row("Kiosque de la Gare", on: "2026-11-06"),
            // Celle-ci arrive après la veille, et appartient pourtant au 7.
            row("Café des Sports", on: "2026-11-07"),
            row("Épicerie Centrale", on: "2026-11-06"),
        ]

        let days = ActivityModel.grouped(rows, excluding: [])

        #expect(days.count == 2)
        #expect(days[0].rows.count == 2)
        #expect(days[1].rows.count == 2)
        // Le plus récent en tête, quel que soit l'ordre d'arrivée.
        #expect(days[0].day > days[1].day)
        #expect(days[0].rows.contains { $0.payee == "Café des Sports" })
    }

    /*
     * La première échéance d'un 4x tombe le jour de l'achat.
     *
     * Les quatre sortaient des journées en bloc : l'achat qu'on venait de
     * saisir disparaissait de l'écran, et le total du jour en annonçait une
     * mensualité de moins qu'il n'en coûtait.
     */
    @Test("l'échéance du jour reste dans sa journée, les suivantes se replient")
    func todaysInstalmentKeepsItsDay() {
        func instalment(on day: Date) -> Transaction {
            Transaction(
                id: UUID().uuidString,
                date: ISO8601DateFormatter().string(from: day),
                amount: -30.75, payee: "Compagnie Exemple", memo: nil,
                categoryName: nil, categoryEmoji: nil, accountName: "Compte courant",
                isTransfer: false, needsReview: false, isPending: true, isScheduled: true,
                instalmentPlanId: UUID().uuidString
            )
        }
        let calendar = Calendar(identifier: .gregorian)
        let today = instalment(on: Date())
        let later = instalment(on: calendar.date(byAdding: .month, value: 1, to: Date())!)

        #expect(today.isToCome == false)
        #expect(later.isToCome)
        // Et elle compte : une sortie de la journée n'est pas « attendue ».
        #expect(today.isAwaited == false)
    }

    @Test("ce qui est annoncé plus haut ne se compte pas aussi dans sa journée")
    func announcedStaysOut() {
        let folded = row("Abonnement Exemple", on: "2026-11-07")
        let days = ActivityModel.grouped(
            [folded, row("Boulangerie du Parc", on: "2026-11-07")],
            excluding: [folded.id]
        )

        #expect(days.count == 1)
        #expect(days[0].rows.count == 1)
        #expect(days[0].rows[0].payee == "Boulangerie du Parc")
    }
}

// MARK: - Ce qui était annoncé et qui est passé

/*
 * Une ligne hors de la file n'y revenait jamais.
 *
 * Un prélèvement que la banque annonce pour le 30 entre sans drapeau
 * « pending » : il est donc écrit avec `is_pending = 0`, et laissé hors de la
 * file de vérification parce que sa date n'est pas venue. Le jour où il passe
 * vraiment, la seule condition qui pouvait le ramener — « il était en
 * attente » — était fausse depuis le début et ne pouvait plus devenir vraie.
 * La ligne finissait classée sans avoir jamais été regardée, ni catégorisée.
 */
@Suite("Les prélèvements annoncés rejoignent la file")
struct AnnouncedArrivalsTests {
    private func ledger() throws -> (LocalStore, account: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-announced-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let account = UUID().uuidString
        try store.database.exec("""
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(account)', 'Compte courant', 'checking', 'EUR');
        """)
        return (store, account)
    }

    /// `announcedOn` est le jour où la banque a prévenu, `due` celui du débit.
    @discardableResult
    private func debit(
        _ store: LocalStore, on account: String,
        announcedOn: String, due: String, label: String
    ) throws -> String {
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, is_pending, created_at)
            VALUES (?, ?, ?, -12.40, 'EUR', ?, ?, 'enable_banking', 'cleared', 0, 0, ?)
            """,
            [
                .text(id), .text(account), .text(due), .text(label),
                .text(LocalLedger.normalize(label)), .text(announcedOn),
            ]
        )
        return id
    }

    private func needsReview(_ store: LocalStore, _ id: String) throws -> Bool {
        (try store.database.scalar(
            "SELECT needs_review FROM transactions WHERE id = ?", [.text(id)]
        )?.int ?? 0) == 1
    }

    @Test("annoncé avant sa date, passé depuis : il revient dans la file")
    func settledAnnouncedDebitRejoinsTheQueue() throws {
        let (store, account) = try ledger()
        let id = try debit(
            store, on: account, announcedOn: "2026-09-10", due: "2026-09-15",
            label: "PREL DE EXEMPLE SERVICES"
        )

        #expect(try BankingSync.enqueueAnnouncedArrivals(store: store) == 1)
        #expect(try needsReview(store, id))
    }

    @Test("un virement apparié le jour même n'est pas sans catégorie par accident")
    func sameDayRowIsLeftAlone() throws {
        let (store, account) = try ledger()
        let id = try debit(
            store, on: account, announcedOn: "2026-09-15", due: "2026-09-15",
            label: "VIREMENT VERS LIVRET EXEMPLE"
        )

        #expect(try BankingSync.enqueueAnnouncedArrivals(store: store) == 0)
        #expect(try needsReview(store, id) == false)
    }

    @Test("ce qui n'est pas encore passé attend son jour")
    func whatHasNotHappenedYetStaysOut() throws {
        let (store, account) = try ledger()
        let far = Calendar(identifier: .gregorian)
            .date(byAdding: .day, value: 30, to: Date()) ?? Date()
        let id = try debit(
            store, on: account, announcedOn: "2026-09-10",
            due: LocalQueries.dayFormatter.string(from: far),
            label: "PREL DE EXEMPLE SERVICES"
        )

        #expect(try BankingSync.enqueueAnnouncedArrivals(store: store) == 0)
        #expect(try needsReview(store, id) == false)
    }

    @Test("une seule fois : ce qu'on a choisi de laisser sans catégorie y reste")
    func itRunsOnlyOnce() throws {
        let (store, account) = try ledger()
        let id = try debit(
            store, on: account, announcedOn: "2026-09-10", due: "2026-09-15",
            label: "PREL DE EXEMPLE SERVICES"
        )
        #expect(try BankingSync.enqueueAnnouncedArrivals(store: store) == 1)

        // Vérifiée puis laissée sans catégorie : c'est une réponse, pas un oubli.
        try store.database.run(
            "UPDATE transactions SET needs_review = 0 WHERE id = ?", [.text(id)]
        )

        #expect(try BankingSync.enqueueAnnouncedArrivals(store: store) == 0)
        #expect(try needsReview(store, id) == false)
    }
}

// MARK: - Ce que le journal de synchro donne à lire

@Suite("La panne de la banque, dite en mots")
struct SyncFailureWordingTests {
    @Test("ASPSP_ERROR devient une phrase, pas un bloc de JSON")
    func bankOutageReadsAsASentence() {
        let body = """
            {"code":400,"message":"Error interacting with ASPSP",\
            "detail":"Unknown error","error":"ASPSP_ERROR"}
            """
        let said = EnableBanking.Failure.http(400, body).localizedDescription

        #expect(!said.contains("{"))
        #expect(!said.contains("ASPSP"))
        #expect(said.count < 120)
    }

    @Test("une panne qu'on n'a pas prévue reste brute plutôt que mal traduite")
    func anUnknownFailureStaysVerbatim() {
        let said = EnableBanking.Failure.http(503, "{\"error\":\"GATEWAY\"}")
            .localizedDescription

        #expect(said.contains("GATEWAY"))
    }
}

/*
 * Le report d'une enveloppe sur le mois suivant.
 *
 * L'arithmétique qui se casse sans rien dire : une somme qui bute sur zéro,
 * et dont la part butée doit ressortir ailleurs sous peine de disparaître.
 */
@Suite("Le report des enveloppes", .serialized)
struct CarryoverTests {
    private func freshStore() throws -> LocalStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("florin-carry-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        _ = try LocalBootstrap.run(on: store, locale: "fr_FR")
        return store
    }

    /// Une catégorie de dépense, son budget d'un mois, et une dépense dessus.
    private func plan(
        _ store: LocalStore, category: String, month: String,
        assigned: Double, spent: Double
    ) throws -> String {
        let db = store.database
        let existing = try db.scalar(
            "SELECT id FROM categories WHERE name = ?", [.text(category)]
        )?.string
        let id: String
        if let existing {
            id = existing
        } else {
            id = UUID().uuidString
            let group = try db.scalar(
                "SELECT id FROM category_groups WHERE kind = 'expense' LIMIT 1"
            )?.string ?? ""
            try db.run(
                """
                INSERT INTO categories (id, group_id, name, display_order, created_at)
                VALUES (?, ?, ?, 0, datetime('now'))
                """,
                [.text(id), .text(group), .text(category)]
            )
        }
        let year = Int(month.prefix(4)) ?? 0
        let no = Int(month.suffix(2)) ?? 0
        if assigned != 0 {
            try db.run(
                """
                INSERT INTO monthly_budgets (id, year, month, category_id, assigned, created_at)
                VALUES (?, ?, ?, ?, ?, datetime('now'))
                """,
                [.text(UUID().uuidString), .integer(Int64(year)),
                 .integer(Int64(no)), .text(id), .real(assigned)]
            )
        }
        if spent != 0 {
            /*
             * Un compte, sinon la clé étrangère refuse la ligne et la
             * dépense n'existe pas. Le départ d'une base neuve n'en crée
             * aucun : ces cinq épreuves échouaient toutes au même endroit,
             * et le report qu'elles décrivent n'était vérifié nulle part.
             */
            if try db.scalar("SELECT id FROM accounts LIMIT 1")?.string == nil {
                try db.run(
                    """
                    INSERT INTO accounts (id, name, kind, currency, created_at)
                    VALUES (?, 'Compte d''essai', 'checking', 'EUR', datetime('now'))
                    """,
                    [.text(UUID().uuidString)]
                )
            }
            let account = try db.scalar("SELECT id FROM accounts LIMIT 1")?.string ?? ""
            try db.run(
                """
                INSERT INTO transactions
                  (id, account_id, occurred_at, amount, currency, payee, category_id,
                   source, status, created_at, updated_at)
                VALUES (?, ?, ?, ?, 'EUR', 'ESSAI BOUTIQUE', ?, 'manual', 'cleared',
                        datetime('now'), datetime('now'))
                """,
                [.text(UUID().uuidString), .text(account),
                 .text("\(month)-05T10:00:00Z"), .real(-spent), .text(id)]
            )
        }
        return id
    }

    @Test("ce qui reste suit l'enveloppe au mois suivant")
    func surplusFollows() throws {
        let store = try freshStore()
        let id = try plan(store, category: "Essai report", month: "2026-01",
                          assigned: 60, spent: 20)
        let carried = try LocalPlan.carryover(store.database, before: "2026-02")
        #expect(carried.opening[id] == 40)
        #expect(carried.absorbed == 0)
    }

    /*
     * La règle qui compte : un dépassement ne condamne pas l'enveloppe.
     * Reporté en négatif, il la garderait rouge des mois durant pour un
     * débordement unique. Il est absorbé, et ressort à part.
     */
    @Test("un dépassement ne se reporte pas, il est absorbé")
    func overspendDoesNotFollow() throws {
        let store = try freshStore()
        let id = try plan(store, category: "Essai dépassement", month: "2026-01",
                          assigned: 50, spent: 80)
        let carried = try LocalPlan.carryover(store.database, before: "2026-02")
        #expect(carried.opening[id] == nil)
        #expect(carried.absorbed == 30)
    }

    /// Et il n'efface pas ce que les mois d'avant avaient mis de côté.
    @Test("le surplus d'avant amortit le dépassement d'après")
    func surplusAbsorbsTheOverspend() throws {
        let store = try freshStore()
        let id = try plan(store, category: "Essai coussin", month: "2026-01",
                          assigned: 100, spent: 10)
        _ = try plan(store, category: "Essai coussin", month: "2026-02",
                     assigned: 100, spent: 150)
        let carried = try LocalPlan.carryover(store.database, before: "2026-03")
        #expect(carried.opening[id] == 40)
        #expect(carried.absorbed == 0)
    }

    /*
     * Un dépassement se solde UNE FOIS, contre le mois qui suit.
     *
     * Cumulés depuis toujours, ils faisaient payer en novembre ce qui avait
     * déjà été payé en mai : le reste à répartir annonçait moins deux mille
     * trois cent quatre-vingt-seize euros là où six cent sept étaient
     * disponibles.
     */
    @Test("un vieux dépassement ne se repaie pas tous les mois")
    func onlyTheLastMonthSettles() throws {
        let store = try freshStore()
        _ = try plan(store, category: "Essai vieux", month: "2026-01",
                     assigned: 10, spent: 60)
        _ = try plan(store, category: "Essai vieux", month: "2026-02",
                     assigned: 10, spent: 10)
        // Le dépassement de janvier s'est soldé contre février ; mars ne le
        // revoit pas.
        let carried = try LocalPlan.carryover(store.database, before: "2026-03")
        #expect(carried.absorbed == 0)

        let february = try LocalPlan.carryover(store.database, before: "2026-02")
        #expect(february.absorbed == 50)
    }

    /*
     * Le report part du premier mois BUDGÉTÉ, pas de la première opération.
     * Une dépense d'avant n'avait pas d'enveloppe à vider ; la compter ferait
     * porter à la première enveloppe toute une vie de dépenses — sur le grand
     * livre réel, huit catégories sur dix-neuf ouvraient dans le rouge.
     */
    @Test("ce qui précède le premier budget ne compte pas")
    func spendingBeforeTheFirstBudgetIsIgnored() throws {
        let store = try freshStore()
        _ = try plan(store, category: "Essai passé", month: "2025-06",
                     assigned: 0, spent: 900)
        let id = try plan(store, category: "Essai passé", month: "2026-01",
                          assigned: 70, spent: 0)
        let carried = try LocalPlan.carryover(store.database, before: "2026-02")
        #expect(carried.opening[id] == 70)
        #expect(carried.absorbed == 0)
    }
}

/*
 * La couleur qu'on choisit pour une enveloppe.
 *
 * Deux index pour une même table — l'identifiant pour l'éditeur, le nom
 * replié pour les pastilles, qui ne reçoivent que lui. Tenir les deux
 * d'accord est la seule chose à vérifier : une couleur posée et introuvable
 * par son nom n'aurait l'air de rien, juste d'un réglage qui ne prend pas.
 */
@Suite("La couleur d'une catégorie")
struct CategoryTintTests {
    private func store() throws -> LocalStore {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-tint-\(UUID().uuidString).db")
        return try LocalStore(url: url)
    }

    private func tints(_ store: LocalStore) -> CategoryTints {
        let fresh = CategoryTints()
        fresh.ledger = store
        return fresh
    }

    private func category(_ store: LocalStore, named name: String) throws -> String {
        let group = UUID().uuidString
        try store.database.run(
            "INSERT INTO category_groups (id, name, kind, display_order) VALUES (?, ?, ?, 0)",
            [.text(group), .text("Essai"), .text("expense")]
        )
        return try LocalCategories.create(
            store: store, groupId: group, name: name, emoji: "🧾", isFixed: false
        )
    }

    @Test("une couleur posée se retrouve par le nom comme par l'identifiant")
    func writtenOnceFoundBothWays() throws {
        let store = try store()
        let id = try category(store, named: "Épicerie")
        let book = tints(store)

        #expect(book.slot(forId: id) == nil)
        #expect(book.color(forName: "Épicerie") == nil)

        book.set(3, forId: id)
        #expect(book.slot(forId: id) == 3)
        /*
         * Le rang, jamais la couleur : `Florin.series` rend un `Color`
         * dynamique neuf à chaque accès, donc deux teintes identiques ne
         * sont pas égales. L'épreuve écrite ainsi échouait sur du code juste.
         */
        #expect(book.slot(forName: "Épicerie") == 3)
        #expect(book.color(forName: "Épicerie") != nil)
        // La pastille reçoit le nom tel qu'il s'affiche, pas tel qu'il se
        // compare : la casse et les accents ne doivent pas la détacher.
        #expect(book.slot(forName: "epicerie") == 3)
    }

    @Test("l'automatique efface le choix")
    func clearingGoesBackToTheHash() throws {
        let store = try store()
        let id = try category(store, named: "Transports")
        let book = tints(store)

        book.set(5, forId: id)
        book.set(nil, forId: id)
        #expect(book.slot(forId: id) == nil)
        #expect(book.slot(forName: "Transports") == nil)
    }
}

/*
 * Le remboursement qu'on devine au montant.
 *
 * Il n'y a rien à lire dans « CREDIT CARTE BANCAIRE » : la banque nomme le
 * rail, jamais l'enseigne. Le seul indice est que la somme rendue est celle
 * qui a été payée — un indice qui ne vaut que s'il désigne UNE dépense.
 */
@Suite("Les remboursements devinés")
struct RefundMatchTests {
    private func store() throws -> LocalStore {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-refund-\(UUID().uuidString).db")
        return try LocalStore(url: url)
    }

    private func account(_ store: LocalStore, kind: String = "checking") throws -> String {
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO accounts (id, name, kind, currency, opening_balance, current_balance)
            VALUES (?, 'Courant', ?, 'EUR', 0, 0)
            """,
            [.text(id), .text(kind)]
        )
        return id
    }

    private func category(_ store: LocalStore, named name: String) throws -> String {
        let group = UUID().uuidString
        try store.database.run(
            "INSERT INTO category_groups (id, name, kind, display_order) VALUES (?, ?, ?, 0)",
            [.text(group), .text("Essai"), .text("expense")]
        )
        return try LocalCategories.create(
            store: store, groupId: group, name: name, emoji: "🧾", isFixed: false
        )
    }

    @discardableResult
    private func row(
        _ store: LocalStore, _ account: String, _ amount: Double, _ payee: String,
        daysAgo: Int, category: String? = nil, review: Bool = true
    ) throws -> String {
        let id = UUID().uuidString
        let day = LocalQueries.dayFormatter.string(
            from: Calendar(identifier: .gregorian)
                .date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
        )
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 category_id, source, status, needs_review, is_pending)
            VALUES (?, ?, ?, ?, 'EUR', ?, ?, ?, 'enable_banking', 'cleared', ?, 0)
            """,
            [
                .text(id), .text(account), .text(day), .real(amount), .text(payee),
                .text(payee.lowercased()),
                category.map { SQLiteValue.text($0) } ?? .null,
                .integer(review ? 1 : 0),
            ]
        )
        return id
    }

    private func linkOf(_ store: LocalStore, _ id: String) throws -> String? {
        try store.database.scalar(
            "SELECT reimburses_tx_id FROM transactions WHERE id = ?", [.text(id)]
        )?.string
    }

    /// Un proche qui rembourse tape un montant rond : 28 € pour 27,99. Le
    /// plafond au centime près écartait de la liste la seule dépense qu'on
    /// cherchait, et aucun autre chemin de l'app ne pose ce lien.
    @Test("un virement arrondi au-dessus propose quand même sa dépense")
    func roundedTransferStillListsItsExpense() throws {
        let store = try store()
        let account = try account(store)
        let expense = try row(store, account, -27.99, "Boutique", daysAgo: 6, review: false)
        try row(store, account, -4.20, "Café", daysAgo: 5, review: false)
        let credit = try row(store, account, 28.00, "VIREMENT RECU", daysAgo: 1)
        let income = LocalLedger.transaction(from: try #require(
            store.database.query("SELECT * FROM transactions WHERE id = ?", [.text(credit)]).first
        ))

        let listed = try LocalReimbursements.candidates(store: store, for: income, search: "")
        #expect(listed.contains { $0.id == expense })
        // Le garde tient toujours : on ne propose pas une addition de 4,20 €
        // pour un virement de 28 €.
        #expect(listed.count == 1)
    }

    /// Faire défiler, c'est reconnaître : trois mois suffisent. Taper un mot,
    /// c'est savoir — et ce qu'on ne retrouve pas en défilant est justement
    /// la dépense ancienne.
    @Test("chercher ouvre la fenêtre que le défilement garde à trois mois")
    func searchingReachesBeyondTheWindow() throws {
        let store = try store()
        let account = try account(store)
        let old = try row(store, account, -62.40, "Boutique", daysAgo: 200, review: false)
        let credit = try row(store, account, 62.40, "VIREMENT RECU", daysAgo: 1)
        let income = LocalLedger.transaction(from: try #require(
            store.database.query("SELECT * FROM transactions WHERE id = ?", [.text(credit)]).first
        ))

        let browsed = try LocalReimbursements.candidates(store: store, for: income, search: "")
        #expect(browsed.isEmpty)
        let searched = try LocalReimbursements.candidates(
            store: store, for: income, search: "boutique"
        )
        #expect(searched.map(\.id) == [old])
    }

    @Test("une seule dépense au même centime : le lien est posé, la catégorie suit")
    func singleMatchLinksAndFiles() throws {
        let store = try store()
        let account = try account(store)
        let shopping = try category(store, named: "Emplettes")
        let expense = try row(store, account, -23.60, "Boutique", daysAgo: 20,
                              category: shopping, review: false)
        let credit = try row(store, account, 23.60, "CREDIT CARTE BANCAIRE", daysAgo: 2)

        #expect(try LocalReimbursements.propose(store: store) == 1)
        #expect(try linkOf(store, credit) == expense)
        let filed = try store.database.scalar(
            "SELECT category_id FROM transactions WHERE id = ?", [.text(credit)]
        )?.string
        #expect(filed == shopping)
    }

    @Test("deux dépenses au même centime : on ne devine pas")
    func twoCandidatesLinkNothing() throws {
        let store = try store()
        let account = try account(store)
        try row(store, account, -12.00, "Boutique", daysAgo: 20, review: false)
        try row(store, account, -12.00, "Autre boutique", daysAgo: 9, review: false)
        let credit = try row(store, account, 12.00, "CREDIT CARTE BANCAIRE", daysAgo: 1)

        #expect(try LocalReimbursements.propose(store: store) == 0)
        #expect(try linkOf(store, credit) == nil)
    }

    /// Un achat d'il y a six mois n'est pas ce qu'on vous rend aujourd'hui, et
    /// un achat fait à la même somme un jour plus tard ne l'est pas non plus.
    @Test("hors de la fenêtre, le même montant ne dit rien")
    func oldExpenseIsNotARefund() throws {
        let store = try store()
        let account = try account(store)
        try row(store, account, -80.00, "Boutique", daysAgo: 200, review: false)
        let credit = try row(store, account, 80.00, "CREDIT CARTE BANCAIRE", daysAgo: 1)

        #expect(try LocalReimbursements.propose(store: store) == 0)
        #expect(try linkOf(store, credit) == nil)
    }

    /// Une rentrée qu'on a déjà approuvée est une décision prise : la deviner
    /// par-dessus reviendrait à la défaire.
    @Test("une rentrée déjà approuvée n'est pas reprise")
    func approvedIncomeIsLeftAlone() throws {
        let store = try store()
        let account = try account(store)
        try row(store, account, -15.50, "Boutique", daysAgo: 10, review: false)
        let credit = try row(store, account, 15.50, "CREDIT CARTE BANCAIRE",
                             daysAgo: 1, review: false)

        #expect(try LocalReimbursements.propose(store: store) == 0)
        #expect(try linkOf(store, credit) == nil)
    }

    /// Deux fois le même retour sur la même dépense serait deux fois le même
    /// argent rendu : la deuxième rentrée n'a plus de cible.
    @Test("une dépense déjà remboursée ne se rend pas deux fois")
    func anExpenseIsRefundedOnce() throws {
        let store = try store()
        let account = try account(store)
        try row(store, account, -9.90, "Boutique", daysAgo: 12, review: false)
        let first = try row(store, account, 9.90, "CREDIT CARTE BANCAIRE", daysAgo: 3)
        #expect(try LocalReimbursements.propose(store: store) == 1)
        #expect(try linkOf(store, first) != nil)

        let second = try row(store, account, 9.90, "CREDIT CARTE BANCAIRE", daysAgo: 1)
        #expect(try LocalReimbursements.propose(store: store) == 0)
        #expect(try linkOf(store, second) == nil)
    }
}

/*
 * Le nom d'un compte, tel que la banque le livre.
 *
 * Sous la norme française, le champ `name` porte le nom du TITULAIRE. Depuis
 * octobre 2026 la plupart des banques françaises le remplissent : une liste
 * de comptes qui le préfère affiche trois fois la même personne au lieu des
 * trois produits.
 */
@Suite("Le nom d'un compte bancaire")
struct AccountDisplayNameTests {
    private func details(name: String?, product: String?, iban: String?) throws
        -> AccountDetails
    {
        var fields: [String] = []
        if let name { fields.append("\"name\": \"\(name)\"") }
        if let product { fields.append("\"product\": \"\(product)\"") }
        if let iban { fields.append("\"account_id\": {\"iban\": \"\(iban)\"}") }
        fields.append("\"uid\": \"u1\"")
        fields.append("\"currency\": \"EUR\"")
        let json = "{\(fields.joined(separator: ", "))}"
        return try JSONDecoder().decode(
            AccountDetails.self, from: Data(json.utf8)
        )
    }

    @Test("le produit passe avant le nom du titulaire")
    func productWinsOverHolder() throws {
        let account = try details(name: "JEAN EXEMPLE", product: "Livret", iban: "FR7612345678901")
        #expect(account.displayName == "Livret")
    }

    @Test("sans produit, les quatre derniers chiffres plutôt que la personne")
    func ibanTailBeatsHolder() throws {
        let account = try details(name: "JEAN EXEMPLE", product: nil, iban: "FR7612345678901")
        #expect(account.displayName == "•••• 8901")
    }

    @Test("le nom reste le dernier recours")
    func nameIsTheLastResort() throws {
        let account = try details(name: "Compte commun", product: nil, iban: nil)
        #expect(account.displayName == "Compte commun")
    }
}

/*
 * Copier un paiement sans copier ce qui l'attache.
 *
 * Deux fois la même carte au même comptoir, ça arrive. La copie doit porter
 * le même paiement — compte, jour, montant, marchand, catégorie — et AUCUN
 * des liens qui désignent un partenaire unique : le numéro de la banque,
 * l'autre jambe d'un virement, la dépense qu'une rentrée rembourse,
 * l'échéancier. Chacun de ces liens, à deux lignes, fait un trio que rien ne
 * sait dénouer.
 */
@Suite("Dupliquer une transaction")
struct DuplicateTransactionTests {
    private func store() throws -> LocalStore {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-dup-\(UUID().uuidString).db")
        return try LocalStore(url: url)
    }

    private func account(_ store: LocalStore) throws -> String {
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO accounts (id, name, kind, currency, opening_balance, current_balance)
            VALUES (?, 'Courant', 'checking', 'EUR', 0, 0)
            """,
            [.text(id)]
        )
        return id
    }

    /// Une ligne venue de la banque, accrochée de partout.
    private func bankRow(_ store: LocalStore, _ account: String) throws -> String {
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee,
                 normalized_payee, bank_payee, memo, source, external_id,
                 status, is_pending, needs_review, transfer_pair_id,
                 reimburses_tx_id, instalment_plan_id, recurrence_key)
            VALUES (?, ?, '2026-03-04', -12.40, 'EUR', 'Boutique',
                    'boutique', 'CB BOUTIQUE 0304', 'deux cafés',
                    'enable_banking', 'ext-1', 'cleared', 1, 1,
                    'pair-1', 'exp-1', 'plan-1', 'cle-1')
            """,
            [.text(id), .text(account)]
        )
        return id
    }

    private func read(_ store: LocalStore, _ id: String) throws -> SQLiteRow {
        try #require(
            try store.database.query(
                "SELECT * FROM transactions WHERE id = ?", [.text(id)]
            ).first
        )
    }

    @Test("le paiement suit : compte, jour, montant, marchand, note")
    func thePaymentFollows() throws {
        let store = try store()
        let account = try account(store)
        let origin = try bankRow(store, account)

        let copy = try #require(try LocalLedger.duplicate(store: store, id: origin))
        #expect(copy != origin)

        let made = try read(store, copy)
        #expect(made.string("account_id") == account)
        #expect(made.string("occurred_at") == "2026-03-04")
        #expect(made.double("amount") == -12.40)
        #expect(made.string("payee") == "Boutique")
        #expect(made.string("memo") == "deux cafés")
        // Le libellé de la banque suit aussi : c'est lui qui porte le logo et
        // le renommage du marchand.
        #expect(made.string("bank_payee") == "CB BOUTIQUE 0304")
    }

    @Test("les liens à un seul partenaire ne suivent pas")
    func noLinkFollows() throws {
        let store = try store()
        let account = try account(store)
        let origin = try bankRow(store, account)
        let copy = try #require(try LocalLedger.duplicate(store: store, id: origin))

        let made = try read(store, copy)
        #expect(made.string("external_id") == nil)
        #expect(made.string("transfer_pair_id") == nil)
        #expect(made.string("instalment_plan_id") == nil)
        #expect(made.string("recurrence_key") == nil)
        // Et elle se présente pour ce qu'elle est : une saisie, déjà vue.
        #expect(made.string("source") == "manual")
        #expect(made.bool("needs_review") == false)
        #expect(made.bool("is_pending") == false)
    }

    @Test("le remboursement suit : une dépense peut être rendue en deux fois")
    func theRefundLinkFollows() throws {
        let store = try store()
        let account = try account(store)
        let origin = try bankRow(store, account)
        let copy = try #require(try LocalLedger.duplicate(store: store, id: origin))
        #expect(try read(store, copy).string("reimburses_tx_id") == "exp-1")
    }

    /*
     * Quinze euros rendus en deux fois : on écrit l'attente, on la duplique,
     * on corrige le montant. Comptabilisée d'office, la copie quittait la
     * section où se trouve son modèle — et sortait du champ de `settle`.
     */
    @Test("ce qui attend se copie en ligne qui attend")
    func theWaitFollows() throws {
        let store = try store()
        let account = try account(store)
        let origin = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee,
                 normalized_payee, memo, source, status, is_pending,
                 needs_review, reimburses_tx_id)
            VALUES (?, ?, '2026-03-04', 14.00, 'EUR', 'Le Comptoir', 'le comptoir',
                    'Remboursement attendu', 'ios_shortcut', 'scheduled', 1, 0,
                    'exp-1')
            """,
            [.text(origin), .text(account)]
        )
        let copy = try #require(try LocalLedger.duplicate(store: store, id: origin))

        let made = try read(store, copy)
        #expect(made.string("source") == "ios_shortcut")
        #expect(made.string("status") == "scheduled")
        #expect(made.bool("is_pending") == true)
        #expect(made.string("reimburses_tx_id") == "exp-1")
        #expect(made.double("amount") == 14.00)
    }

    @Test("le solde du compte tient compte de la copie")
    func theBalanceFollows() throws {
        let store = try store()
        let account = try account(store)
        let origin = try bankRow(store, account)
        try LocalLedger.duplicate(store: store, id: origin)

        let row = try #require(
            try store.database.query(
                "SELECT current_balance FROM accounts WHERE id = ?", [.text(account)]
            ).first
        )
        // Au centime, pas au bit : deux fois -12,40 ne fait pas -24,80 exact
        // en binaire.
        #expect(abs((row.double("current_balance") ?? 0) + 24.80) < 0.005)
    }

    @Test("une ligne supprimée ne se duplique pas")
    func aDeletedRowIsNotCopied() throws {
        let store = try store()
        let account = try account(store)
        let origin = try bankRow(store, account)
        try store.database.run(
            "UPDATE transactions SET deleted_at = datetime('now') WHERE id = ?", [.text(origin)]
        )
        #expect(try LocalLedger.duplicate(store: store, id: origin) == nil)
        let count = try store.database.query("SELECT count(*) AS n FROM transactions")
        #expect(count.first?.int("n") == 1)
    }
}

/*
 * Renommer une ligne sans perdre ce que la banque a écrit.
 *
 * Un don encaissé par un intermédiaire n'a sur le relevé que le nom de
 * l'intermédiaire. Renommer le MARCHAND renommerait toutes ses lignes ; on
 * change donc le bénéficiaire de cette ligne-là. Le libellé d'origine doit
 * survivre à ce changement, sinon plus rien ne rattache la ligne au relevé.
 */
@Suite("Le libellé de la banque sous le nom donné")
struct BankLabelTests {
    private func store() throws -> LocalStore {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-label-\(UUID().uuidString).db")
        return try LocalStore(url: url)
    }

    private func seed(_ store: LocalStore) throws -> String {
        let account = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO accounts (id, name, kind, currency, opening_balance, current_balance)
            VALUES (?, 'Courant', 'checking', 'EUR', 0, 0)
            """,
            [.text(account)]
        )
        let id = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee,
                 normalized_payee, bank_payee, source, external_id, status)
            VALUES (?, ?, '2026-03-04', 3.97, 'EUR', 'VIR INST RAIL SA',
                    'vir inst rail sa', 'VIR INST RAIL SA', 'enable_banking',
                    'ext-9', 'cleared')
            """,
            [.text(id), .text(account)]
        )
        return id
    }

    @Test("le bénéficiaire change, le libellé de la banque reste")
    func renamingOneRowKeepsTheBankLabel() throws {
        let store = try store()
        let id = try seed(store)
        try LocalLedger.patch(store: store, id: id, TxPatch(payee: "Mécénat"))

        let row = try #require(
            try store.database.query(
                "SELECT payee, bank_payee FROM transactions WHERE id = ?", [.text(id)]
            ).first
        )
        #expect(row.string("payee") == "Mécénat")
        #expect(row.string("bank_payee") == "VIR INST RAIL SA")
    }

    @Test("la liste rend les deux, pour que l'un s'affiche sous l'autre")
    func theListCarriesBoth() throws {
        let store = try store()
        let id = try seed(store)
        try LocalLedger.patch(store: store, id: id, TxPatch(payee: "Mécénat"))

        let found = try #require(
            try LocalQueries.readSettled(store.database, limit: 10).first { $0.id == id }
        )
        #expect(found.payee == "Mécénat")
        #expect(found.bankPayee == "VIR INST RAIL SA")
    }
}

/*
 * Qui a droit à « Dupliquer ».
 *
 * Le piège est dans le nom : une ligne `scheduled` n'est pas une ligne à
 * venir. Le Raccourci sans contact écrit ses paiements ainsi en attendant
 * que la banque publie les siens, et la garde posée sur ce drapeau retirait
 * l'action des seules lignes qui la demandent.
 */
@Suite("Ce qu'on peut avoir payé deux fois")
struct DuplicableRowTests {
    private func row(
        days: Double = 0,
        isTransfer: Bool = false,
        isScheduled: Bool = false,
        amount: Double = -20,
        kind: String? = nil
    ) -> Transaction {
        let when = ISO8601DateFormatter().string(
            from: Date().addingTimeInterval(days * 86_400)
        )
        return Transaction(
            id: "t1", date: when, amount: amount, payee: "Comptoir",
            memo: nil, categoryName: "Bars", categoryEmoji: nil, accountName: "CCP",
            isTransfer: isTransfer, needsReview: false,
            isPending: isScheduled, isScheduled: isScheduled,
            accountId: "a1", categoryId: "c1", instalmentPlanId: nil,
            accountKind: kind
        )
    }

    @Test("une tape sans contact du jour, pas encore passée en banque")
    func walletTapIsDuplicable() {
        #expect(row(isScheduled: true).isDuplicable)
    }

    @Test("une ligne ordinaire d'hier aussi")
    func settledRowIsDuplicable() {
        #expect(row(days: -1).isDuplicable)
    }

    @Test("ce qui n'a pas eu lieu ne se duplique pas")
    func futureRowIsNot() {
        #expect(!row(days: 3, isScheduled: true).isDuplicable)
    }

    @Test("un virement et une mensualité non plus : rien en face de la copie")
    func pairedRowsAreNot() {
        #expect(!row(isTransfer: true).isDuplicable)
        #expect(!row(amount: 120, kind: "loan").isDuplicable)
    }
}
