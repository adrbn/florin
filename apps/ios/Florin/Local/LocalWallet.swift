import Foundation

/// Payments recorded the moment a card is tapped, before the bank books them.
///
/// A Shortcuts automation on the Wallet "transaction" trigger hands Florin the
/// merchant and the amount at the till; the bank shows the same debit one to
/// three days later. In between, the money is spent and the ledger does not
/// know it. This writes the payment as an upcoming row, and lets the bank's
/// own row take its place when it lands.
///
/// The row is `scheduled` and pending: it shows under "upcoming" and in the
/// month's projection, but not in the balance. The balance of a synced account
/// is the bank's figure, and counting the payment there before the bank does
/// would have the next sync count it twice.
enum LocalWallet {
    /// The `source` these rows carry — what the reconciliation looks for.
    /// `ios_shortcut` has been in every schema's source list since the first
    /// migration, waiting for exactly this; Postgres rejects any other word,
    /// so mirroring the phone onto a server keeps these rows.
    static let source = "ios_shortcut"

    enum Failure: LocalizedError {
        case noStore
        case noAccount
        case serverMode
        case badAmount(String)
        /// Tout ce qu'on avait avancé est déjà revenu, ou déjà attendu.
        case nothingLeftToRefund

        var errorDescription: String? {
            switch self {
            case .noStore:
                Strings.device("v2.common.errorNoDatabase", "Florin n'a pas pu ouvrir sa base de données sur cet appareil.")
            case .noAccount:
                Strings.device("v2.wallet.noAccount", "Aucun compte courant dans Florin pour y ajouter ce paiement.")
            case .serverMode:
                Strings.device("v2.wallet.serverMode", "Florin affiche votre serveur : les paiements ne peuvent être ajoutés qu'aux comptes de cet appareil.")
            case .badAmount(let text):
                Strings.device("v2.wallet.badAmount", "Montant illisible : {amount}")
                    .replacingOccurrences(of: "{amount}", with: text)
            case .nothingLeftToRefund:
                Strings.device(
                    "v2.refund.nothingLeft",
                    "Cette dépense est déjà entièrement remboursée."
                )
            }
        }
    }

    /// What was recorded, for the automation's confirmation.
    struct Recorded {
        let payee: String
        let amount: Double
        let accountName: String
    }

    // MARK: - Recording

    /*
     * The amount as Wallet hands it over.
     *
     * The trigger's "Amount" arrives as text in the phone's own format —
     * "4,10 €", "€4.10", "1 234,56 €", sometimes with a narrow no-break space
     * as the thousands separator. A payment is always money leaving, so the
     * sign is ours to set.
     */
    static func parseAmount(_ text: String) -> Double? {
        /*
         * « quatorze euros quatre-vingt-dix-neuf » arrive en « 14 € 99 ».
         *
         * Dicté à Siri, un montant n'a pas toujours sa virgule : la monnaie
         * ou une simple espace tient la place du séparateur. Filtrer les
         * caractères non numériques recollait alors les deux groupes, et un
         * café de 14,99 € entrait à 1499 €.
         *
         * Deux groupes de chiffres dont le dernier en compte exactement DEUX,
         * sans virgule ni point ailleurs : ce sont des centimes. Un groupe de
         * milliers en compte toujours trois — « 1 234 € » ne peut pas se
         * confondre avec ça — donc la règle ne touche pas au format que
         * l'automatisation Wallet fournit, qui porte de toute façon sa
         * virgule.
         */
        if !text.contains(","), !text.contains(".") {
            let runs = text.split { !$0.isNumber }
            if runs.count == 2, runs[1].count == 2,
               let units = Double(runs[0]), let cents = Double(runs[1]) {
                let value = units + cents / 100
                return value > 0 ? (value * 100).rounded() / 100 : nil
            }
        }
        var cleaned = text.filter { $0.isNumber || $0 == "," || $0 == "." }
        guard !cleaned.isEmpty else { return nil }
        if let comma = cleaned.lastIndex(of: ","), let dot = cleaned.lastIndex(of: ".") {
            // Whichever comes last is the decimal separator.
            if comma > dot {
                cleaned = cleaned.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
            } else {
                cleaned = cleaned.replacingOccurrences(of: ",", with: "")
            }
        } else if cleaned.contains(",") {
            cleaned = cleaned.replacingOccurrences(of: ",", with: ".")
        }
        guard let value = Double(cleaned), value > 0 else { return nil }
        return (value * 100).rounded() / 100
    }

    /// The account a payment lands on when the shortcut does not say: the
    /// first current account, the way the accounts list orders them.
    static func defaultAccount(store: LocalStore) throws -> (id: String, name: String)? {
        let row = try store.database.query(
            """
            SELECT id, name FROM accounts
            WHERE is_archived = 0 AND kind = 'checking'
            ORDER BY display_order, name LIMIT 1
            """
        ).first
        guard let id = row?.string("id") else { return nil }
        return (id, row?.string("name") ?? "")
    }

    /// Deux tapes identiques chez le même marchand à moins de ça d'écart sont
    /// la même tape. Large devant l'écart entre les chemins — le fichier date
    /// à la minute, l'action à la seconde — et étroit devant deux achats
    /// réellement distincts.
    static let sameTapWindow: TimeInterval = 300

    @discardableResult
    static func record(
        store: LocalStore,
        amountText: String,
        merchant: String,
        card: String?,
        accountId: String?,
        on day: Date = Date()
    ) throws -> Recorded {
        guard let amount = parseAmount(amountText) else { throw Failure.badAmount(amountText) }

        let account: (id: String, name: String)
        if let accountId,
           let name = try store.database.scalar(
               "SELECT name FROM accounts WHERE id = ? AND is_archived = 0", [.text(accountId)]
           )?.string {
            account = (accountId, name)
        } else if let fallback = try defaultAccount(store: store) {
            account = fallback
        } else {
            throw Failure.noAccount
        }

        let payee = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = payee.isEmpty ? "Apple Pay" : payee
        let memo = card.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : "Apple Pay · \($0)" } ?? "Apple Pay"

        /*
         * The hour of the tap, not midnight.
         *
         * Wallet knows when the card was presented, and a payment recorded at
         * midnight throws that away. Every screen reads the day out of
         * `substr(occurred_at, 1, 10)`, so the date stays the local one —
         * hence the local wall clock under a Z rather than a true instant.
         * Nothing sorts on the hour (`LocalQueries.readTransactions` explains
         * why it cannot), but the ledger should not be made to forget it.
         */
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: day
        )
        let occurred = String(
            format: "%04d-%02d-%02dT%02d:%02d:%02dZ",
            parts.year!, parts.month!, parts.day!, parts.hour!, parts.minute!, parts.second!
        )

        /*
         * La même tape, déjà écrite par l'autre chemin.
         *
         * Trois chemins mènent ici — l'action de Raccourcis, la file reprise
         * au lancement, le fichier rattrapé — et ils décrivent tous la même
         * carte présentée une fois. Le filet n'existait que du côté du
         * fichier, qui interroge le grand livre avant d'écrire : l'ordre
         * habituel voulait que l'action passe la première et que le fichier
         * se taise. Quand l'app se rouvre pendant que l'automatisation court,
         * l'ordre s'inverse, et plus rien ne retenait l'action.
         *
         * La question se pose donc ici, où tout le monde passe, plutôt qu'à
         * une entrée sur trois.
         */
        if alreadyRecorded(store: store, amount: amount, payee: label, at: day) {
            return Recorded(payee: label, amount: amount, accountName: account.name)
        }

        try insertUpcoming(
            store: store, accountId: account.id, occurredAt: occurred,
            amount: -amount, payee: label, memo: memo, categoryId: nil
        )
        return Recorded(payee: label, amount: amount, accountName: account.name)
    }

    /*
     * Deux tapes identiques de ce côté-ci de la fenêtre sont une seule tape.
     *
     * Les lignes supprimées comptent : une opération que la banque a reprise
     * est précisément celle qu'il ne faut pas réécrire.
     *
     * La fenêtre absorbe l'écart entre les chemins — le fichier date à la
     * minute, l'action à la seconde — et reste étroite devant deux achats
     * réellement distincts. Deux cafés du même prix à cinq minutes d'écart
     * sont possibles ; le second est alors perdu ici, et revient par la ligne
     * de la banque, qui finit toujours par arriver.
     */
    static func alreadyRecorded(
        store: LocalStore, amount: Double, payee: String, at moment: Date
    ) -> Bool {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = .current
        stamp.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return alreadyRecorded(
            store: store, amount: amount, payee: payee, at: stamp.string(from: moment)
        )
    }

    /// La même question posée à une date déjà écrite — « 2026-10-19T10:00:00Z »
    /// comme le grand livre la garde, seconde comprise.
    static func alreadyRecorded(
        store: LocalStore, amount: Double, payee: String, at occurred: String
    ) -> Bool {
        let moment = occurred.prefix(19).replacingOccurrences(of: "T", with: " ")
        let name = payee.trimmingCharacters(in: .whitespacesAndNewlines)
        return (try? store.database.scalar(
            """
            SELECT 1 FROM transactions
            WHERE source = ? AND normalized_payee = ? AND abs(amount + ?) < 0.005
              AND abs(julianday(replace(substr(occurred_at, 1, 19), 'T', ' '))
                      - julianday(?)) * 86400.0 <= ?
            LIMIT 1
            """,
            [
                .text(source),
                .text(LocalLedger.normalize(name.isEmpty ? "Apple Pay" : name)),
                .real(amount), .text(String(moment)), .real(sameTapWindow),
            ]
        )) != nil
    }

    /*
     * The same row, entered by hand.
     *
     * The automation only fires when Wallet sees the payment, and Wallet sees
     * nothing without a connection — a card tapped in a shop with no signal
     * leaves no trace until the bank books it days later. Typed in from the
     * add sheet, the payment waits under "upcoming" and the bank's row takes
     * its place exactly as it would have for one recorded at the till.
     */
    static func recordUpcoming(store: LocalStore, _ tx: NewTransaction) throws {
        /*
         * Ici, « Ajouter » ajoute. Sans filet du même achat écrit deux fois,
         * et c'est voulu.
         *
         * Il y en a eu un, posé là parce que deux envois à dix-sept secondes
         * d'intervalle avaient donné deux fois le même sandwich. Il demandait
         * « la même somme chez le même marchand à moins de cinq minutes de la
         * date dite ». Or la date dite d'une saisie à la main est MIDI, une
         * constante par jour : la fenêtre valait la journée entière, et un
         * deuxième passage chez le même marchand au même prix — deux courses
         * de 1,50 € à l'Atac le même jour — était refusé en silence.
         *
         * Aucune colonne ne distingue le double envoi des deux courses : même
         * compte, même libellé, même montant, même jour. L'heure d'inscription
         * les séparerait de dix-sept secondes contre quelques minutes, mais
         * personne ne retape à la même vitesse qu'il corrige, et la fenêtre
         * qui sauve l'un refuse l'autre.
         *
         * Alors c'est au geste de trancher, pas à une requête : la feuille
         * refuse déjà le deuxième envoi d'une même présentation (`saving`), et
         * une ligne en trop se voit et s'efface. Le chemin de Wallet garde son
         * filet, lui : il inscrit la seconde de la tape, trois chemins mènent à
         * la même carte présentée une fois, et cinq minutes y sont vraiment
         * cinq minutes.
         */
        try insertUpcoming(
            store: store, accountId: tx.accountId, occurredAt: tx.occurredAt,
            amount: tx.amount, payee: tx.payee, memo: tx.memo,
            categoryId: tx.categoryId, instalmentPlanId: tx.instalmentPlanId,
            reimburses: tx.reimburses
        )
    }

    /*
     * L'argent qui revient, annoncé le jour où on l'apprend.
     *
     * Un remboursement n'arrive jamais sur le coup : le commerçant le lance
     * quand ça l'arrange, et entre l'instant où l'on sait qu'il vient et
     * celui où la banque le crédite il y a des jours. Jusqu'ici la seule
     * façon de l'inscrire était la feuille de saisie, où tout est à retaper —
     * le bénéficiaire, le montant, la catégorie — alors que la ligne de la
     * dépense les porte déjà toutes.
     *
     * La date est celle du jour, pas celle de la dépense : c'est aujourd'hui
     * qu'on attend l'argent. La catégorie est reprise, sans quoi le
     * remboursement d'une course ne viendrait pas s'annuler là où la course a
     * été comptée. Le libellé est repris tel quel, et c'est lui qui ramène le
     * logo, le nom donné et le site — ils sont attachés au marchand, pas à la
     * ligne.
     *
     * Écrite comme un paiement annoncé, et c'est tout l'intérêt : `settle`
     * sait déjà faire céder la place à la ligne de la banque, et sait déjà
     * qu'un crédit peut se poser sur un crédit comptabilisé jusqu'à quinze
     * jours *avant* lui (voir son commentaire). Un remboursement saisi ici
     * est donc apparié tout seul le jour où la banque le passe, sans
     * doublon et sans un mot de code en plus.
     *
     * Rien dans les chiffres ne bouge en attendant : soldes, marge, reste à
     * dépenser et taux d'épargne ne comptent que les lignes `cleared`. Un
     * remboursement qui n'arriverait jamais encombre « en prévision » et ne
     * ment sur rien.
     */
    static func recordRefund(
        store: LocalStore, of tx: Transaction, received: Bool = false
    ) throws {
        guard let accountId = tx.accountId else { throw Failure.noAccount }
        /*
         * L'attente DÉSIGNE sa dépense.
         *
         * Elle ne le faisait pas, et le lien est ce qui dit à la fiche qu'une
         * attente est déjà posée : sans lui, « Attendre un remboursement »
         * restait proposé sur une dépense où l'on venait de le taper, et deux
         * tapes écrivaient deux lignes. Le montant est celui de la dépense au
         * centime près, donc rien ne peut dépasser ce qui a été avancé.
         *
         * `settle` reporte déjà le lien sur la ligne de la banque le jour où
         * elle passe — voir son commentaire.
         */
        /*
         * Elle ne porte que ce qui RESTE à rendre.
         *
         * La phrase ci-dessus — « le montant est celui de la dépense, donc
         * rien ne peut dépasser ce qui a été avancé » — est fausse dès qu'une
         * partie est revenue. Deux articles commandés ensemble, un seul
         * renvoyé : l'enseigne crédite 41,45 € sur 60,30 €, et une attente du
         * montant ENTIER annonçait 101,75 € de retour sur un achat de 60,30 €.
         * Le Plan comptait de l'argent qui n'arriverait jamais.
         *
         * Tout ce qui pointe déjà vers la dépense est retiré, attendu comme
         * encaissé : les deux sont de l'argent qu'on ne peut pas attendre
         * deux fois. Et quand il ne reste rien, il n'y a rien à annoncer —
         * c'est un refus, pas une ligne de zéro.
         */
        let back = try store.database.query(
            """
            SELECT coalesce(sum(amount), 0) AS back FROM transactions
             WHERE reimburses_tx_id = ? AND deleted_at IS NULL
            """,
            [.text(tx.id)]
        ).first?.double("back") ?? 0
        // Arrondi au centime : 60,30 − 41,45 vaut 18,849999999999994 en
        // machine, et c'est ce nombre-là qui serait écrit au grand livre.
        let left = ((abs(tx.amount) - back) * 100).rounded() / 100
        guard left > 0.005 else { throw Failure.nothingLeftToRefund }
        try recordRefund(
            store: store, accountId: accountId, amount: left,
            payee: tx.payee, categoryId: tx.categoryId, of: tx.id, received: received
        )
    }

    /*
     * Ce qu'on attend d'un achat étalé : UNE ligne, pas une par mensualité.
     *
     * Un encaisseur rend l'achat, pas ses mensualités : deux attentes de
     * 10,00 € ne rencontrent jamais le crédit unique de 20,00 € qui arrive, et
     * la fiche resterait en attente de deux remboursements que personne ne
     * fera. L'attente porte donc la somme de ce qui a déjà été prélevé.
     *
     * Et elle ne désigne aucune échéance : elle les rembourse toutes, alors
     * que le lien dit « cette dépense-là ». Posée sur la dernière, la fiche
     * d'une mensualité de 35,00 € aurait annoncé 70,00 €.
     */
    /*
     * Attendu, ou déjà rendu — la différence tient dans ce seul drapeau.
     *
     * Une enseigne qui rembourse au comptoir ne se fait pas attendre : la
     * date est connue, c'est aujourd'hui, et la somme est à compter dans la
     * journée comme n'importe quelle entrée. Ce qui s'écrit alors n'est pas
     * une attente mais un fait, et le mot sur la ligne doit le dire —
     * « Remboursement », pas « Remboursement attendu ».
     *
     * Le reste ne change pas : la ligne garde `ios_shortcut`, donc le jour
     * où la banque publie le même crédit, `settle` les fond l'un dans
     * l'autre au lieu d'en laisser deux.
     */
    static func recordRefund(
        store: LocalStore, accountId: String, amount: Double,
        payee: String, categoryId: String?, of expense: String? = nil,
        received: Bool = false
    ) throws {
        let today = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())
            ?? Date()
        let note = received
            ? Strings.device("v2.refund.memoGot", "Remboursement")
            : Strings.device("v2.refund.memo", "Remboursement attendu")
        try insertUpcoming(
            store: store, accountId: accountId,
            occurredAt: ISO8601DateFormatter.florinNoFraction.string(from: today),
            amount: abs(amount), payee: payee, memo: note,
            categoryId: categoryId, reimburses: expense, received: received
        )
    }

    private static func insertUpcoming(
        store: LocalStore, accountId: String, occurredAt: String,
        amount: Double, payee: String, memo: String?, categoryId: String?,
        instalmentPlanId: String? = nil, reimburses: String? = nil,
        received: Bool = false
    ) throws {
        try store.database.run(
            """
            INSERT INTO transactions
                (id, account_id, occurred_at, amount, currency, payee, normalized_payee,
                 memo, category_id, source, instalment_plan_id, reimburses_tx_id,
                 status, is_pending, needs_review)
            VALUES (?, ?, ?, ?, 'EUR', ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
            """,
            [
                .text(UUID().uuidString), .text(accountId), .text(occurredAt),
                .real(amount), .text(payee), .text(LocalLedger.normalize(payee)),
                memo.map { .text($0) } ?? .null, categoryId.map { .text($0) } ?? .null,
                .text(source), instalmentPlanId.map { .text($0) } ?? .null,
                reimburses.map { .text($0) } ?? .null,
                .text(received ? "cleared" : "scheduled"), .integer(received ? 0 : 1),
            ]
        )
        // Filed from history straight away, so the upcoming row already says
        // what it is — the café it has been every other time.
        _ = try? LocalCategoriser.backfill(store: store)
    }

    // MARK: - Letting the bank's row take over

    /*
     * The bank's row replaces the one recorded at the till.
     *
     * Same account, same amount to the cent, dated from the day of the tap to
     * a week after it — card payments reach the statement in one to three
     * working days, and a weekend or a bank holiday stretches that. Never
     * before: the bank cannot book a payment that has not happened, and a
     * day's slack backwards would let yesterday's identical coffee settle
     * today's. Each
     * bank row settles at most one payment, the nearest in date, so two coffees
     * at the same price on two days are two coffees.
     *
     * If the payment was filed while it waited and the bank's row was not, the
     * category moves across: it is the same purchase.
     */
    /*
     * The merchant first, then the date.
     *
     * Day and amount alone cannot tell apart two card debits of the same
     * amount on the same day — a lunch and a bakery bill — and
     * whichever came first took the tap. So the taps are matched in two passes: first only to a bank
     * row whose label names the same shop, then, for the taps left over, to
     * the nearest row of that amount as before. A label rarely carries the
     * name Wallet shows, so the second pass is still most of the work; the
     * first is what stops it guessing wrong when it has a choice.
     *
     * A bank row still pending is enough: the tap is the same announcement,
     * and keeping both would list the payment twice under "en prévision".
    *
     * A refund is the exception to "never before".
     *
     * Money coming back is not a payment made at a till: the shop refunds when
     * it gets round to it, and the row is often typed in days later, from the
     * receipt or from noticing it. Its date is the day it was entered, not the
     * day the bank moved the money — which can be a week earlier, and was, so
     * the credit sat under "en prévision" for ever while the bank's own credit
     * stood beside it. A credit may therefore settle onto a bank row up to a
     * fortnight before it, and only in the pass where the labels name the same
     * shop.
     *
     * A debit has the same exception, one size down.
     *
     * "A payment cannot be booked before it is made" describes a tap written
     * the second it happens, and most are. Some are not: a transit operator
     * submits a day's rides a day or three later, so Wallet reveals the fare
     * — and the tap gets written — after the bank has already booked it. With
     * no room behind, those two can never meet, and both stay for good: a
     * fare booked on the 3rd beside its own tap dated the 4th, neither one
     * able to claim the other.
     *
     * Three days back, and only where the labels name the same shop. The
     * blind pass keeps none: with no name to agree on, the same amount a few
     * days earlier is a different coffee.
     */
    @discardableResult
    static func settle(store: LocalStore) throws -> Int {
        let pending = try store.database.query(
            """
            SELECT id, account_id, amount, payee, substr(occurred_at, 1, 10) AS day,
                   category_id, instalment_plan_id, memo, reimburses_tx_id
            FROM transactions
            WHERE source = ? AND deleted_at IS NULL
            ORDER BY occurred_at
            """,
            [.text(source)]
        )
        var claimed = Set<String>()
        var done = Set<String>()
        var settled = 0
        for byName in [true, false] {
            /*
             * La paire la plus proche d'abord, pas le premier venu.
             *
             * Chaque tape prenait, dans sa fenêtre, la ligne libre la plus
             * proche — en commençant par la plus ancienne des tapes. Un café
             * quotidien au même prix décalait alors tout le monde d'un cran :
             * la tape du 9 prenait la ligne du 13, celle du 13 la ligne du
             * 14, et la tape du 14 ne trouvait plus rien. Le décalage ne se
             * rattrape jamais, et l'orpheline reste « en prévision » à vie
             * en doublant une dépense déjà comptabilisée.
             *
             * Les paires possibles sont donc toutes constituées d'abord, puis
             * attribuées par écart croissant : la ligne du 13 revient à la
             * tape du 13, qui est à zéro jour, et non à celle du 9, qui est à
             * quatre. Ce qui reste sans partenaire est alors ce qui n'en a
             * réellement pas.
             */
            /*
             * Sans le nom pour corroborer, une semaine en avant est un pari.
             *
             * La banque date une ligne de carte au jour de l'achat — pas une
             * exception sur tout le grand livre — donc la ligne d'une tape est
             * à zéro jour, ou n'existe pas encore. Chercher jusqu'à sept jours
             * plus loin sans que le nom soit d'accord, c'était prendre la
             * ligne d'un achat qui n'avait pas encore été tapé : une tape d'un
             * café prenait un prélèvement d'assurance du même montant six
             * jours plus tard, et la tape du jour de ce prélèvement se
             * retrouvait orpheline à vie. L'erreur ne se voyait pas — elle se
             * voyait six jours plus loin, sur quelqu'un d'autre.
             *
             * Un jour reste, parce qu'une carte passée par un intermédiaire
             * est débitée le lendemain sous le nom de l'intermédiaire, et que
             * là le nom ne peut pas être d'accord. Au-delà, c'est au nom de
             * parler.
             */
            var pairs: [(tap: SQLiteRow, bank: SQLiteRow, drift: Double)] = []
            for row in pending {
                guard let id = row.string("id"), !done.contains(id),
                      let account = row.string("account_id"),
                      let amount = row.double("amount"), let day = row.string("day") else { continue }
                /*
                 * Une echeance n'a pas ete tapee : elle a ete calculee.
                 *
                 * Tout ce qui precede suppose une tape — ecrite a la caisse,
                 * donc datee du jour de l'achat, donc jamais avant la ligne de
                 * la banque. Une echeance de paiement en plusieurs fois n'est
                 * pas de cette nature : sa date a ete deduite d'un « le 4 de
                 * chaque mois » au moment ou le plan a ete saisi, et c'est
                 * l'encaisseur qui decide du jour reel. L'encaisseur a preleve
                 * la troisieme de quatre le 3 pour une echeance annoncee le 4 :
                 * un jour EN ARRIERE, que la fenetre aveugle n'autorise pas.
                 *
                 * L'echeance restait donc « en prevision » a cote du vrai
                 * debit, et le meme achat comptait deux fois.
                 *
                 * Quatre jours de part et d'autre, et un centime de jeu sur
                 * le montant — qui est predit lui aussi. Un achat de 79,61 en
                 * quatre fois ne se divise pas : le plan pose le centime qui
                 * reste sur une echeance, l'encaisseur le pose sur une autre,
                 * et 12,34 face a 12,33 ne se rencontraient jamais. La
                 * prevision partait a la poubelle au bout de quelques
                 * semaines et le vrai debit restait hors du plan, qui
                 * s'affichait « 0 sur 3 » en ayant deja ete paye une fois.
                 *
                 * Tout cela pour une echeance seulement : son montant vient
                 * d'un plan, et n'est pas celui d'un cafe quotidien. L'accord des noms ne
                 * peut pas servir ici — la ligne porte le nom de l'encaisseur
                 * (« PAIEUR »), jamais celui du marchand (« La Boutique »), et
                 * c'est precisement pour cela que le plan existe.
                 */
                let forecast = row.string("instalment_plan_id") != nil
                let candidates = try store.database.query(
                    """
                    SELECT id, category_id, normalized_payee, payee, memo,
                           abs(julianday(substr(occurred_at, 1, 10)) - julianday(?)) AS drift
                    FROM transactions
                    WHERE account_id = ? AND deleted_at IS NULL
                      AND source <> ? AND status = 'cleared'
                      AND abs(amount - ?) < ?
                      AND julianday(substr(occurred_at, 1, 10))
                          BETWEEN julianday(?) - ? AND julianday(?) + ?
                    ORDER BY abs(julianday(substr(occurred_at, 1, 10)) - julianday(?))
                    """,
                    [.text(day), .text(account), .text(source), .real(amount),
                     .real(forecast ? 0.015 : 0.005), .text(day),
                     .real(byName ? (amount > 0 ? 14 : 3) : (forecast ? 4 : 0)), .text(day),
                     /*
                      * Une attente de remboursement n'a pas d'échéance.
                      *
                      * Sa date est celle où on s'est mis à attendre, pas
                      * celle où l'enseigne rendra l'argent — personne ne la
                      * connaît. Lui opposer sept jours, c'était décider à
                      * l'avance qu'au-delà le crédit ne serait plus le sien :
                      * il arrivait seul, et l'attente restait à côté, le même
                      * argent compté deux fois. Elle guette donc jusqu'à ce
                      * qu'un crédit du même montant se présente, et c'est le
                      * NOM qui autorise cette patience — la passe aveugle, qui
                      * n'a que le montant, garde sa journée.
                      */
                     .real(byName ? (amount > 0 ? 3650 : 7) : (forecast ? 4 : 7)), .text(day)]
                )
                let tap = row.string("payee") ?? ""
                for candidate in candidates {
                    let drift = candidate.double("drift") ?? 99
                    if byName {
                        guard namesAgree(tap, candidate.string("normalized_payee") ?? "")
                        else { continue }
                    } else if drift > 1, !forecast,
                              !KnownMerchants.namesARail(candidate.string("payee") ?? ""),
                              !isMuteTransfer(candidate.string("payee") ?? "") {
                        /*
                         * L'encaisseur débite quand il veut, et sous son nom.
                         *
                         * La journée que garde la passe aveugle vient de la
                         * carte : la banque date une ligne de carte du jour de
                         * l'achat, et un jour de jeu suffisait pour
                         * l'intermédiaire qui débite le lendemain. PayPal ne
                         * tient pas ce calendrier — il prélève un à trois
                         * jours plus tard, un week-end allonge encore — et le
                         * nom ne peut pas rattraper le retard : le libellé
                         * porte « PAYPAL », ou le marchand tronqué à six
                         * lettres, jamais le nom qu'on a tapé. Une tape de
                         * billet de train payée par PayPal ne rencontrait donc
                         * jamais son débit, et le voyage comptait deux fois.
                         *
                         * Une semaine, mais pour ces libellés seulement —
                         * ceux dont on sait que le nom ne parlera pas. Pour
                         * les autres, sans nom pour corroborer, le même
                         * montant quelques jours plus tard reste un autre
                         * café.
                         *
                         * Et un VIREMENT dont le libellé ne dit rien.
                         *
                         * « VIREMENT INSTANTANE DEBIT » : ni nom, ni
                         * référence, rien à quoi un nom pourrait être
                         * d'accord. Un Wero noté à la seconde où on l'envoie
                         * est booké un à trois jours plus tard sous ce
                         * libellé-là — donc la passe des noms ne peut pas le
                         * prendre, et la passe aveugle le refusait au
                         * deuxième jour. La tape et le débit restaient côte à
                         * côte, et il fallait retaper le nom sur la ligne, à
                         * chaque envoi.
                         *
                         * `BankingSync` a déjà écrit cette leçon pour
                         * l'adoption — un libellé qui ne dit rien ne
                         * contredit rien — mais ce chemin-ci n'en savait
                         * rien : les tapes sont exclues de l'adoption
                         * exprès, c'est ici qu'elles se règlent.
                         *
                         * « Muet » tout court ne suffit PAS, et c'est tout
                         * l'objet de `isMuteTransfer`. Mesuré sur un grand
                         * livre réel : treize lignes bancaires sur six cent
                         * huit sont muettes au sens de `saysNothing`, et dix
                         * d'entre elles sont des achats par carte dont
                         * l'enseigne est trop courte ou abrégée pour compter
                         * comme un mot — « ACHAT CB TAC SRL », « ACHAT CB
                         * BAR 12 ». Les élargir à sept jours, c'était
                         * rouvrir exactement la faute décrite plus haut, sur
                         * dix lignes au lieu d'une. Seules les trois qui
                         * disent « virement » sans dire « achat » passent.
                         */
                        continue
                    }
                    pairs.append((row, candidate, drift))
                }
            }
            pairs.sort { $0.drift < $1.drift }

            for pair in pairs {
                let row = pair.tap, match = pair.bank
                guard let id = row.string("id"), !done.contains(id),
                      let bankId = match.string("id"), !claimed.contains(bankId),
                      !isAlreadySettling(store, bankId) else { continue }
                claimed.insert(bankId)
                done.insert(id)

                if match.string("category_id") == nil, let category = row.string("category_id") {
                    try store.database.run(
                        "UPDATE transactions SET category_id = ?, updated_at = datetime('now') WHERE id = ?",
                        [.text(category), .text(bankId)]
                    )
                }
                /*
                 * Le nom que vous avez donné passe aussi, et sa vignette.
                 *
                 * Une tape porte le nom du commerce ; la ligne de la banque
                 * porte « ACHAT CB … 23.10.26 EUR », qui ne se replie pas sur
                 * la même clé. Au moment où la banque comptabilise, le nom et
                 * le site disparaissaient donc de l'écran et il fallait les
                 * reposer à la main — sur une clé qui, elle non plus, ne
                 * vaudra que pour ce commerçant-là. La catégorie et
                 * l'échéancier passaient déjà : c'est le même achat, et son
                 * identité en fait partie.
                 *
                 * `DO NOTHING` : ce qui a déjà été décidé sur la clé de la
                 * banque est une décision, et ne se laisse pas écraser.
                 */
                let tapName = row.string("payee") ?? ""
                let bankName = match.string("payee") ?? ""
                /*
                 * Et quand la clé refuse le nom, il se pose sur la LIGNE.
                 *
                 * `adoptIdentity` a raison de ne pas écraser une identité
                 * déjà décidée : la clé d'un encaisseur (« paypal ») porte un
                 * nom qui vaut pour TOUS ses marchands, et la lui reprendre
                 * rebaptiserait d'un coup des virements qui n'ont rien à voir.
                 *
                 * Mais il s'arrêtait là, et le nom n'allait alors nulle part.
                 * La ligne restait sous « VIREMENT INSTANTANE DE PAYPAL
                 * 2611… » alors que la tape nommait le versant trois
                 * secondes plus tôt — et il fallait le réécrire à la main,
                 * chaque fois, pour un encaissement qui revient chaque semaine.
                 *
                 * Le nom descend donc d'un cran : pas l'identité de
                 * l'encaisseur, mais le libellé de CETTE ligne-là. Le libellé
                 * brut reste dessous dans `bank_payee` — l'un dit ce que
                 * c'était, l'autre d'où ça vient, comme pour la note.
                 */
                if try !adoptIdentity(store, tap: tapName, bank: bankName) {
                    try nameTheRow(store, id: bankId, tap: tapName, bank: bankName)
                }
                /*
                 * Et la note écrite à la main, qui est la seule irremplaçable.
                 *
                 * La catégorie, le nom, les tickets et l'échéancier passaient
                 * déjà ; la note, non. « rb resto Camille » disparaissait
                 * donc le jour où la banque comptabilisait — et c'est
                 * précisément ce que la ligne de la banque ne saura jamais
                 * dire, puisqu'elle n'a que « ACHAT CB … CARTE NO … ».
                 *
                 * Elle passe DEVANT le libellé de la banque, qui reste
                 * dessous : l'un dit ce que c'était, l'autre d'où ça vient.
                 */
                let note = (row.string("memo") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let bankLine = match.string("memo") ?? ""
                if !note.isEmpty, !bankLine.contains(note) {
                    try store.database.run(
                        """
                        UPDATE transactions SET memo = ?, updated_at = datetime('now')
                        WHERE id = ?
                        """,
                        [
                            .text(bankLine.isEmpty ? note : note + "\n" + bankLine),
                            .text(bankId),
                        ]
                    )
                }
                /*
                 * Et les tickets de caisse.
                 *
                 * Ils sont attachés à la ligne, par son identifiant. La tape
                 * étant retirée, un ticket resté sur elle n'est plus affiché
                 * nulle part : la photo est toujours en base, mais plus aucun
                 * écran n'y mène. Photographier un ticket revenait donc à le
                 * perdre le lendemain, quand la banque comptabilisait.
                 */
                try store.database.run(
                    "UPDATE receipts SET transaction_id = ? WHERE transaction_id = ?",
                    [.text(bankId), .text(id)]
                )
                // Et les lignes lues dessus : `receipt_items` garde sa propre
                // copie de l'opération — c'est par elle que la recherche
                // retrouve un article — et un ticket déplacé sans elles
                // revenait vide, « aucun article lu sur cette photo ».
                try store.database.run(
                    "UPDATE receipt_items SET transaction_id = ? WHERE transaction_id = ?",
                    [.text(bankId), .text(id)]
                )
                /*
                 * L'échéancier passe sur la ligne de la banque.
                 *
                 * Comme la catégorie, et pour la même raison : c'est le même
                 * achat. Sans ce transport, un paiement en quatre fois perdait
                 * une échéance à chaque prélèvement — le plan maigrissait au
                 * lieu de se remplir, et « 2 sur 4 payées » n'était pas
                 * calculable puisque les payées n'en faisaient plus partie.
                 */
                if let plan = row.string("instalment_plan_id") {
                    try store.database.run(
                        """
                        UPDATE transactions
                        SET instalment_plan_id = ?, updated_at = datetime('now')
                        WHERE id = ?
                        """,
                        [.text(plan), .text(bankId)]
                    )
                }
                /*
                 * Et le remboursement, dans les deux sens.
                 *
                 * Une rentree designe la depense qu'elle rembourse, par son
                 * identifiant. Les deux lignes finissent comptabilisees, et
                 * chacune laisse alors sa place a celle de la banque : le lien
                 * pointait sur une ligne effacee d'un cote, partait avec elle
                 * de l'autre. Il disparaissait donc tout seul le lendemain,
                 * sans que rien ne l'ait defait — « j'ai lie, et ca a saute ».
                 *
                 * Deux passes parce que la ligne retiree peut etre l'un ou
                 * l'autre bout : ce qui pointait sur elle pointe desormais sur
                 * la survivante, et ce vers quoi elle pointait la suit.
                 */
                try store.database.run(
                    """
                    UPDATE transactions
                    SET reimburses_tx_id = ?, updated_at = datetime('now')
                    WHERE reimburses_tx_id = ?
                    """,
                    [.text(bankId), .text(id)]
                )
                if let refunds = row.string("reimburses_tx_id") {
                    try store.database.run(
                        """
                        UPDATE transactions
                        SET reimburses_tx_id = ?, updated_at = datetime('now')
                        WHERE id = ? AND reimburses_tx_id IS NULL
                        """,
                        [.text(refunds), .text(bankId)]
                    )
                }
                // The link stays on the retired payment, so this bank row is never
                // offered to a second one on a later sync.
                try store.database.run(
                    """
                    UPDATE transactions
                    SET deleted_at = datetime('now'), merge_suggested_tx_id = ?
                    WHERE id = ?
                    """,
                    [.text(bankId), .text(id)]
                )
                settled += 1
            }
        }
        // Les noms et vignettes qu'on vient de faire passer : les tables sont
        // lues une fois et gardées, et une comptabilisation arrive aussi en
        // pleine session, après une synchro.
        if settled > 0 {
            MerchantNames.shared.invalidate()
            Task { @MainActor in MerchantLogos.shared.invalidate() }
        }
        try expireUnclaimed(store: store)
        return settled
    }

    /// Passé ce délai sans que la banque l'ait réclamée, une tape ne sera
    /// jamais comptabilisée. Large devant le temps que met une banque à
    /// écrire une ligne — un à trois jours, le week-end compris.
    static let unclaimedGrace: Double = 7

    /*
     * Un remboursement attendu ne se périme pas : il s'ANNONCE.
     *
     * Les sept jours ci-dessus mesurent ce qu'une banque met à écrire une
     * ligne pour un paiement déjà fait. Un remboursement n'est pas encore
     * décidé : l'enseigne rembourse quand le colis lui revient, le port sur
     * présentation du reçu, et trois semaines sont ordinaires. La ligne
     * attendue mourait donc avant l'argent — et comme elle est ce qui
     * RECONNAÎT le crédit quand il arrive, la supprimer revenait à garantir
     * que le vrai crédit arrive orphelin.
     *
     * Elle ne s'efface plus toute seule. Une attente qu'aucun crédit n'a
     * réclamée au bout d'un mois n'est pas une erreur à balayer, c'est une
     * question à poser : l'accueil le dit, et c'est à qui attend l'argent de
     * décider s'il relance ou s'il raye. Voir `lateRefundCount`.
     */
    static let lateRefundGrace: Double = 30

    /// Une rentrée attendue que la banque n'a pas encore passée. Écrit une
    /// fois : le badge de l'accueil compte ces lignes et le volet « en
    /// prévision » les montre, et deux critères finiraient par diverger.
    /// Rendu sur-le-champ, on éteint « en prévision » : une ligne reçue
    /// n'attend plus.
    static let awaitingRefund = """
        t.source = '\(source)' AND t.deleted_at IS NULL AND t.amount > 0
        AND t.merge_suggested_tx_id IS NULL AND t.is_pending = 1
        """

    /// Ce qui attend depuis plus d'un mois, et que personne n'a réclamé.
    static func lateRefundCount(_ db: SQLiteDatabase) throws -> Int {
        try db.scalar(
            """
            SELECT count(*) FROM transactions t
            WHERE \(awaitingRefund)
              AND julianday(substr(t.occurred_at, 1, 10)) <= julianday('now') - ?
            """,
            [.real(lateRefundGrace)]
        )?.int ?? 0
    }

    /*
     * Une tape que la banque n'a jamais réclamée.
     *
     * Une tape est une note provisoire : elle existe pour tenir la place
     * d'une ligne de relevé en attendant qu'elle arrive. Quand elle n'arrive
     * pas — l'automatisation a écrit deux fois, le paiement a été refusé, le
     * commerçant n'a pas encaissé — la note restait « en prévision » pour
     * toujours. Elle faussait le total du volet, et la seule issue était de
     * la balayer à la main, un travail de ménage que l'app devrait faire
     * elle-même.
     *
     * Le délai ne suffit pas à décider : un grand livre pas synchronisé
     * depuis deux semaines n'a rien reçu non plus, et retirer alors toutes
     * les tapes du mois serait une perte sèche. Ce qui décide, c'est que la
     * banque ait parlé APRÈS : s'il existe sur ce compte une ligne postérieure
     * à la tape plus le délai, alors le relevé a dépassé cette date et la
     * ligne attendue n'y était pas.
     *
     * La suppression est douce, comme celle qu'écrit `settle` : la tape reste
     * dans la base, et l'argent, lui, n'a jamais bougé.
     */
    @discardableResult
    static func expireUnclaimed(store: LocalStore) throws -> Int {
        let stale = try store.database.query(
            """
            SELECT t.id AS id FROM transactions t
            WHERE t.source = ? AND t.deleted_at IS NULL
              AND t.merge_suggested_tx_id IS NULL
              -- Une SORTIE seulement : voir `lateRefundGrace`, une attente
              -- de remboursement ne se périme pas, elle s'annonce.
              AND t.amount < 0
              AND julianday(substr(t.occurred_at, 1, 10)) <= julianday('now') - ?
              AND EXISTS (
                SELECT 1 FROM transactions b
                WHERE b.account_id = t.account_id AND b.deleted_at IS NULL
                  AND b.source <> ? AND b.status = 'cleared'
                  AND julianday(substr(b.occurred_at, 1, 10))
                      > julianday(substr(t.occurred_at, 1, 10)) + ?
              )
            """,
            [.text(source), .real(unclaimedGrace), .text(source), .real(unclaimedGrace)]
        )
        guard !stale.isEmpty else { return 0 }
        try store.database.transaction {
            for id in stale.compactMap({ $0.string("id") }) {
                try store.database.run(
                    """
                    UPDATE transactions
                    SET deleted_at = datetime('now'), updated_at = datetime('now')
                    WHERE id = ?
                    """,
                    [.text(id)]
                )
            }
        }
        return stale.count
    }

    /// Whether a bank label names the shop Wallet named: a word of four
    /// letters or more in common. "Le Comptoir" is in "ACHAT CB SARL LE
    /// COMPTOIR"; it is not in "ACHAT CB CHEZ ROSA".
    static func namesAgree(_ tap: String, _ label: String) -> Bool {
        LocalLedger.namesAgree(tap, label, whenUnsure: false)
    }

    /*
     * Card payments a bank sync took for its own rows.
     *
     * Until the sync learnt to leave taps to `settle`, it adopted them: the
     * bank's key moved onto the tap, which kept the name Wallet gave it and
     * the `scheduled` status — so a booked debit read "Prévu" for good, and
     * where two debits shared an amount the name could land on the wrong one.
     * Such a row is put back as `settle` would have left it: cleared, under
     * the bank's own label, which the key still carries when the bank gave no
     * stable reference ("<account>:<date>:<amount>:<label>").
     */
    @discardableResult
    static func repairAdopted(store: LocalStore) throws -> Int {
        let rows = try store.database.query(
            """
            SELECT id, external_id FROM transactions
            WHERE source = 'enable_banking' AND status = 'scheduled'
              AND is_pending = 0 AND deleted_at IS NULL
            """
        )
        for row in rows {
            guard let id = row.string("id") else { continue }
            if let label = bankLabel(inKey: row.string("external_id") ?? "") {
                try store.database.run(
                    """
                    UPDATE transactions
                    SET status = 'cleared', payee = ?, normalized_payee = ?, updated_at = datetime('now')
                    WHERE id = ?
                    """,
                    [.text(label), .text(LocalLedger.normalize(label)), .text(id)]
                )
            } else {
                try store.database.run(
                    "UPDATE transactions SET status = 'cleared', updated_at = datetime('now') WHERE id = ?",
                    [.text(id)]
                )
            }
        }
        return rows.count
    }

    /*
     * Les tickets restés sur une tape que la banque a remplacée.
     *
     * `settle` transportait la catégorie et l'échéancier, pas les tickets :
     * ceux d'avant sont attachés à une ligne retirée, donc invisibles. La
     * tape dit elle-même où elle est passée — `merge_suggested_tx_id` porte
     * la ligne qui l'a remplacée — et il suffit de suivre ce lien.
     *
     * Rien n'est écrasé : le ticket change de ligne, il ne change pas de
     * contenu, et une ligne de banque peut en porter plusieurs.
     */
    @discardableResult
    static func rehomeReceipts(store: LocalStore) throws -> Int {
        let strays = try store.database.query(
            """
            SELECT r.id AS id, t.merge_suggested_tx_id AS bank
            FROM receipts r JOIN transactions t ON t.id = r.transaction_id
            WHERE t.deleted_at IS NOT NULL AND t.merge_suggested_tx_id IS NOT NULL
              AND EXISTS (SELECT 1 FROM transactions b
                          WHERE b.id = t.merge_suggested_tx_id AND b.deleted_at IS NULL)
            """
        )
        if !strays.isEmpty {
            try store.database.transaction {
                for row in strays {
                    guard let id = row.string("id"), let bank = row.string("bank") else { continue }
                    try store.database.run(
                        "UPDATE receipts SET transaction_id = ? WHERE id = ?",
                        [.text(bank), .text(id)]
                    )
                }
            }
        }
        /*
         * Puis les lignes se recalent sur leur propre ticket.
         *
         * Un ticket déplacé laissait son détail sur l'ancienne ligne : la
         * photo revenait, les articles restaient introuvables, et l'écran
         * annonçait « aucun article lu sur cette photo » sur un ticket qui en
         * portait cinq. La vérité est dans `receipts`, donc on la redescend —
         * quel que soit le chemin qui a déplacé le ticket, et sans avoir à
         * s'en souvenir à chaque fois.
         */
        try store.database.run(
            """
            UPDATE receipt_items SET transaction_id =
                (SELECT r.transaction_id FROM receipts r WHERE r.id = receipt_id)
            WHERE transaction_id <>
                (SELECT r.transaction_id FROM receipts r WHERE r.id = receipt_id)
            """
        )
        return strays.count
    }

    /// The label at the end of a reference-less bank key, if that is its shape.
    static func bankLabel(inKey key: String) -> String? {
        let pattern = #"^[^:]+:\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z:-?[0-9.]+:(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let hit = regex.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)),
              let range = Range(hit.range(at: 1), in: key) else { return nil }
        let label = key[range].trimmingCharacters(in: .whitespaces)
        return label.isEmpty ? nil : label
    }

    /// A bank row that already replaced an earlier payment is not free to
    /// replace another.
    /*
     * Le nom de la boutique, rendu à la tape qui l'a déclenchée.
     *
     * Le pont entre les deux libellés d'un même commerce n'allait que dans un
     * sens. La tape porte ce que la caisse dicte — « Au Bon Pain Rive Est » —
     * et le relevé ce que la société encaisse — « ACHAT CB SOC BOULANG ».
     * Nommer la ligne du relevé « Au Bon Pain » valait pour tout l'historique
     * de ce côté-là, et pour rien du tout de l'autre : la tape suivante au
     * même comptoir réaffichait le libellé de la caisse, et celle d'après
     * aussi, indéfiniment. Le nom était donné, l'écran ne le montrait pas.
     *
     * Or la fusion est précisément la preuve qui manquait : ces deux libellés
     * désignent le même achat, donc le même commerce. Le nom traverse donc
     * dans les deux sens — mais seulement vers une clé qui n'a PAS de nom à
     * elle, parce qu'un nom donné est une décision et ne s'écrase pas.
     *
     * Avec une réserve, et elle est grosse. Un encaisseur comptabilise pour
     * tout le monde sous son nom à lui : « ACHAT CB PAYPAL .Paieme » a avalé,
     * sur ce grand livre, six tapes de six marchands différents. Prêter son
     * nom aux six les baptiserait tous du nom du rail — et un nom faux ne se
     * voit pas. Un libellé de rail ne prête donc son nom que s'il partage un
     * vrai mot avec la tape : c'est ce qui distingue « SumUp *PASTA E BASTA »,
     * qui nomme la pizzeria à travers le rail, de « PAYPAL .Paieme », qui ne
     * nomme que le rail. Le mot du rail lui-même ne compte pas, sinon toute
     * tape passant par PayPal se reconnaîtrait dans PayPal.
     */
    private static func lendBankName(
        _ store: LocalStore, tapKey: String, bankKey: String, bank: String
    ) throws {
        let own = (try? store.database.scalar(
            "SELECT display_name FROM payee_aliases WHERE match_key = ?", [.text(tapKey)]
        )?.string) ?? nil
        guard own == nil else { return }
        let given = (try? store.database.scalar(
            "SELECT display_name FROM payee_aliases WHERE match_key = ?", [.text(bankKey)]
        )?.string) ?? nil
        guard let given, !given.isEmpty else { return }
        guard !KnownMerchants.namesARail(bank) || namesTheSameShop(tapKey, bankKey) else { return }
        try store.database.run(
            """
            INSERT INTO payee_aliases (id, match_key, display_name) VALUES (?, ?, ?)
            ON CONFLICT(match_key) DO NOTHING
            """,
            [.text(UUID().uuidString), .text(tapKey), .text(given)]
        )
    }

    /// Un mot plein que les deux libellés ont en commun, le nom du rail mis à
    /// part — voir `lendBankName`.
    static func namesTheSameShop(_ a: String, _ b: String) -> Bool {
        func words(_ key: String) -> Set<String> {
            Set(KnownMerchants.normalize(key).split(separator: " ").map(String.init))
                .filter { $0.count >= 4 && !KnownMerchants.namesARail($0) }
        }
        return !words(a).isDisjoint(with: words(b))
    }

    /// Le nom et la vignette d'une tape, posés sur la clé de la ligne que la
    /// banque vient d'écrire. Voir l'appel, dans `settle`.
    /// `true` quand la clé de la banque porte désormais le nom de la tape —
    /// ou le portait déjà, ce qui revient au même pour l'écran.
    @discardableResult
    private static func adoptIdentity(_ store: LocalStore, tap: String, bank: String) throws -> Bool {
        let tapKey = MerchantNames.key(tap), bankKey = MerchantNames.key(bank)
        guard !tapKey.isEmpty else { return true }
        /*
         * Un libellé qui ne nomme personne n'a pas de clé — et c'est LÀ qu'il
         * faut nommer la ligne, pas renoncer.
         *
         * `MerchantNames.key` rend une clé vide pour « VIREMENT INSTANTANE
         * CREDIT » : les trois mots sont du rail, il ne reste personne.
         * C'est voulu — une clé commune renommerait d'un coup tous les
         * virements reçus. Mais ce code en concluait « rien à faire » et
         * rendait `true`, donc l'appelant ne posait pas non plus le nom sur
         * la LIGNE : le dernier recours ne se déclenchait jamais pour le seul
         * cas où il est indispensable.
         *
         * Vu sur cinq versements du même payeur : les quatre dont le relevé
         * nommait l'encaisseur (« … DE PAYPAL 1234… ») ont pris le nom de la
         * tape ; le cinquième, muet, est resté « Instantane Credit » alors
         * que la tape le nommait trois secondes plus tôt.
         *
         * Une clé vide n'est donc pas « déjà fait », c'est « impossible par
         * l'identité » : on rend `false`, et `nameTheRow` écrit le nom sur
         * la ligne en gardant le libellé brut dans `bank_payee`.
         */
        guard !bankKey.isEmpty else { return false }
        guard tapKey != bankKey else { return true }
        try lendBankName(store, tapKey: tapKey, bankKey: bankKey, bank: bank)
        // Le nom montré pour la tape : son renommage s'il en a un, sinon ce
        // qui a été tapé — c'est déjà un nom, pas une ligne de relevé.
        let shown = (try? store.database.scalar(
            "SELECT display_name FROM payee_aliases WHERE match_key = ?", [.text(tapKey)]
        )?.string) ?? nil
        let display = shown ?? tap.trimmingCharacters(in: .whitespaces)
        guard !display.isEmpty else { return true }
        try store.database.run(
            """
            INSERT INTO payee_aliases (id, match_key, display_name) VALUES (?, ?, ?)
            ON CONFLICT(match_key) DO NOTHING
            """,
            [.text(UUID().uuidString), .text(bankKey), .text(display)]
        )
        /*
         * Et la vignette ne part QUE si le nom est parti.
         *
         * Les deux `DO NOTHING` etaient independants, donc les deux pouvaient
         * se separer — et c'est sur la cle d'un encaisseur que ca arrive. Une
         * cle d'encaisseur porte un nom donne a la main (« Paiement en 4
         * fois »), parce qu'aucun de ses marchands n'a le droit de la nommer :
         * le nom etait donc refuse. La vignette, elle, trouvait la place
         * libre et passait. La cle de l'encaisseur se retrouvait sous le logo
         * d'UN de ses marchands, et toutes ses lignes avec — un billet
         * d'avion sous l'icone d'une boutique de cosmetiques.
         *
         * Le nom etait protege, la vignette ne l'etait pas, et c'est la
         * vignette qu'on regarde : un nom qui n'est pas le bon se lit, un
         * logo qui n'est pas le bon se croit. Les deux sont la meme identite
         * et passent ensemble, ou pas du tout.
         */
        let settled = (try? store.database.scalar(
            "SELECT display_name FROM payee_aliases WHERE match_key = ?", [.text(bankKey)]
        )?.string) ?? nil
        guard settled == display else { return false }
        try store.database.run(
            """
            INSERT INTO merchant_marks (match_key, domain, emoji, image)
            SELECT ?, domain, emoji, image FROM merchant_marks WHERE match_key = ?
            ON CONFLICT(match_key) DO NOTHING
            """,
            [.text(bankKey), .text(tapKey)]
        )
        /*
         * Et l'épingle, qui est le membre de l'identité posé le plus tôt.
         *
         * Elle est écrite À LA CAISSE, sous le nom dicté — le seul instant où
         * l'appareil est au bon endroit. Des heures plus tard la banque
         * comptabilise, la tape s'efface, et sa clé ne nomme plus personne :
         * l'épingle restait là, sur une identité morte, à zéro passage. Pire,
         * un nom mal entendu par Siri lui donnait un lieu à lui tout seul,
         * invisible depuis le commerçant qu'elle décrit.
         *
         * Le nom, la vignette et la catégorie passaient déjà. Elle passe avec
         * eux, et quitte la clé de la tape : deux points pour un seul endroit
         * se lisent comme deux endroits.
         */
        try store.database.run(
            """
            INSERT INTO merchant_places (match_key, lat, lon, accuracy, updated_at)
            SELECT ?, lat, lon, accuracy, updated_at
              FROM merchant_places WHERE match_key = ?
            ON CONFLICT(match_key) DO NOTHING
            """,
            [.text(bankKey), .text(tapKey)]
        )
        try store.database.run(
            "DELETE FROM merchant_places WHERE match_key = ?", [.text(tapKey)]
        )
        return true
    }

    /*
     * Le nom de la tape, posé sur la ligne de la banque elle-même.
     *
     * Dernier recours, quand l'identité ne peut pas le porter. Le libellé
     * brut est mis à l'abri dans `bank_payee` s'il n'y était pas déjà :
     * l'écran le montre sous le nom, et rien de ce que la banque a dit n'est
     * perdu.
     */
    private static func nameTheRow(
        _ store: LocalStore, id: String, tap: String, bank: String
    ) throws {
        let display = tap.trimmingCharacters(in: .whitespaces)
        guard !display.isEmpty, display != bank else { return }
        try store.database.run(
            """
            UPDATE transactions
               SET bank_payee = CASE
                     WHEN coalesce(bank_payee, '') = '' THEN payee ELSE bank_payee END,
                   payee = ?, normalized_payee = ?, updated_at = datetime('now')
             WHERE id = ?
            """,
            [.text(display), .text(LocalLedger.normalize(display)), .text(id)]
        )
    }

    /*
     * Un virement que la banque publie sans dire de qui ni vers qui.
     *
     * Deux conditions, et la seconde est celle qui compte. Le libellé ne doit
     * rien dire — `saysNothing`, les mots du rail et rien d'autre — ET il doit
     * dire « virement ». Sans ce second mot, la famille ramasse les achats par
     * carte dont l'enseigne ne compte pas comme un mot (trois lettres, un
     * point, une abréviation) : ceux-là sont datés du jour de l'achat par la
     * banque, donc la journée leur suffit, et leur accorder une semaine fait
     * prendre à une tape le débit de quelqu'un d'autre. « achat » ou « carte »
     * au libellé disqualifie donc, même muet.
     */
    static func isMuteTransfer(_ label: String) -> Bool {
        guard LocalLedger.saysNothing(label) else { return false }
        let words = Set(LocalLedger.normalize(label).split(separator: " "))
        return words.contains("virement")
            && words.isDisjoint(with: ["achat", "carte"])
    }

    private static func isAlreadySettling(_ store: LocalStore, _ bankId: String) -> Bool {
        (try? store.database.scalar(
            "SELECT 1 FROM transactions WHERE source = ? AND merge_suggested_tx_id = ? LIMIT 1",
            [.text(source), .text(bankId)]
        )) != nil
    }
}
