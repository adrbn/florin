import Foundation

/// The device's own copy of the ledger.
///
/// The app is a thin client today: every figure on every screen is computed on
/// a server and fetched over HTTP, so with no network there is nothing to show.
/// This is the first piece of the way out of that — a real database on the
/// phone, holding the same schema the desktop build already uses, so the
/// arithmetic can move here one query at a time and be checked against the
/// server's answer while both still exist.
///
/// It deliberately does not yet own anything. Nothing reads from it until a
/// ported query has been proved to agree with the live figures to the cent.
final class LocalStore {
    /*
     * Jamais un échec mis en cache.
     *
     * C'était `static let shared = try? LocalStore()` : une seule tentative
     * pour toute la vie du processus, et un `try?` qui jetait la raison.
     *
     * Or l'app se lance aussi sans personne devant elle — `BGAppRefreshTask`,
     * et surtout l'action Raccourcis qui enregistre un paiement juste après
     * le passage de la carte, téléphone verrouillé au fond d'une poche. À cet
     * instant la protection de données d'iOS refuse le fichier et l'ouverture
     * échoue. Le `nil` restait. L'écran ouvert une heure plus tard, déverrouillé,
     * retombait sur le même processus et le même `nil` : zéro compte, donc
     * l'onboarding par-dessus un grand livre intact, et un import de
     * sauvegarde qui repartait sans rien dire.
     *
     * Seule la réussite se garde : un échec est une tentative, pas un verdict.
     */
    static var shared: LocalStore? {
        lock.lock()
        defer { lock.unlock() }
        if let opened { return opened }
        do {
            let store = try LocalStore()
            opened = store
            lastFailure = nil
            return store
        } catch {
            lastFailure = error
            return nil
        }
    }

    /*
     * Le VRAI grand livre, même quand c'est la démonstration qui est à l'écran.
     *
     * Une carte présentée à la caisse est du vrai argent. Les trois chemins de
     * `LocalWallet` écrivaient dans `shared`, c'est-à-dire dans le fichier
     * AFFICHÉ : montrer l'app à quelqu'un pendant qu'on paie posait le
     * paiement dans le grand livre inventé — invisible dans le vrai, et
     * mélangé à de fausses lignes dans l'autre. Le mode démonstration décide
     * ce qu'on REGARDE, pas où l'argent s'écrit.
     *
     * Hors démonstration c'est `shared`, à l'identique. En démonstration c'est
     * une connexion neuve sur `florin.db`, ouverte pour l'occasion et pas
     * gardée : le cas est rare, et deux fichiers ouverts en permanence
     * seraient deux fois plus de choses à ne pas confondre. Elle n'est donc
     * lue qu'UNE fois par chemin — chaque lecture ouvre et migre.
     */
    static var realLedger: LocalStore? {
        guard LocalDemo.showcase else { return shared }
        return try? LocalStore(url: defaultURL(showcase: false))
    }

    /// Pourquoi la dernière ouverture a échoué — pour l'écran qui doit le dire
    /// plutôt que de faire comme s'il n'y avait rien.
    private(set) nonisolated(unsafe) static var lastFailure: Error?

    private nonisolated(unsafe) static var opened: LocalStore?
    private static let lock = NSLock()

    /// Oublie le fichier ouvert, pour que la prochaine lecture rouvre — le
    /// basculement du mode démonstration change le fichier sous l'app.
    static func forget() {
        lock.lock()
        defer { lock.unlock() }
        opened = nil
        lastFailure = nil
    }

    let database: SQLiteDatabase
    let url: URL

    init(url: URL? = nil) throws {
        let resolved = try url ?? Self.defaultURL()
        self.url = resolved
        database = try SQLiteDatabase(path: resolved.path)
        try migrate()
    }

    /*
     * Une seule connexion ouverte au lancement, pas deux.
     *
     * MESURÉ : la passe de lancement ouvrait la sienne par `LocalStore()` et
     * l'écran ouvrait la sienne par `shared` — ouverture plus migration deux
     * fois, environ 1,25 s chacune, et la seconde en concurrence d'écriture
     * avec la première. La passe publie donc la sienne : tout le monde lit la
     * même, et `shared` la trouve déjà faite.
     */
    static func adopt() throws -> LocalStore {
        lock.lock()
        defer { lock.unlock() }
        if let opened { return opened }
        let store = try LocalStore()
        opened = store
        lastFailure = nil
        return store
    }

    /// Application Support, not Documents.
    ///
    /// Documents is user-visible in Files and gets backed up as documents; a
    /// database is neither. Application Support is where a private store
    /// belongs, and it is the same choice the desktop build makes.
    private static func defaultURL(showcase: Bool = LocalDemo.showcase) throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let folder = base.appendingPathComponent("Florin", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        /*
          * Deux grands livres, jamais mélangés.
          *
          * Le mode démonstration ne remplit pas le vrai fichier de fausses
          * lignes pour les retirer ensuite : il en OUVRE un autre. Montrer
          * l'app à quelqu'un ne doit pas pouvoir toucher à l'argent de
          * personne, et le retrait des lignes inventées passait par un
          * `DELETE FROM` sur toutes les tables — à une condition près, c'est
          * l'effacement du grand livre.
          */
         var file = folder.appendingPathComponent(
             showcase ? "florin-demo.db" : "florin.db"
         )
        /*
         * Backed up. The reasoning that excluded it has expired.
         *
         * It was excluded because a WAL database restored mid-write is corrupt,
         * and because this one was "a local projection of a ledger that is
         * either on the user's server or re-derivable from their bank". That
         * second clause is what justified the trade, and it is no longer true:
         * this ledger now holds accounts, transactions, transfers, categories
         * and budgets that exist nowhere else. Losing the phone would lose them
         * outright.
         *
         * The corruption risk is real and is answered where it arises — the
         * write-ahead log is checkpointed when the app leaves the foreground,
         * so what a backup captures is a settled file rather than a database
         * caught mid-sentence. Apple asks that regenerable caches stay out of
         * backups; a person's own ledger is the opposite of regenerable.
         */
        var values = URLResourceValues()
        // Le grand livre inventé ne vaut pas la peine d'être sauvegardé : il
        // se régénère en une seconde à partir de sa graine.
        values.isExcludedFromBackup = showcase
        try? file.setResourceValues(values)
        return file
    }

    private func migrate() throws {
        try database.exec(LocalSchema.ddl)
        try addBankPayee()
        /*
         * Une image choisie à la main pour un marchand.
         *
         * Le site d'un petit commerçant n'a souvent pas d'icône — ou pas de
         * site du tout — et l'emoji ne fait pas toujours l'affaire. Même
         * raison que `bank_payee` pour l'`ALTER` : un grand livre déjà créé
         * ne gagne pas une colonne par `CREATE TABLE IF NOT EXISTS`.
         */
        try addColumn("merchant_marks", "image", "BLOB")
        /*
         * La date à laquelle la banque a comptabilisé, distincte de celle
         * qu'elle avait annoncée.
         *
         * Enable Banking envoie trois dates — `booking_date`, `transaction_date`,
         * `value_date` — et le grand livre n'en gardait qu'une, la première
         * non nulle. Or c'est justement la présence de `booking_date` qui
         * sépare une opération passée d'une opération promise. On la garde
         * telle quelle : vide tant que la banque n'a rien comptabilisé.
         */
        try addColumn("transactions", "booked_at", "TEXT")
        /*
         * L'échéancier auquel une échéance appartient.
         *
         * Les échéances d'un achat en plusieurs fois s'écrivaient comme des
         * opérations à venir ordinaires, et rien ne les en distinguait : une
         * seule chose les reliait, un mémo traduit « En 4 fois (1/4) », qu'on
         * ne va pas se mettre à relire pour construire un écran.
         *
         * Un même identifiant sur les N lignes suffit, et se contente d'être
         * vide partout ailleurs — les opérations déjà écrites restent donc
         * exactement ce qu'elles étaient.
         */
        try addColumn("transactions", "instalment_plan_id", "TEXT")
        /*
         * Ce qu'une rentrée rembourse.
         *
         * Une dépense partagée revient en deux morceaux : la dépense entière
         * d'un côté, ce qu'on vous rend de l'autre, et rien ne dit que les
         * deux lignes parlent de la même soirée. Le lien est porté par la
         * RENTRÉE et désigne la dépense : une addition peut être remboursée
         * par trois personnes, l'inverse n'arrive pas.
         *
         * Il ne déplace pas un centime. Ranger le remboursement dans la
         * catégorie de la dépense suffit déjà à ce que le poste se solde net
         * — c'est ce que le lien propose de faire, pas ce qu'il calcule.
         */
        try addColumn("transactions", "reimburses_tx_id", "TEXT")
        /*
         * Le prix d'achat, que les échéances ne disent pas.
         *
         * Un achat de 100 € en 3 fois avec 2 € de frais entre au grand livre
         * comme trois lignes de 34 € : le prix affiché en magasin n'y figure
         * nulle part, et les 2 € de frais sont donc irrécupérables une fois la
         * sheet fermée. Or c'est le seul chiffre qui dise ce que la facilité
         * de paiement coûte vraiment (voir `LocalInstalments.annualRate`).
         *
         * Une table à part plutôt qu'une colonne sur les lignes : le prix est
         * un fait de l'échéancier, pas de chacune de ses échéances, et le
         * rapprochement bancaire retire les lignes une par une — celle qui
         * aurait porté le prix finirait par disparaître. Table propre à
         * l'appareil, comme l'échéancier lui-même : le serveur n'a pas cette
         * notion, donc elle ne figure pas dans `LocalSchema`, qui est le
         * schéma de `db-sqlite` tel quel.
         */
        try database.exec(
            """
            CREATE TABLE IF NOT EXISTS instalment_plans (
                id TEXT PRIMARY KEY,
                purchase REAL NOT NULL,
                purchased_on TEXT NOT NULL,
                created_at TEXT NOT NULL DEFAULT (datetime('now'))
              );
            """
        )
        try adoptOlderInstalmentPlans()
        try disownGroupsThatAreNotPlans()
        try carryPlansThroughSettlement()
        try priceOlderPlansAtWhatTheyCharged()
        try nameOlderPlansAfterTheirMerchant()
        /*
         * Le détail d'une dépense, tel que le ticket de caisse le dit.
         *
         * La banque ne connaît qu'un montant et une enseigne. Ce qu'on
         * cherche six mois plus tard est pourtant l'inverse : non pas « 39 €
         * de courses » mais la ligne du ticket, son nom et son prix. Elle
         * n'existe nulle part ailleurs — ni la banque ni Apple Pay ne la
         * transmettent — donc la photo du ticket est la seule source.
         *
         * Deux tables parce qu'une opération peut porter plusieurs tickets
         * (une même carte, deux passages en caisse), et que le texte brut de
         * la reconnaissance se garde avec sa photo : c'est ce qui permettra de
         * relire un ticket plus tard, avec un découpage meilleur, sans
         * redemander la photo.
         *
         * L'image reste un fichier (`receipts.image_path`) et non un BLOB : la
         * base est désormais sauvegardée par iCloud, et y verser des photos la
         * ferait grossir sans fin. `transaction_id` est répété sur les
         * articles pour que la recherche n'ait qu'une jointure à faire.
         *
         * Table propre à l'appareil, comme `instalment_plans` : le serveur
         * n'a pas cette notion.
         */
        try database.exec(
            """
            CREATE TABLE IF NOT EXISTS receipts (
                id TEXT PRIMARY KEY,
                transaction_id TEXT NOT NULL,
                image_path TEXT,
                raw_text TEXT,
                scanned_at TEXT NOT NULL DEFAULT (datetime('now'))
              );
            CREATE INDEX IF NOT EXISTS receipts_transaction
                ON receipts (transaction_id);
            CREATE TABLE IF NOT EXISTS receipt_items (
                id TEXT PRIMARY KEY,
                receipt_id TEXT NOT NULL,
                transaction_id TEXT NOT NULL,
                label TEXT NOT NULL,
                amount REAL NOT NULL,
                line_no INTEGER NOT NULL DEFAULT 0
              );
            CREATE INDEX IF NOT EXISTS receipt_items_transaction
                ON receipt_items (transaction_id);
            CREATE INDEX IF NOT EXISTS receipt_items_receipt
                ON receipt_items (receipt_id);
            /*
             * Ce qu'une abréviation de caisse veut dire, une fois pour toutes.
             *
             * Demandé à un modèle (voir `ProductNames`), gardé ici : le même
             * article ne se redemande jamais, et le panier habituel finit par
             * se lire hors ligne.
             */
            CREATE TABLE IF NOT EXISTS product_names (
                match_key TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                category TEXT,
                /*
                 * Deux niveaux, et c'est voulu.
                 *
                 * `category` est ce que le modèle a dit, au mot près :
                 * « poulet », « volaille », « blanc de poulet ». Précis, et
                 * donc impossible à additionner — quarante mots font quarante
                 * barres d'un article. `family` est la dizaine de familles
                 * fixes où tout cela se range pour être compté. Garder les
                 * deux, c'est pouvoir compter sans perdre le détail.
                 */
                family TEXT,
                source TEXT NOT NULL DEFAULT 'gemini',
                created_at TEXT NOT NULL DEFAULT (datetime('now'))
              );
            CREATE TABLE IF NOT EXISTS holding_purchases (
                id TEXT PRIMARY KEY,
                account_id TEXT NOT NULL,
                holding_id TEXT NOT NULL,
                label TEXT NOT NULL,
                quantity REAL NOT NULL,
                unit_price REAL NOT NULL,
                total REAL NOT NULL,
                previous_price REAL,
                opened_line INTEGER NOT NULL DEFAULT 0,
                recorded_at TEXT NOT NULL DEFAULT (datetime('now'))
              );
            CREATE INDEX IF NOT EXISTS holding_purchases_account
                ON holding_purchases (account_id, recorded_at);
            """
        )
        /*
         * L'opération que l'achat de titres écrit désormais.
         *
         * `holding_purchases` est née sans elle : un achat ne laissait aucune
         * ligne au grand livre. La colonne relie les deux, pour que défaire
         * l'un retire l'autre.
         */
        try addColumn("holding_purchases", "transaction_id", "TEXT")
        // Les noms appris avant les familles n'en ont pas : elle se remplit
        // au fil des lectures, et d'un coup par « Ranger les familles ».
        try addColumn("product_names", "family", "TEXT")
        // La teinte choisie pour une enveloppe, du même rang que pour un
        // compte (« series-3 ») — voir `CategoryTints`. Vide, c'est le
        // hachage du nom qui décide, comme avant.
        try addColumn("categories", "display_color", "TEXT")
        try rekeyMerchantNames()
        try dropOrphanPlaces()
        try restoreNamesEatenByRails()
        try healSettledRefundLinks()
        try healExpiredInstalments()
        // `settings` is exactly (key, value) in this schema — no timestamps.
        try database.run(
            "INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)",
            [.text("schema_version"), .text(String(LocalSchema.version))]
        )
        try repairOpeningBalances()
    }

    /*
     * Ce que la banque, elle, appelait cette ligne.
     *
     * `payee` est à la fois le libellé de la banque et le nom que son
     * propriétaire lui donne : renommer une opération efface le premier. Or
     * c'est le premier que la synchro interroge pour reconnaître une ligne
     * qu'elle a déjà écrite — un virement annoncé puis renommé devenait
     * méconnaissable à sa propre banque, revenait en double, et la version
     * corrigée était effacée comme doublon. La banque écrit désormais son
     * libellé dans une colonne à elle, qu'une modification ne touche pas.
     *
     * Le schéma est en `IF NOT EXISTS`, qui ne fait rien à une table déjà là :
     * un grand livre existant ne gagne la colonne que par un `ALTER TABLE`, et
     * SQLite n'a pas d'`ADD COLUMN IF NOT EXISTS`. Demander ce que la table
     * contient est la seule façon de savoir.
     *
     * Les lignes déjà écrites la remplissent quand leur clé porte encore le
     * libellé d'origine — c'est le cas des annonces, que la banque publie sans
     * référence stable, donc précisément celles qui se font renommer.
     */
    /*
     * Les renommages, recalés quand la règle qui les range change.
     *
     * Un nom donné à la main est rangé sous la clé du marchand, et cette clé
     * est ce que `MerchantNames.merchantWords` tire du libellé. Resserrer ce
     * calcul — retirer la forme juridique, le numéro de caisse — déplace donc
     * les clés : « prel de telecom sa » devient « telecom », et le renommage
     * rangé sous l'ancienne clé ne répond plus à rien. Silencieusement : la
     * ligne réaffiche le libellé de la banque comme si on ne l'avait jamais
     * renommée.
     *
     * Les clés sont donc réécrites par la règle du jour. Rien à versionner :
     * le calcul est un point fixe, donc une clé déjà à jour ne bouge pas et la
     * passe ne fait rien aux lancements suivants.
     *
     * Deux anciennes clés peuvent se ranger sous la même nouvelle — « le
     * comptoir » et « le comptoir srl ». `OR REPLACE` garde la dernière
     * écrite, et l'ordre par `updated_at` fait que c'est la plus récente.
     */
    /*
     * Les liens de remboursement que la comptabilisation avait coupes.
     *
     * `LocalWallet.settle` retire la ligne saisie a la main quand celle de la
     * banque arrive, et ne transportait pas `reimburses_tx_id`. Le lien
     * partait donc avec elle, ou pointait sur une ligne effacee — dans les
     * deux cas il disparaissait de l'ecran le lendemain, sans que personne ne
     * l'ait defait.
     *
     * Rien n'est perdu pour autant : la ligne retiree garde le nom de celle
     * qui lui succede (`merge_suggested_tx_id`), et il suffit de suivre la
     * succession des deux cotes. Les deux bouts ont pu etre comptabilises le
     * meme soir — c'est le cas qui a fait decouvrir la chose — donc la cible
     * est resolue elle aussi.
     *
     * Rien a versionner : une fois les liens reportes, les clauses
     * `IS NULL` ne trouvent plus personne et la passe ne fait rien.
     */
    /*
     * Les echeances jetees pendant qu'un centime les separait de leur debit.
     *
     * `settle` exigeait le montant au centime pres. Un achat en plusieurs
     * fois ne se divise pas toujours rond : le plan pose le centime qui reste
     * sur une echeance, l'encaisseur le pose sur une autre, et les deux
     * lignes ne se rencontraient jamais. La prevision finissait par expirer,
     * sans successeur — ce n'est pas une comptabilisation, c'est un abandon —
     * et le vrai debit restait en dehors du plan. Le plan s'affichait donc
     * « 0 sur 3 » en ayant deja ete paye une fois, et le debit, lui, passait
     * pour une depense ordinaire.
     *
     * Le plan est reporte sur le debit, ce que `settle` aurait fait. La
     * prevision reste jetee : elle l'etait deja, et la ressusciter compterait
     * la somme deux fois.
     *
     * Etroit par construction : seulement un plan qui existe encore et a
     * encore des echeances vivantes, seulement un debit qui n'appartient a
     * aucun plan, deux centimes et quatre jours. Une fois reporte, le debit
     * a un plan et la passe ne le retrouve plus.
     */
    private func healExpiredInstalments() throws {
        let orphans = try database.query(
            """
            SELECT gone.instalment_plan_id AS plan, real.id AS debit
            FROM transactions gone
            JOIN transactions real
              ON real.account_id = gone.account_id AND real.deleted_at IS NULL
             AND real.status = 'cleared' AND real.instalment_plan_id IS NULL
             AND abs(real.amount - gone.amount) <= 0.02
             AND abs(julianday(substr(real.occurred_at, 1, 10))
                     - julianday(substr(gone.occurred_at, 1, 10))) <= 4
            WHERE gone.deleted_at IS NOT NULL
              AND gone.merge_suggested_tx_id IS NULL
              AND gone.instalment_plan_id IS NOT NULL
              AND EXISTS (SELECT 1 FROM instalment_plans p WHERE p.id = gone.instalment_plan_id)
              AND EXISTS (
                    SELECT 1 FROM transactions live
                    WHERE live.instalment_plan_id = gone.instalment_plan_id
                      AND live.deleted_at IS NULL
                  )
            ORDER BY gone.occurred_at
            """
        )
        // Un debit ne paie qu'une echeance, meme si deux previsions jetees
        // le reclament — une saisie en double en laisse.
        var claimed: Set<String> = []
        for row in orphans {
            guard let plan = row.string("plan"), let debit = row.string("debit"),
                  !claimed.contains(debit) else { continue }
            claimed.insert(debit)
            try database.run(
                """
                UPDATE transactions
                SET instalment_plan_id = ?, updated_at = datetime('now')
                WHERE id = ? AND instalment_plan_id IS NULL
                """,
                [.text(plan), .text(debit)]
            )
        }
    }

    private func healSettledRefundLinks() throws {
        // Ce qui pointait sur la ligne retiree pointe sur celle qui l'a remplacee.
        try database.run(
            """
            UPDATE transactions
            SET reimburses_tx_id = (
                    SELECT gone.merge_suggested_tx_id FROM transactions gone
                    WHERE gone.id = transactions.reimburses_tx_id
                ),
                updated_at = datetime('now')
            WHERE deleted_at IS NULL
              AND reimburses_tx_id IN (
                    SELECT gone.id FROM transactions gone
                    WHERE gone.deleted_at IS NOT NULL
                      AND gone.merge_suggested_tx_id IS NOT NULL
                )
            """
        )
        // Et le lien que la ligne retiree portait suit sa propre succession.
        let orphans = try database.query(
            """
            SELECT heir.id AS heir, gone.reimburses_tx_id AS target
            FROM transactions gone
            JOIN transactions heir ON heir.id = gone.merge_suggested_tx_id
            WHERE gone.deleted_at IS NOT NULL
              AND gone.reimburses_tx_id IS NOT NULL
              AND heir.deleted_at IS NULL
              AND heir.reimburses_tx_id IS NULL
            """
        )
        for row in orphans {
            guard let heir = row.string("heir"), let target = row.string("target") else { continue }
            let alive = try database.query(
                """
                SELECT CASE WHEN deleted_at IS NULL THEN id
                            ELSE merge_suggested_tx_id END AS id
                FROM transactions WHERE id = ?
                """,
                [.text(target)]
            ).first?.string("id")
            guard let alive else { continue }
            try database.run(
                """
                UPDATE transactions SET reimburses_tx_id = ?, updated_at = datetime('now')
                WHERE id = ? AND reimburses_tx_id IS NULL
                """,
                [.text(alive), .text(heir)]
            )
        }
    }

    /*
     * Les épingles que plus aucune ligne ne nomme.
     *
     * Une épingle naît TOUJOURS attachée à une opération : l'automatisation
     * la pose au moment du paiement, la feuille ne s'ouvre que depuis une
     * ligne. Une épingle qu'aucune opération ne rejoint est donc un lien
     * cassé, pas un lieu — et jusqu'ici l'appariement en fabriquait : la tape
     * s'effaçait quand la banque comptabilisait, le nom et la vignette
     * passaient sur la clé de la banque, l'épingle restait sur celle de la
     * tape. Un nom mal entendu par Siri lui donnait même un endroit à elle
     * seule, à zéro passage.
     *
     * L'appariement les emporte désormais (voir `LocalWallet.adoptIdentity`).
     * Celles d'avant s'en vont ici, comme une clé devenue vide juste au-dessus
     * : laissée en table, elle encombre la carte d'un point qui ne décrit
     * personne.
     *
     * Toutes les lignes comptent, remboursement compris — la question est
     * « ce nom existe-t-il encore », pas « a-t-on dépensé là ».
     */
    func dropOrphanPlaces() throws {
        let pins = try database.query("SELECT match_key FROM merchant_places")
        guard !pins.isEmpty else { return }
        let labels = try database.query(
            "SELECT DISTINCT payee FROM transactions WHERE deleted_at IS NULL AND payee <> ''"
        )
        let known = Set(
            labels.compactMap { $0.string("payee") }
                .map(MerchantNames.key)
                .filter { !$0.isEmpty }
        )
        for row in pins {
            guard let key = row.string("match_key") else { continue }
            if known.contains(where: { MerchantNames.sameMerchant($0, key) }) { continue }
            try database.run(
                "DELETE FROM merchant_places WHERE match_key = ?", [.text(key)]
            )
        }
    }

    /*
     * Le nom qu'un encaissement avait emporté avec lui.
     *
     * `LocalWallet.settle` retire la ligne saisie à la main quand celle de la
     * banque arrive. Jusqu'ici elle ne reportait son nom que sur la CLÉ du
     * marchand, jamais sur la ligne : quand cette clé portait déjà un nom
     * décidé, le report était refusé, et le nom tapé à la caisse partait avec
     * la ligne retirée.
     *
     * Là où ça mentait franchement, c'est sur la clé d'un rail. « VIREMENT
     * INSTANTANE DE PAYPAL <référence> » ne nomme que PayPal — jamais celui
     * qui a payé, dont le nom n'est nulle part dans le libellé. Le versement
     * reçu s'affichait donc sous « PayPal » alors que la ligne saisie disait
     * de qui il venait. Un libellé qui ne nomme que l'encaisseur ne peut pas
     * nommer le payeur : reprendre le nom donné ne risque rien.
     *
     * Les autres refus restent tels quels : le nom affiché y vient du
     * marchand lui-même, et le réécrire ligne à ligne ne serait que du bruit.
     *
     * Le calcul est un point fixe — une fois le nom écrit, `payee` n'est plus
     * le libellé de la banque, donc la passe ne revoit pas cette ligne.
     */
    func restoreNamesEatenByRails() throws {
        let rows = try database.query(
            """
            SELECT b.id AS id, b.payee AS label, t.payee AS given
              FROM transactions t JOIN transactions b ON b.id = t.merge_suggested_tx_id
             WHERE t.deleted_at IS NOT NULL AND b.deleted_at IS NULL
               AND trim(t.payee) <> '' AND trim(b.payee) <> ''
               AND b.payee = coalesce(nullif(b.bank_payee, ''), b.payee)
            """
        )
        for row in rows {
            guard let id = row.string("id"), let label = row.string("label"),
                  let given = row.string("given"), given != label,
                  KnownMerchants.isRailAlone(MerchantNames.key(label))
            else { continue }
            try database.run(
                """
                UPDATE transactions
                   SET bank_payee = CASE
                         WHEN coalesce(bank_payee, '') = '' THEN payee ELSE bank_payee END,
                       payee = ?, normalized_payee = ?, updated_at = datetime('now')
                 WHERE id = ?
                """,
                [.text(given), .text(LocalLedger.normalize(given)), .text(id)]
            )
        }
    }

    private func rekeyMerchantNames() throws {
        for table in ["payee_aliases", "merchant_marks", "merchant_places"] {
            let rows = try database.query("SELECT match_key FROM \(table) ORDER BY updated_at ASC")
            for row in rows {
                guard let old = row.string("match_key") else { continue }
                // Ni une clé de série ni celle d'un achat en plusieurs fois
                // ne sont des libellés : les recalculer les détruirait.
                if old.hasPrefix(MerchantNames.seriesSign)
                    || old.hasPrefix(MerchantNames.planSign) { continue }
                let fresh = MerchantNames.key(old)
                guard fresh != old else { continue }
                /*
                 * Une clé devenue vide s'efface, elle ne se laisse pas là.
                 *
                 * `MerchantNames.key` ne fait plus de clé d'un libellé qui ne
                 * nomme personne (« VIREMENT INSTANTANE CREDIT » → « credit »,
                 * autrefois). Laissée en table, une telle clé n'est plus
                 * jamais demandée — mais la règle de troncature de `resolve`
                 * compare les PRÉFIXES : « credit » resterait à portée du
                 * premier marchand dont la clé commence par là, et lui
                 * collerait un nom venu d'ailleurs.
                 */
                if fresh.isEmpty {
                    try database.run(
                        "DELETE FROM \(table) WHERE match_key = ?", [.text(old)]
                    )
                    continue
                }
                try database.run(
                    "UPDATE OR REPLACE \(table) SET match_key = ? WHERE match_key = ?",
                    [.text(fresh), .text(old)]
                )
            }
        }
    }

    /// Ajoute une colonne à une table déjà créée. SQLite n'a pas d'`ADD COLUMN
    /// IF NOT EXISTS` : lire la table est la seule façon de savoir.
    private func addColumn(_ table: String, _ column: String, _ type: String) throws {
        let columns = try database.query("PRAGMA table_info(\(table))")
        guard !columns.contains(where: { $0.string("name") == column }) else { return }
        try database.run("ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
    }

    private func addBankPayee() throws {
        let columns = try database.query("PRAGMA table_info(transactions)")
        guard !columns.contains(where: { $0.string("name") == "bank_payee" }) else { return }
        try database.run("ALTER TABLE transactions ADD COLUMN bank_payee TEXT")
        let rows = try database.query(
            "SELECT id, external_id FROM transactions WHERE source = 'enable_banking'"
        )
        for row in rows {
            guard let id = row.string("id"),
                  let label = LocalWallet.bankLabel(inKey: row.string("external_id") ?? "")
            else { continue }
            try database.run(
                "UPDATE transactions SET bank_payee = ? WHERE id = ?", [.text(label), .text(id)]
            )
        }
    }

    /*
     * Rendre vrai l'invariant dont tout le reste dépend.
     *
     * `LocalLedger.recomputeBalance` recalcule un solde comme
     * `ouverture + Σ lignes` après chaque ajout, suppression ou appariement.
     * C'est juste — à condition que l'ouverture soit le solde réel du compte
     * au premier jour connu de son historique.
     *
     * Sur un grand livre repris d'ailleurs, elle ne l'est pas. Un livret
     * repris peut porter quelques lignes pour deux ans, dont la somme n'a rien
     * à voir avec l'ouverture ni avec le solde réel. Un tel compte est à **une
     * seule opération** de s'effondrer sur un chiffre arbitraire — et c'est
     * arrivé, sous zéro après une correction d'un euro.
     *
     * Le solde affiché fait foi : c'est celui que la banque a posé, ou celui
     * que son propriétaire a saisi. L'ouverture absorbe l'écart, c'est-à-dire
     * la part de l'histoire que Florin n'a jamais vue — ce pour quoi elle
     * existe. Une fois par ouverture de base, et sans effet là où les comptes
     * étaient déjà cohérents.
     */
    /// Rattache les échéanciers saisis avant que la colonne n'existe.
    ///
    /// Ceux-là n'ont que leur mémo pour dire ce qu'ils sont, et un mémo est
    /// traduit : on ne construit pas un regroupement là-dessus. Ce qui les
    /// identifie sans ambiguïté, c'est leur écriture — un échéancier naît
    /// d'une seule boucle, donc ses lignes partagent la seconde
    /// d'enregistrement, le compte et l'enseigne, tout en tombant à des dates
    /// différentes. Aucune autre écriture de l'app ne produit cela : une
    /// automatisation Wallet écrit une ligne, pas plusieurs échelonnées.
    ///
    /// L'identifiant reconstruit n'est pas un UUID mais la clé du groupe
    /// elle-même : deux passages donnent le même résultat, et la reprise peut
    /// donc rejouer sans jamais scinder un plan déjà rattaché.
    private func adoptOlderInstalmentPlans() throws {
        try database.run(
            """
            UPDATE transactions AS t
               SET instalment_plan_id = 'legacy:' || t.account_id || ':'
                   || t.normalized_payee || ':' || t.recorded_at
             WHERE t.instalment_plan_id IS NULL
               AND t.source = 'ios_shortcut'
               AND EXISTS (
                     SELECT 1 FROM transactions o
                      WHERE o.id <> t.id
                        AND o.account_id = t.account_id
                        AND o.normalized_payee = t.normalized_payee
                        AND o.recorded_at = t.recorded_at
                        AND abs(julianday(o.occurred_at) - julianday(t.occurred_at)) >= 20
                   )
            """
        )
    }

    /*
     * Deux lignes du même jour ne sont pas un achat en deux fois.
     *
     * `adoptOlderInstalmentPlans` reconnaissait un échéancier à deux lignes
     * écrites dans la même seconde et tombant à des dates différentes, en
     * s'appuyant sur une phrase qui s'est révélée fausse : « une automatisation
     * Wallet écrit une ligne, pas plusieurs ». Quand sa garde anti-doublon
     * manque, elle en écrit deux — dans la même seconde, et à des `occurred_at`
     * qui diffèrent, le fichier datant à la minute et l'action à la seconde.
     * Le regroupement lisait donc un doublon de 35 € comme un achat de 70 € en
     * deux fois, les deux « échéances » tombant le même jour. Un achat jamais
     * demandé, au prix doublé.
     *
     * Le test porte maintenant sur l'écart : une mensualité suit la
     * précédente d'un mois, donc d'au moins vingt jours. Deux lignes du même
     * jour n'en sont pas.
     *
     * Reste à défaire ce que l'ancienne règle a rattaché. On ne touche qu'aux
     * identifiants reconstruits (`legacy:`) — ceux-là sont une déduction, pas
     * une saisie — et seulement quand ce qu'ils regroupent n'a pas la forme
     * d'un échéancier : des lignes trop serrées, ou une seule, qui n'est un
     * paiement en plusieurs fois dans aucune lecture. Les lignes gardent leur
     * montant et leur date, elles cessent seulement d'être présentées comme un
     * achat étalé.
     */
    private func disownGroupsThatAreNotPlans() throws {
        let doomed = try database.query(
            """
            SELECT instalment_plan_id AS id FROM transactions
             WHERE instalment_plan_id LIKE 'legacy:%' AND deleted_at IS NULL
             GROUP BY instalment_plan_id
            HAVING count(*) < 2
                OR julianday(max(occurred_at)) - julianday(min(occurred_at)) < 20
            """
        ).compactMap { $0.string("id") }
        for id in doomed {
            try database.run(
                """
                UPDATE transactions SET instalment_plan_id = NULL, updated_at = datetime('now')
                 WHERE instalment_plan_id = ?
                """,
                [.text(id)]
            )
            try database.run("DELETE FROM instalment_plans WHERE id = ?", [.text(id)])
        }
    }

    /*
     * Un échéancier survit à son prélèvement.
     *
     * Quand la banque prélève une échéance, `LocalWallet.settle` retire la
     * ligne annoncée et garde celle de la banque — mais l'identifiant
     * d'échéancier restait sur la ligne retirée. Un paiement en quatre fois
     * perdait donc un membre à chaque prélèvement : « 4 échéances » devenait
     * « 3 », puis « 2 », et « 2 sur 4 payées » était inécrivable puisque les
     * payées n'étaient plus du plan.
     *
     * `settle` le transporte désormais. Pour les échéances déjà éteintes, la
     * ligne retirée pointe encore vers celle qui l'a remplacée
     * (`merge_suggested_tx_id`) : le lien est exact, il suffit de le suivre.
     */
    private func carryPlansThroughSettlement() throws {
        try database.run(
            """
            UPDATE transactions AS b
               SET instalment_plan_id = (
                       SELECT t.instalment_plan_id FROM transactions t
                        WHERE t.merge_suggested_tx_id = b.id
                          AND t.instalment_plan_id IS NOT NULL
                        LIMIT 1
                   )
             WHERE b.instalment_plan_id IS NULL
               AND EXISTS (
                     SELECT 1 FROM transactions t
                      WHERE t.merge_suggested_tx_id = b.id
                        AND t.instalment_plan_id IS NOT NULL
                   )
            """
        )
    }

    /*
     * Les échéanciers d'avant le prix d'achat valent ce qu'ils ont prélevé.
     *
     * Rien ne permet de retrouver un prix qui n'a jamais été écrit, et
     * inventer des frais serait pire que de n'en pas afficher : on prend donc
     * la somme des échéances, c'est-à-dire l'hypothèse « sans frais », qui est
     * celle de la quasi-totalité des offres en plusieurs fois et la seule que
     * le grand livre atteste. `INSERT OR IGNORE` : un échéancier déjà tarifé
     * n'est jamais réécrit, et la reprise peut donc rejouer à chaque lancement.
     */
    private func priceOlderPlansAtWhatTheyCharged() throws {
        try database.run(
            """
            INSERT OR IGNORE INTO instalment_plans (id, purchase, purchased_on)
            SELECT t.instalment_plan_id,
                   round(sum(abs(t.amount)), 2),
                   min(substr(t.occurred_at, 1, 10))
              FROM transactions t
             WHERE t.instalment_plan_id IS NOT NULL AND t.deleted_at IS NULL
             GROUP BY t.instalment_plan_id
            """
        )
    }

    /*
     * Les échéanciers d'avant retrouvent le nom de leur achat.
     *
     * Le nom n'était écrit nulle part : seules les lignes le portaient, et
     * seulement tant que la banque ne les avait pas comptabilisées. Un achat
     * en quatre fois affichait donc le nom de la boutique sur ses deux
     * premières échéances et « ACHAT CB PAYPAL *Paieme » sur les suivantes.
     *
     * Le nom est celui que PLUSIEURS lignes du même échéancier partagent :
     * chaque libellé de banque est unique — il porte sa date — alors que le
     * nom tapé est répété sur toutes les échéances annoncées d'un coup. Un
     * échéancier dont aucun nom ne revient deux fois n'a rien à retrouver et
     * reste tel quel.
     *
     * `DO NOTHING` : un achat déjà nommé à la main ne se fait jamais
     * renommer, et la reprise peut rejouer à chaque lancement.
     */
    private func nameOlderPlansAfterTheirMerchant() throws {
        let winners = try database.query(
            """
            SELECT plan, payee
              FROM (SELECT plan, payee, max(n) AS top
                      FROM (SELECT instalment_plan_id AS plan, payee, count(*) AS n
                              FROM transactions
                             WHERE instalment_plan_id IS NOT NULL
                               AND deleted_at IS NULL
                             GROUP BY instalment_plan_id, payee)
                     GROUP BY plan
                    HAVING top > 1)
            """
        )
        for row in winners {
            guard let plan = row.string("plan"), let payee = row.string("payee") else { continue }
            /*
             * Le nom MONTRÉ, jamais le libellé brut.
             *
             * Le nom de l'achat passe devant celui du marchand : écrire le
             * libellé de la ligne défaisait donc les renommages. Un
             * échéancier d'avion chez un voyagiste s'appelait du nom de sa
             * centrale de réservation, celui écrit sur le relevé — alors que
             * l'écran montrait la compagnie depuis des mois, parce qu'un nom
             * avait été donné au marchand. La reprise doit reprendre CE
             * nom-là, pas celui qu'il remplace.
             */
            let given = (try? database.scalar(
                "SELECT display_name FROM payee_aliases WHERE match_key = ?",
                [.text(MerchantNames.key(payee))]
            )?.string) ?? nil
            let display = (given ?? payee).trimmingCharacters(in: .whitespaces)
            guard !display.isEmpty else { continue }
            try database.run(
                """
                INSERT INTO payee_aliases (id, match_key, display_name) VALUES (?, ?, ?)
                ON CONFLICT(match_key) DO NOTHING
                """,
                [.text(UUID().uuidString), .text(MerchantNames.planKey(plan)), .text(display)]
            )
        }
    }

    private func repairOpeningBalances() throws {
        try database.run(
            """
            UPDATE accounts
            SET opening_balance = round((current_balance - coalesce((
                    SELECT sum(t.amount) FROM transactions t
                    WHERE t.account_id = accounts.id AND t.deleted_at IS NULL
                      AND t.status = 'cleared'
                ), 0)) * 100) / 100.0
            WHERE kind <> 'broker_portfolio'
              AND abs(
                opening_balance + coalesce((
                    SELECT sum(t.amount) FROM transactions t
                    WHERE t.account_id = accounts.id AND t.deleted_at IS NULL
                      AND t.status = 'cleared'
                ), 0) - current_balance
              ) > 0.005
            """
        )
    }

    // MARK: - Facts about what is here

    /// How many live transactions the device holds. Zero means "never seeded".
    func transactionCount() throws -> Int {
        try database.scalar(
            "SELECT count(*) FROM transactions WHERE deleted_at IS NULL"
        )?.int ?? 0
    }

    /// The newest and oldest dates held, for showing what a seed actually got.
    func dateRange() throws -> (earliest: String, latest: String)? {
        let rows = try database.query(
            """
            SELECT min(occurred_at) AS earliest, max(occurred_at) AS latest
            FROM transactions WHERE deleted_at IS NULL
            """
        )
        guard let row = rows.first,
              let earliest = row.string("earliest"),
              let latest = row.string("latest")
        else { return nil }
        return (earliest, latest)
    }
}

import OSLog

extension LocalStore {
    private static let log = Logger(subsystem: "com.adrbn.florin", category: "local-store")

    /// Open the store once at launch and report what is in it.
    ///
    /// Deliberately non-fatal: the app does not depend on this yet, so a
    /// failure here must not stop someone using the client they already have.
    /// It is loud in the log precisely because a silent failure would let the
    /// schema rot until the first ported query trips over it.
    /*
     * A one-shot self-test for the banking key, behind a debug flag.
     *
     * The signing path cannot be checked by reading it: a JWT with a subtly
     * wrong DER header or a base64 variant that keeps its padding is accepted
     * by every compiler and rejected by Enable Banking with a 401 that says
     * nothing. This makes the phone produce a real key, a real PEM and a real
     * signature so they can be verified against an independent implementation
     * before any bank is involved.
     */
    static func probeBankingKey() {
        guard ProcessInfo.processInfo.environment["FLORIN_BANKING_SELFTEST"] == "1" else { return }
        do {
            try BankingKey.generate()
            let pem = try BankingKey.publicKeyPEM()
            let token = try EnableBanking.jwt(
                .init(appId: "selftest-app-id", redirectURL: "florin://banking/callback")
            )
            // One line, unwrapped: a PEM read back out of a multi-line log is
            // one dropped line away from looking like a broken key.
            let flat = pem
                .replacingOccurrences(of: "-----BEGIN PUBLIC KEY-----", with: "")
                .replacingOccurrences(of: "-----END PUBLIC KEY-----", with: "")
                .replacingOccurrences(of: "\n", with: "")
            log.notice("banking selftest spki \(flat, privacy: .public)")

            // The certificate is what Enable Banking's console actually takes;
            // a bare public key is rejected there.
            let certificate = try BankingKey.certificatePEM()
            let flatCertificate = certificate
                .replacingOccurrences(of: "-----BEGIN CERTIFICATE-----", with: "")
                .replacingOccurrences(of: "-----END CERTIFICATE-----", with: "")
                .replacingOccurrences(of: "\n", with: "")
            log.notice("banking selftest cert \(flatCertificate, privacy: .public)")
            log.notice("banking selftest jwt \(token, privacy: .public)")
        } catch {
            log.error("banking selftest failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /*
     * Settle the write-ahead log.
     *
     * A backup taken while the -wal file holds uncommitted pages restores a
     * database caught mid-sentence. Folding it back into the main file when the
     * app leaves the foreground means whatever iCloud copies is a whole ledger
     * — which is the condition under which including it in backups is safe at
     * all.
     */
    static func checkpoint() {
        guard let store = shared else { return }
        try? store.database.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    /*
     * Le rangement du lancement, hors du premier frame.
     *
     * Il tournait dans `App.init()`, donc avant que SwiftUI ait dessiné quoi
     * que ce soit : migration, amorçage, cinq réparations et une passe du
     * catégoriseur, pendant lesquelles iOS n'avait rien d'autre à montrer que
     * l'aplat noir de l'écran de lancement. On le voyait flasher.
     *
     * Rien ne justifiait cet ordre. La pièce du splash tourne deux secondes et
     * l'aperçu se charge derrière elle ; le rangement tient largement dedans.
     * Il part donc au lancement sur un fil à lui, avec sa propre connexion —
     * la base est en WAL avec un délai d'attente, deux connexions s'y
     * côtoient — et la première lecture de l'aperçu l'attend, pour ne jamais
     * afficher un doublon que la passe allait retirer.
     */
    static let launchPass = Task.detached(priority: .userInitiated) {
        probeAtLaunch()
    }

    /// Rend la main une fois le rangement du lancement terminé. Immédiat
    /// ensuite : une tâche finie rend sa valeur sans attendre.
    static func settled() async {
        await launchPass.value
    }

    private static func probeAtLaunch() {
        do {
            probeBankingKey()
            let store = try Self.adopt()
            // A fresh install gets the same starting categories the other
            // surfaces create, so the first screen is a budget and not a form.
            let seeded = try LocalBootstrap.run(
                on: store,
                locale: Locale.current.identifier
            )
            /*
             * Name whatever arrived while the app was closed.
             *
             * The sync that brings rows in runs its own pass, but rows can
             * predate the categoriser — or land in a background sync whose
             * history was thinner than it is now. One indexed query when
             * nothing is waiting, so a ledger with no unfiled bank rows pays
             * almost nothing for it.
             */
            // Les paiements que Wallet a présentés pendant que la base était
            // fermée : repris avant tout le reste, puisque la suite les apparie.
            // `realLedger` et non `store` : un paiement de Wallet s'écrit dans
            // le vrai fichier même si la démonstration est à l'écran. Rien
            // n'est repris si ce fichier ne s'ouvre pas — la file et le
            // fichier de l'automatisation attendent alors le lancement
            // suivant, plutôt que d'être vidés dans le vide.
            if let wallet = Self.realLedger {
                let resumed = WalletQueue.drain(store: wallet)
                if resumed > 0 {
                    log.notice("resumed \(resumed, privacy: .public) payments held while closed")
                }
                // Puis le filet : ce que l'automatisation a écrit elle-même, pour
                // les fois où l'action de Florin n'a pas été appelée du tout.
                WalletInbox.drain(store: wallet)
            }
            WalletInbox.ensureExists()

            // A duplicate left by an earlier build outlives the sync that
            // created it, so the repair has to run where every launch sees it.
            let unlabelled = try BankingSync.clearMirrorCategories(store: store)
            if unlabelled > 0 {
                log.notice("cleared \(unlabelled, privacy: .public) mirror categories")
            }

            let dropped = try BankingSync.collapseSettledDuplicates(store: store)
            if dropped > 0 {
                log.notice("dropped \(dropped, privacy: .public) settled duplicates")
            }

            let renamed = try BankingSync.restoreBankLabels(store: store)
            if renamed > 0 {
                log.notice("restored \(renamed, privacy: .public) bank labels")
            }

            let unadopted = try LocalWallet.repairAdopted(store: store)
            if unadopted > 0 {
                log.notice("restored \(unadopted, privacy: .public) card payments a sync had adopted")
            }
            _ = try LocalWallet.settle(store: store)

            let rehomed = try LocalWallet.rehomeReceipts(store: store)
            if rehomed > 0 {
                log.notice("moved \(rehomed, privacy: .public) receipts onto the bank's rows")
            }

            let reread = try LocalReceipts.reparse(store: store)
            if reread > 0 {
                log.notice("re-read \(reread, privacy: .public) receipts that outran their debit")
            }

            let relabelled = try BankingSync.collapseRelabelledDuplicates(store: store)
            if relabelled > 0 {
                log.notice("dropped \(relabelled, privacy: .public) relabelled duplicates")
            }

            let announced = try BankingSync.collapseAnnouncedTransfers(store: store)
            if announced > 0 {
                log.notice("dropped \(announced, privacy: .public) announced transfer duplicates")
            }

            let returned = try BankingSync.collapseReturnedDuplicates(store: store)
            if returned > 0 {
                log.notice("dropped \(returned, privacy: .public) returned duplicates")
            }

            /*
             * Repayments filed before the mirror existed, given their
             * counterpart. Runs before the categoriser so a row it files this
             * launch is mirrored by the categoriser itself rather than waiting
             * for the next one.
             */
            /*
             * Les deux jambes d'un virement importé, remises face à face.
             *
             * Une réparation de lancement et pas seulement de l'import :
             * le mal est déjà dans les bases posées, et c'est au
             * lancement que tout le monde le voit.
             */
            let stitched = try ServerImport.pairImportedTransfers(store.database)
            if stitched > 0 {
                log.notice("stitched \(stitched, privacy: .public) imported transfer legs")
            }

            // Before adding any, take back the ones a broken catch-up added.
            let undone = try LocalLedger.dropDuplicateLoanMirrors(store: store)
            if undone > 0 {
                log.notice("removed \(undone, privacy: .public) duplicate loan mirrors")
            }

            let mirrored = try LocalLedger.reconcileLoanMirrors(store: store)
            if mirrored > 0 {
                log.notice("wrote \(mirrored, privacy: .public) missing loan mirrors")
            }

            let named = try LocalCategoriser.backfill(store: store)
            if named > 0 {
                log.notice("categorised \(named, privacy: .public) waiting rows")
            }

            let refunds = try LocalReimbursements.propose(store: store)
            if refunds > 0 {
                log.notice("linked \(refunds, privacy: .public) waiting refunds")
            }

            let count = try store.transactionCount()
            let categories = try store.categoryCount()
            let range = try store.dateRange()
            log.notice("""
                local ledger ready at \(store.url.path, privacy: .public) \
                — schema v\(LocalSchema.version) \
                — \(count) transactions, \(categories) categories\(seeded ? " (just seeded)" : "", privacy: .public) \
                \(range.map { "(\($0.earliest) … \($0.latest))" } ?? "(empty)", privacy: .public)
                """)
        } catch {
            log.error("local ledger unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }
}
