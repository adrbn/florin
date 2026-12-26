import Foundation

/*
 * Le rythme d'achats, et pourquoi il fallait le compter.
 *
 * Tout le reste de l'app mesure des euros, et une dérive de dépense ne se
 * fait pas forcément en euros. Un panier moyen stable avec un nombre
 * d'achats qui monte produit exactement la même perte qu'une hausse des
 * prix, sans qu'aucun montant n'ait l'air anormal.
 *
 * Une somme ne peut pas montrer ça : un gros total ressemble à un petit
 * total, en plus gros, et chaque ligne prise une par une est irréprochable
 * — c'est un déjeuner. Le mois est perdu en agrégat et innocent dans le
 * détail, et c'est exactement pourquoi personne ne le voit venir.
 *
 * D'où un compteur. Pas un budget de plus : la même contrainte, dite dans
 * l'unité où elle se décide. On n'arbitre pas « me reste-t-il 59 € par jour »
 * devant une caisse, on arbitre « est-ce que je le prends ».
 */
struct PurchasePace: Decodable, Sendable, Equatable {
    /// Achats variables déjà faits ce mois-ci.
    let made: Int
    /// Ce que le mois peut tenir sans entamer l'objectif d'épargne.
    let affordable: Int
    /// Le panier retenu pour la conversion.
    let ticket: Double
    /// L'objectif du mois, lu sur l'enveloppe choisie. 0 si aucune.
    let savingsTarget: Double
    /// Ce qui a réellement rejoint l'épargne ce mois-ci.
    let savedSoFar: Double

    var hasTarget: Bool { savingsTarget > 0 }
    var over: Bool { made > affordable }
    /// Négatif quand le rythme dépasse. Le nombre qu'on veut lire.
    var remaining: Int { affordable - made }
}

enum LocalPace {
    /// La catégorie que l'utilisateur a désignée comme son épargne.
    ///
    /// Un réglage plutôt qu'une devinette : « Investments », « Épargne » ou
    /// « PEA » sont des noms que lui seul connaît, et deviner sur le libellé
    /// aurait transformé un renommage en changement d'objectif silencieux.
    /// Le *montant*, lui, n'est pas un réglage de plus — c'est l'enveloppe
    /// du Plan, là où il l'écrit déjà tous les mois.
    static let categoryKey = "florin.savingsCategory"

    static var savingsCategoryId: String? {
        UserDefaults.standard.string(forKey: categoryKey).flatMap { $0.isEmpty ? nil : $0 }
    }

    static func setSavingsCategory(_ id: String?) {
        let defaults = UserDefaults.standard
        if let id, !id.isEmpty {
            defaults.set(id, forKey: categoryKey)
        } else {
            defaults.removeObject(forKey: categoryKey)
        }
    }

    /// La carte est visible par défaut : elle répond à la question qui a
    /// motivé sa construction. Le réglage existe pour pouvoir revenir en
    /// arrière sans réinstaller.
    static let shownKey = "florin.pace.hidden"
    static var isShown: Bool { !UserDefaults.standard.bool(forKey: shownKey) }
    static func setShown(_ on: Bool) { UserDefaults.standard.set(!on, forKey: shownKey) }

    /// En dessous de ce nombre d'achats, le mois n'a pas encore de panier à
    /// lui : la moyenne d'un ou deux achats dirait n'importe quoi.
    private static let minimumForOwnTicket = 5

    /*
     * Le plafond se recalcule à chaque lecture, avec le panier du mois en
     * cours dès qu'il y a de quoi le mesurer.
     *
     * Un panier figé sur six mois d'historique a été essayé d'abord et
     * rejeté : rejoué sur un grand livre réel il se trompait de verdict deux
     * mois sur dix-neuf, parce que le panier peut doubler d'un mois à
     * l'autre et que le plafond héritait alors du mois d'avant. Le panier
     * du mois le rend exact — en fin de mois, « trop d'achats » et
     * « trop dépensé » sont alors la même phrase, ce qui est le but : la
     * seconde est vraie et illisible, la première est vraie et actionnable.
     */
    static func thisMonth(_ db: SQLiteDatabase, lts: LeftToSpend) throws -> PurchasePace? {
        let month = String(Self.today().prefix(7))

        let current = try db.query(
            """
            SELECT count(*) AS n, coalesce(-sum(t.amount), 0) AS spend
            FROM transactions t
            JOIN categories c ON c.id = t.category_id
            JOIN category_groups g ON g.id = c.group_id
            WHERE t.deleted_at IS NULL AND t.status = 'cleared'
              AND g.kind = 'expense' AND c.is_fixed = 0
              AND substr(t.occurred_at, 1, 7) = ?
            """,
            [.text(month)]
        ).first
        let made = current?.int("n") ?? 0
        let spend = current?.double("spend") ?? 0

        let ticket: Double
        if made >= minimumForOwnTicket, spend > 0 {
            ticket = spend / Double(made)
        } else if let prior = try trailingTicket(db, before: month) {
            ticket = prior
        } else {
            // Rien à convertir : pas de carte plutôt qu'un plafond inventé.
            return nil
        }
        guard ticket > 0 else { return nil }

        let target = try savingsTarget(db)
        /*
         * Les charges fixes sortent avant la conversion, et ne sont pas
         * comptées comme des achats.
         *
         * Un loyer n'est pas un arbitrage : le compter dans le rythme ferait
         * basculer le compteur le 6 de chaque mois, pour une décision que
         * personne n'a prise ce mois-ci. `PaceBar` a déjà tranché pareil.
         */
        let fixed = lts.expectedMonthlyFixed ?? lts.monthSpentFixed
        let room = lts.monthIncome - fixed - target
        let affordable = room > 0 ? Int((room / ticket).rounded()) : 0

        return PurchasePace(
            made: made,
            affordable: affordable,
            ticket: round2(ticket),
            savingsTarget: round2(target),
            savedSoFar: round2(try saved(db, month: month))
        )
    }

    /// Le panier des six mois complets qui précèdent, pour un début de mois.
    private static func trailingTicket(_ db: SQLiteDatabase, before month: String) throws -> Double? {
        let row = try db.query(
            """
            SELECT count(*) AS n, coalesce(-sum(t.amount), 0) AS spend
            FROM transactions t
            JOIN categories c ON c.id = t.category_id
            JOIN category_groups g ON g.id = c.group_id
            WHERE t.deleted_at IS NULL AND t.status = 'cleared'
              AND g.kind = 'expense' AND c.is_fixed = 0
              AND substr(t.occurred_at, 1, 7) < ?
              AND substr(t.occurred_at, 1, 7) >= ?
            """,
            [.text(month), .text(Self.monthsBefore(month, 6))]
        ).first
        guard let row, let n = row.int("n"), n > 0, let spend = row.double("spend"), spend > 0
        else { return nil }
        return spend / Double(n)
    }

    /// Le montant que le Plan attribue ce mois-ci à l'enveloppe d'épargne.
    private static func savingsTarget(_ db: SQLiteDatabase) throws -> Double {
        guard let id = savingsCategoryId else { return 0 }
        let today = Self.today()
        let year = Int(today.prefix(4)) ?? 0
        let month = Int(today.dropFirst(5).prefix(2)) ?? 0
        return try db.scalar(
            "SELECT assigned FROM monthly_budgets WHERE year = ? AND month = ? AND category_id = ?",
            [.integer(Int64(year)), .integer(Int64(month)), .text(id)]
        )?.double ?? 0
    }

    /*
     * Ce qui a réellement rejoint l'épargne, lu sur les comptes et non sur
     * les catégories.
     *
     * Un virement vers le PEA part sans catégorie — c'est un mouvement entre
     * ses propres comptes, pas une dépense. Le lire sur l'enveloppe aurait
     * donc répondu zéro tous les mois, y compris ceux où les 500 € étaient
     * bel et bien partis. C'est l'arrivée qui fait foi.
     */
    private static func saved(_ db: SQLiteDatabase, month: String) throws -> Double {
        try db.scalar(
            """
            SELECT coalesce(sum(t.amount), 0)
            FROM transactions t
            JOIN accounts a ON a.id = t.account_id
            WHERE a.kind IN ('savings', 'broker_portfolio')
              AND a.is_archived = 0
              AND t.amount > 0 AND t.deleted_at IS NULL AND t.status = 'cleared'
              AND substr(t.occurred_at, 1, 7) = ?
            """,
            [.text(month)]
        )?.double ?? 0
    }

    // MARK: - Dates

    static func today() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: Date())
    }

    /// `"2026-11"` moins six mois, en restant sur la même représentation.
    static func monthsBefore(_ month: String, _ count: Int) -> String {
        let year = Int(month.prefix(4)) ?? 0
        let index = Int(month.suffix(2)) ?? 1
        let total = year * 12 + (index - 1) - count
        return String(format: "%04d-%02d", total / 12, total % 12 + 1)
    }

    private static func round2(_ value: Double) -> Double { (value * 100).rounded() / 100 }
}
