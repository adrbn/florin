import Foundation
import Testing
@testable import Florin

/*
 * Le compteur d'achats — voir `LocalPace`.
 *
 * Les dates sont calculées à partir du mois courant et jamais écrites en
 * dur : la requête interroge `date('now')`, et un test daté d'octobre
 * passait en octobre puis échouait en novembre. Le piège a déjà coûté deux
 * échecs rouges sur cette cible.
 */
// Sérialisé : l'enveloppe choisie vit dans `UserDefaults`, qui est partagé
// par tout le processus de test.
@Suite("Le rythme d'achats", .serialized)
struct PaceTests {
    // MARK: - Dates

    @Test("six mois en arrière, y compris par-dessus janvier")
    func monthArithmetic() {
        #expect(LocalPace.monthsBefore("2026-11", 6) == "2026-05")
        #expect(LocalPace.monthsBefore("2026-01", 6) == "2025-07")
        #expect(LocalPace.monthsBefore("2026-06", 6) == "2025-12")
        #expect(LocalPace.monthsBefore("2026-07", 1) == "2026-06")
    }

    // MARK: - Un grand livre de démonstration

    /// Un compte courant, un livret, un groupe de dépenses, une catégorie
    /// variable, une catégorie fixe et une enveloppe d'épargne.
    private struct Ledger {
        let store: LocalStore
        let ccp: String, savings: String
        let variable: String, fixed: String, goal: String
    }

    private func ledger() throws -> Ledger {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("florin-pace-\(UUID().uuidString).db")
        let store = try LocalStore(url: url)
        let expense = UUID().uuidString, income = UUID().uuidString
        let ccp = UUID().uuidString, savings = UUID().uuidString
        let variable = UUID().uuidString, fixed = UUID().uuidString, goal = UUID().uuidString
        try store.database.exec("""
        INSERT INTO category_groups (id, name, kind) VALUES ('\(expense)', 'Dépenses', 'expense');
        INSERT INTO category_groups (id, name, kind) VALUES ('\(income)', 'Revenus', 'income');
        INSERT INTO accounts (id, name, kind, currency) VALUES ('\(ccp)', 'CCP', 'checking', 'EUR');
        INSERT INTO accounts (id, name, kind, currency)
          VALUES ('\(savings)', 'PEA', 'broker_portfolio', 'EUR');
        INSERT INTO categories (id, group_id, name, is_fixed)
          VALUES ('\(variable)', '\(expense)', 'Repas', 0);
        INSERT INTO categories (id, group_id, name, is_fixed)
          VALUES ('\(fixed)', '\(expense)', 'Loyer', 1);
        INSERT INTO categories (id, group_id, name, is_fixed)
          VALUES ('\(goal)', '\(expense)', 'Investissements', 0);
        """)
        return Ledger(store: store, ccp: ccp, savings: savings,
                      variable: variable, fixed: fixed, goal: goal)
    }

    /// Le mois en cours, au format du schéma.
    private var month: String { String(LocalPace.today().prefix(7)) }

    private func spend(
        _ led: Ledger, _ amount: Double, _ category: String,
        day: Int = 2, month: String? = nil, account: String? = nil
    ) throws {
        let stamp = String(format: "%@-%02d", month ?? self.month, day)
        try led.store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review, category_id)
            VALUES (?, ?, ?, ?, 'EUR', 'Marchand', 'marchand', 'manual', 'cleared', 0, ?)
            """,
            [.text(UUID().uuidString), .text(account ?? led.ccp), .text(stamp),
             .real(amount), .text(category)]
        )
    }

    /// Les revenus et les charges viennent de `LeftToSpend`, pas de la base :
    /// le compteur les réutilise au lieu de redériver le salaire.
    private func lts(income: Double, fixed: Double) -> LeftToSpend {
        LeftToSpend(
            salaryCategoryName: "Salaires", monthIncome: income, monthSpent: 0,
            monthSpentFixed: fixed, expectedMonthlySpend: 0, expectedMonthlyFixed: fixed,
            expectedMonthlyRefunds: nil, monthRefunds: nil, savedThisMonthToDate: nil,
            savedPrevMonthToDate: nil, leftToSpend: 0, dailyAvgSpent: 0,
            dailyBudgetRemaining: nil, daysElapsed: 10, daysRemaining: 20
        )
    }

    // MARK: - Le plafond

    @Test("le plafond est ce que l'objectif d'épargne laisse tenir")
    func ceilingReservesTheGoal() throws {
        let led = try ledger()
        LocalPace.setSavingsCategory(nil)
        // Dix achats à 10 € : le panier du mois vaut 10 €.
        for day in 1...10 { try spend(led, -10, led.variable, day: day) }

        // 2 000 de revenu, 1 000 de charges : 1 000 € de marge, soit 100 achats.
        let open = try #require(try LocalPace.thisMonth(
            led.store.database, lts: lts(income: 2000, fixed: 1000)
        ))
        #expect(open.made == 10)
        #expect(open.ticket == 10)
        #expect(open.affordable == 100)
        #expect(!open.over)

        // La même marge, 500 € réservés : le plafond tombe de moitié.
        try budget(led, category: led.goal, assigned: 500)
        LocalPace.setSavingsCategory(led.goal)
        defer { LocalPace.setSavingsCategory(nil) }
        let reserved = try #require(try LocalPace.thisMonth(
            led.store.database, lts: lts(income: 2000, fixed: 1000)
        ))
        #expect(reserved.affordable == 50)
        #expect(reserved.savingsTarget == 500)
        #expect(reserved.hasTarget)
    }

    @Test("une charge fixe n'est pas un achat")
    func fixedCostsAreNotPurchases() throws {
        let led = try ledger()
        LocalPace.setSavingsCategory(nil)
        for day in 1...6 { try spend(led, -10, led.variable, day: day) }
        try spend(led, -900, led.fixed, day: 6)

        let pace = try #require(try LocalPace.thisMonth(
            led.store.database, lts: lts(income: 2000, fixed: 900)
        ))
        #expect(pace.made == 6, "le loyer ne compte pas comme une décision du mois")
        #expect(pace.ticket == 10, "ni dans le panier")
    }

    @Test("le dépassement se lit en achats, pas en euros")
    func overReadsInPurchases() throws {
        let led = try ledger()
        LocalPace.setSavingsCategory(nil)
        // 12 achats à 10 € pour une marge de 100 € : dix tenables.
        for day in 1...12 { try spend(led, -10, led.variable, day: day) }

        let pace = try #require(try LocalPace.thisMonth(
            led.store.database, lts: lts(income: 1100, fixed: 1000)
        ))
        #expect(pace.affordable == 10)
        #expect(pace.over)
        #expect(pace.remaining == -2, "deux achats de trop")
    }

    @Test("sous cinq achats, le mois emprunte le panier des six précédents")
    func youngMonthBorrowsTheTrailingBasket() throws {
        let led = try ledger()
        LocalPace.setSavingsCategory(nil)
        // Le mois dernier : vingt achats à 20 €.
        let previous = LocalPace.monthsBefore(month, 1)
        for day in 1...20 { try spend(led, -20, led.variable, day: day, month: previous) }
        // Ce mois-ci : deux achats seulement, à 5 € — trop peu pour décider.
        try spend(led, -5, led.variable, day: 1)
        try spend(led, -5, led.variable, day: 2)

        let pace = try #require(try LocalPace.thisMonth(
            led.store.database, lts: lts(income: 1200, fixed: 200)
        ))
        #expect(pace.made == 2)
        #expect(pace.ticket == 20, "le panier des mois complets, pas celui de deux achats")
        #expect(pace.affordable == 50, "1 000 € de marge à 20 € l'achat")
    }

    @Test("un grand livre sans historique ne propose pas de plafond")
    func noHistoryNoCeiling() throws {
        let led = try ledger()
        LocalPace.setSavingsCategory(nil)
        #expect(try LocalPace.thisMonth(
            led.store.database, lts: lts(income: 2000, fixed: 0)
        ) == nil)
    }

    // MARK: - L'épargne réellement versée

    @Test("l'épargne se lit à l'arrivée sur le compte, pas sur l'enveloppe")
    func savedIsReadOnTheAccount() throws {
        let led = try ledger()
        for day in 1...6 { try spend(led, -10, led.variable, day: day) }
        try budget(led, category: led.goal, assigned: 500)
        LocalPace.setSavingsCategory(led.goal)
        defer { LocalPace.setSavingsCategory(nil) }

        // Rien de catégorisé en « Investissements » : le virement part sans
        // catégorie, comme dans la vraie vie. Seule l'arrivée en témoigne.
        let before = try #require(try LocalPace.thisMonth(
            led.store.database, lts: lts(income: 2000, fixed: 1000)
        ))
        #expect(before.savedSoFar == 0)
        #expect(before.savingsTarget == 500, "l'objectif tient quand même")

        try led.store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 source, status, needs_review)
            VALUES (?, ?, ?, 500, 'EUR', 'Virement', 'virement', 'manual', 'cleared', 0)
            """,
            [.text(UUID().uuidString), .text(led.savings), .text("\(month)-06")]
        )
        let after = try #require(try LocalPace.thisMonth(
            led.store.database, lts: lts(income: 2000, fixed: 1000)
        ))
        #expect(after.savedSoFar == 500)
    }

    private func budget(_ led: Ledger, category: String, assigned: Double) throws {
        let today = LocalPace.today()
        try led.store.database.run(
            """
            INSERT INTO monthly_budgets (id, year, month, category_id, assigned, created_at)
            VALUES (?, ?, ?, ?, ?, datetime('now'))
            """,
            [.text(UUID().uuidString),
             .integer(Int64(today.prefix(4)) ?? 0),
             .integer(Int64(today.dropFirst(5).prefix(2)) ?? 0),
             .text(category), .real(assigned)]
        )
    }
}
