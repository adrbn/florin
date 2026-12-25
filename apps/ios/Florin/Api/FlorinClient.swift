import Foundation

enum FlorinError: LocalizedError {
    case badStatus(Int)
    case unreachable(String)
    case rejected(String)

    var errorDescription: String? {
        switch self {
        /*
         * Name the fix, not the status code.
         *
         * "Le serveur a répondu 404" is true and useless: the two codes this
         * app actually meets in the wild each have one cause and one remedy —
         * a server predating the app's API, or a token it will not accept.
         */
        case .badStatus(404):
            return Strings.device(
                "v2.common.errorApiTooOld",
                "Ce serveur ne connaît pas l'API de l'app. Il faut y déployer une version à jour de Florin."
            )
        case .badStatus(401), .badStatus(403):
            return Strings.device(
                "v2.common.errorToken",
                "Le serveur refuse le jeton d'API. Vérifie-le dans Réglages."
            )
        case .badStatus(let code):
            return Strings.device("v2.common.errorStatus", "Le serveur a répondu {code}.", ["code": code])
        case .unreachable(let host):
            return Strings.device("v2.common.unreachable", "{host} ne répond pas.", ["host": host])
        case .rejected(let message): return message
        }
    }
}

/// Talks to the Florin server's read-only v2 feed — or to the device itself.
///
/// The client is the seam between the two. Everything above it takes a `base:
/// URL` and hands it around: the models, the screens, the sheets. Rather than
/// rewrite that whole chain to carry a source enum, a serverless install gets
/// a URL of its own — `florin-local://device` — and the client answers it from
/// the on-device ledger instead of the network.
///
/// The point is that nothing above this file can tell the difference, which is
/// the only way the port stays honest about looking identical: there is no
/// second set of screens to drift.
struct FlorinClient: Sendable {
    let base: URL

    /// The address of the ledger on this phone.
    static let localBase = URL(string: "florin-local://device")!

    var isLocal: Bool { base.scheme == "florin-local" }

    /// Carries the bearer token on the session rather than the request — see
    /// `FlorinAuth.session`.
    private var session: URLSession { FlorinAuth.session }

    private func endpoint(_ path: String) throws -> URL {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.path = path
        guard let url = components?.url else { throw FlorinError.unreachable(base.host ?? "?") }
        return url
    }

    /// The device's ledger, or a readable reason there is not one.
    func localStore() throws -> LocalStore {
        guard let store = LocalStore.shared else {
            throw FlorinError.rejected(
                Strings.device("v2.common.errorNoDatabase", "Florin n'a pas pu ouvrir sa base de données sur cet appareil.")
            )
        }
        return store
    }

    /// Recording a movement between two of the user's own accounts.
    func addTransfer(_ move: NewTransfer) async throws {
        if isLocal { return try LocalLedger.addTransfer(store: try localStore(), move) }
        var request = FlorinAuth.request(try endpoint("/api/v2/transfers"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(move)
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw FlorinError.badStatus((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }

    /// Writing the far end of a movement the bank only showed one side of.
    func attachTransfer(_ txId: String, to accountId: String) async throws {
        if isLocal {
            return try LocalLedger.attachTransfer(
                store: try localStore(), txId: txId, toAccountId: accountId
            )
        }
        var request = FlorinAuth.request(try endpoint("/api/v2/transfers/attach"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["transactionId": txId, "accountId": accountId]
        )
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw FlorinError.badStatus((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }

    /// Movements seen leaving but never seen landing. Empty against a server,
    /// which owns every account it syncs and pairs them itself.
    func danglingTransfers() throws -> [Transaction] {
        guard isLocal else { return [] }
        return try LocalQueries.danglingTransfers(try localStore().database)
    }

    func add(_ tx: NewTransaction) async throws {
        if isLocal { return try LocalLedger.add(store: try localStore(), tx) }
        var request = FlorinAuth.request(try endpoint("/api/v2/transactions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(tx)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw FlorinError.badStatus(0) }
        guard (200..<300).contains(http.statusCode) else {
            // The route reports validation failures as {"error": "..."}; surface
            // that rather than a bare status the user cannot act on.
            let message = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
            throw message.map { FlorinError.rejected($0) } ?? FlorinError.badStatus(http.statusCode)
        }
    }

    /*
     * Les échéances d'un paiement en plusieurs fois.
     *
     * Écriture du grand livre local uniquement : les échéances sont des
     * opérations à venir, que seul le rapprochement de cet appareil sait
     * éteindre. Contre un serveur, la sheet ne propose pas le partage.
     */
    func addInstalments(_ plan: InstalmentPlan) async throws {
        guard isLocal else { throw FlorinError.rejected("") }
        try LocalInstalments.record(
            store: try localStore(), accountId: plan.accountId, payee: plan.payee,
            memo: plan.memo, categoryId: plan.categoryId, from: plan.first,
            instalments: plan.instalments, purchase: plan.purchase
        )
    }

    /// Les échéanciers du grand livre, regroupés par achat. Vide contre un
    /// serveur, qui ne connaît ni les opérations à venir ni les échéanciers.
    func instalmentPlans() throws -> [LocalInstalments.Schedule] {
        guard isLocal else { return [] }
        return try LocalInstalments.schedules(try localStore().database)
    }

    /// Les remboursements attendus. Vide contre un serveur, qui n'a pas la
    /// notion « en prévision ».
    func awaitedRefunds() throws -> [Transaction] {
        guard isLocal else { return [] }
        return try LocalQueries.readAwaitedRefunds(try localStore().database)
    }

    struct SyncResult: Decodable, Sendable {
        let ok: Bool
        let connectionsSynced: Int
        let accountsSynced: Int
        let transactionsInserted: Int
        let error: String?
    }

    func sync() async throws -> SyncResult {
        /*
         * On the device, syncing is talking to the bank — not to a URL.
         *
         * Pull-to-refresh went straight to POST /api/v2/sync on a base of
         * `florin-local://device`, which URLSession cannot open at all: the
         * gesture answered "URL non gérée". Everything else had been routed
         * through this seam and this one call was missed.
         */
        if isLocal {
            let store = try localStore()
            // A portfolio's price is the half a local ledger cannot know, so a
            // refresh has to go and get it — otherwise a PEA sits at whatever
            // it was worth the day it was imported, looking live.
            await LocalPricing.refresh(store: store)
            let config = try BankingFlow.config(store)
            let result = try await BankingSync.run(store: store, config: config)
            return SyncResult(
                ok: result.failures.isEmpty,
                connectionsSynced: result.accounts > 0 ? 1 : 0,
                accountsSynced: result.accounts,
                transactionsInserted: result.inserted,
                error: result.failures.first
            )
        }

        var request = FlorinAuth.request(try endpoint("/api/v2/sync"))
        request.httpMethod = "POST"
        // A PSD2 round trip walks every account at the bank; it is not a
        // 12-second operation.
        request.timeoutInterval = 90

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw FlorinError.badStatus(0) }
        guard (200..<300).contains(http.statusCode) else { throw FlorinError.badStatus(http.statusCode) }
        let result = try JSONDecoder().decode(SyncResult.self, from: data)
        if let message = result.error, !result.ok { throw FlorinError.rejected(message) }
        return result
    }

    /// The cache key for this base URL's overview feed. Keyed by host so
    /// pointing the app at a different server does not show the previous one's
    /// figures.
    var overviewKey: String { "overview-\(base.host ?? "?")" }

    func overview() async throws -> Overview {
        if isLocal {
            await LocalStore.settled()
            guard let store = LocalStore.shared else {
                throw FlorinError.rejected(
                Strings.device("v2.common.errorNoDatabase", "Florin n'a pas pu ouvrir sa base de données sur cet appareil.")
            )
            }
            return try LocalQueries.overview(store: store, locale: Strings.preferredShortLocale)
        }

        // `base` points at the v2 page (…/m); the feed sits beside it.
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.path = "/api/v2/overview"
        guard let url = components?.url else { throw FlorinError.unreachable(base.host ?? "?") }

        do {
            let (data, response) = try await session.data(for: FlorinAuth.request(url))
            guard let http = response as? HTTPURLResponse else { throw FlorinError.badStatus(0) }
            guard (200..<300).contains(http.statusCode) else { throw FlorinError.badStatus(http.statusCode) }
            let decoded = try JSONDecoder().decode(Overview.self, from: data)
            SnapshotCache.write(data, for: overviewKey)
            return decoded
        } catch let error as FlorinError {
            throw error
        } catch let error as DecodingError {
            throw error
        } catch {
            throw FlorinError.unreachable(base.host ?? "?")
        }
    }
}

/*
 * Qui peut se contenter de la lecture deja en cours.
 *
 * MESURE sur l'appareil : les quatre ecrans montes portent chacun un
 * `reloadsOnLedgerChange`, ils appellent tous le MEME modele, et `load()`
 * n'avait aucune garde — quatre lectures completes de l'apercu partaient
 * dans la meme milliseconde, chacune suivie de son affectation d'etat,
 * donc de quatre reconstructions de corps d'ecran. Seize pour un evenement.
 *
 * Mais « une seule a la fois » ne suffit pas, et c'est tout le piege. Un
 * appelant qui vient d'ECRIRE ne peut pas se joindre a une lecture commencee
 * AVANT son ecriture : il lirait du perime et la sheet se fermerait sur une
 * liste ou sa ligne n'est pas. D'ou le compteur d'ecritures : on ne rejoint
 * une lecture que si elle est partie APRES l'ecriture qu'on vient de faire.
 *
 * Rendre la main tout de suite ne marcherait pas non plus — `add()` fait
 * `load()` et son appelant attend les chiffres d'apres.
 */
struct OverviewFlight {
    private var reading = false
    /// Le compteur d'ecritures au depart de la lecture en vol.
    private var stamp = -1

    /// Vrai quand la lecture en vol est au moins aussi fraiche que demande.
    func joinable(at need: Int) -> Bool { reading && stamp >= need }

    mutating func begin(at need: Int) { reading = true; stamp = need }
    mutating func end() { reading = false; stamp = -1 }
}

@MainActor
final class OverviewModel: ObservableObject {
    enum State {
        case loading
        case loaded(Overview)
        case failed(String)
    }

    @Published private(set) var state: State = .loading
    /// When the figures on screen were fetched, if they came from the cache
    /// rather than the server. Nil means live.
    @Published private(set) var staleSince: Date?

    /// The last successful payload, kept across a refresh so the add sheet and
    /// the toolbar do not blink out while the screen reloads.
    var overview: Overview? {
        if case .loaded(let data) = state { return data }
        return nil
    }

    private let client: FlorinClient
    /// Needed by pushed web screens hosted inside this tab's stack.
    let base: URL

    /// The phone's own books, which no outage can take away.
    private var isLocalLedger: Bool { base.scheme == "florin-local" }

    init(base: URL) {
        self.base = base
        client = FlorinClient(base: base)
    }

    /// Sync on every reopen, as asked — with a two-minute floor.
    ///
    /// Worth knowing what this trades away: PSD2 caps unattended pulls per
    /// consent (Enable Banking's limit is a handful a day), and the desktop
    /// scheduler deliberately waits six hours for that reason. The floor exists
    /// so app-switching a dozen times in a minute cannot burn the quota, but a
    /// day of normal use will now spend far more of it than before. If the bank
    /// starts refusing, this is the number to raise.
    static let autoSyncInterval: TimeInterval = 2 * 60

    @Published private(set) var syncing = false
    @Published var toast: ToastMessage?

    private var lastSyncAttempt: Date {
        get { Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "florin.lastSyncAttempt")) }
        set { UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: "florin.lastSyncAttempt") }
    }

    func add(_ tx: NewTransaction) async throws {
        try await client.add(tx)
        await load(showSpinner: false)
    }

    func addInstalments(_ plan: InstalmentPlan) async throws {
        try await client.addInstalments(plan)
        await load(showSpinner: false)
    }

    func addTransfer(_ move: NewTransfer) async throws {
        try await client.addTransfer(move)
        await load(showSpinner: false)
    }

    /// Movements seen leaving but never seen landing — the far account is not
    /// one the bank syncs, so nothing ever credited it.
    var dangling: [Transaction] { (try? client.danglingTransfers()) ?? [] }

    func attachTransfer(_ txId: String, to accountId: String) async throws {
        try await client.attachTransfer(txId, to: accountId)
        await load(showSpinner: false)
    }

    /*
     * Editing a row from the dashboard.
     *
     * The queue of rows to check is on the dashboard, but the sheet that
     * settles them lived only in Activité — so answering the one question the
     * screen asks meant leaving the screen, finding the row again in a longer
     * list, and tapping it a second time. These two put the same sheet where
     * the question is.
     */
    func patch(_ patch: TxPatch, to id: String) async {
        do {
            try await client.patch(id, patch)
            await load(showSpinner: false)
        } catch {
            toast = ToastMessage(text: error.localizedDescription, kind: .failure)
        }
    }

    func delete(_ id: String) async {
        do {
            try await client.delete(id)
            await load(showSpinner: false)
        } catch {
            toast = ToastMessage(text: error.localizedDescription, kind: .failure)
        }
    }

    /// Called when the app comes to the foreground. Refreshes the figures every
    /// time — that is free — but only reaches out to the banks when the last
    /// attempt is stale.
    /*
     * Leave the home screen the two figures it shows. Silent when there is no
     * shared container, which is every install signed with a free Apple ID.
     *
     * Appelé partout où les chiffres changent, et non plus seulement au
     * passage au premier plan et après une synchro bancaire : une opération
     * écrite sans ouvrir l'app — par l'action Raccourcis — laissait la tuile
     * sur les chiffres de la veille, et une tuile posée sur l'écran d'accueil
     * affichait « Ouvrez Florin » jusqu'à la prochaine ouverture. Statique
     * parce que l'action Raccourcis n'a pas de client : elle a le grand livre.
     */
    static func publishWidgetSnapshot(_ data: Overview) {
        WidgetSnapshot.write(
            WidgetSnapshot(
                netWorth: data.netWorth.net,
                netMonthAgo: data.netWorth.netMonthAgo,
                gross: data.netWorth.gross,
                liability: data.netWorth.liability,
                leftToSpend: data.leftToSpend.leftToSpend,
                daysRemaining: data.leftToSpend.daysRemaining,
                dailyBudget: data.leftToSpend.dailyBudgetRemaining,
                dailySpent: data.leftToSpend.dailyAvgSpent,
                currency: data.currency,
                locale: data.localeTag,
                /*
                 * The app's default, not the absence of a preference.
                 *
                 * @AppStorage keeps its default in memory: until someone opens
                 * the picker, UserDefaults holds nothing at all. Passing that
                 * nothing straight through told the widget to follow the phone
                 * while the app it belongs to was showing dark — the mismatch
                 * this field exists to prevent, on precisely the installs that
                 * never touched the setting.
                 */
                appearance: UserDefaults.standard.string(forKey: "florin.appearance")
                    ?? Appearance.dark.rawValue,
                updatedAt: Date()
            )
        )
    }

    func onForeground() async {
        await load(showSpinner: overview == nil)
        // Nothing to reach. `sync` would say so, but only after spending a
        // timeout per account — see `Reachability`.
        guard Reachability.shared.online else { return }
        if Date().timeIntervalSince(lastSyncAttempt) > Self.autoSyncInterval {
            // Announce only when it actually brought something back: a pill on
            // every single app open saying "à jour" is nagging, not informing.
            await sync(announce: false, announceOnlyIfNew: true)
        }
    }

    /*
     * Pull-to-refresh, where the gesture cannot cut the work short.
     *
     * `.refreshable` runs its body in a task SwiftUI cancels once it is done
     * with the gesture, and a bank sync is not a thing that should stop because
     * a finger lifted. It did: the catch below silences cancellation so the
     * screen would stop reporting "Annulé" on a normal pull — which hid the
     * fact that the sync had been abandoned somewhere in the middle. That is
     * why pulling felt so much faster than the sync button beside it, which
     * runs in a task of its own and always finishes.
     *
     * Starting the work unstructured breaks the parent-child link: cancelling
     * this refresh no longer reaches the sync.
     *
     * Nor is it awaited. Held until the bank answered, the pull kept the whole
     * screen dragged down under a spinner; it now springs back at once and the
     * balance shows the wait (`SlotAmount`). For the same reason a pull that
     * finds nothing new says nothing — the figure settling is the answer, and
     * "À jour" landed on top of the search field.
     */
    func refresh() {
        Task { await sync(confirmCurrent: false) }
    }

    func sync(announce: Bool = true, announceOnlyIfNew: Bool = false, confirmCurrent: Bool = true) async {
        guard !syncing else { return }
        /*
         * Refused rather than attempted, when there is no route out.
         *
         * A sync with no network is not a slow sync: it is a sequence of
         * timeouts, one per account, under a spinner that gives no sign of
         * being doomed. Said outright it costs nothing, and the figures on
         * screen — which the sync would not have changed — stay where they
         * are instead of hiding behind it.
         */
        guard Reachability.shared.online else {
            if announce {
                toast = ToastMessage(
                    text: overview?.t(
                        "v2.overview.noConnection",
                        "Pas de connexion — Florin montre ses derniers chiffres."
                    ) ?? Strings.device(
                        "v2.overview.noConnection",
                        "Pas de connexion — Florin montre ses derniers chiffres."
                    ),
                    kind: .neutral
                )
            }
            return
        }
        syncing = true
        // Stamp before the call, not after: a failing bank must not turn into a
        // retry on every single foreground.
        lastSyncAttempt = Date()
        do {
            let result = try await client.sync()
            await load(showSpinner: false)
            let inserted = result.transactionsInserted
            /*
             * Un echec rendu n'est pas un echec lance, et le `catch` ne l'a
             * jamais vu.
             *
             * Sur l'appareil, `sync()` RETOURNE la panne dans `error` ; le
             * chemin serveur, lui, la LANCE. Le `catch` en dessous ne se
             * declenchait donc jamais en local, et le code tombait dans la
             * branche du succes : zero operation inseree, donc « A jour ».
             * Un consentement bancaire perime depuis la veille s'annoncait
             * ainsi comme une synchronisation reussie, sur l'accueil comme
             * sur le tire-pour-rafraichir — la seule trace restante etant le
             * journal, qu'il faut penser a ouvrir.
             *
             * Teste ici plutot qu'en lancant depuis `sync()` : une passe
             * partielle a vraiment insere des lignes, et les lancer ferait
             * sauter le `load` au-dessus, laissant l'ecran sur des chiffres
             * perimes alors que la base, elle, a bouge.
             */
            if let failure = result.error, !result.ok {
                if announce {
                    toast = ToastMessage(text: failure, kind: .failure)
                }
            } else if (announce && (inserted > 0 || confirmCurrent)) || (announceOnlyIfNew && inserted > 0) {
                toast = ToastMessage(
                    text: inserted > 0
                        ? overview?.t(
                            "v2.overview.syncInserted", "{count} nouvelles opérations",
                            ["count": inserted]
                        ) ?? "+\(inserted)"
                        : overview?.t("v2.overview.synced", "À jour")
                            ?? Strings.device("v2.overview.synced", "À jour"),
                    kind: inserted > 0 ? .success : .neutral
                )
            }
        } catch {
            /*
             * Pull-to-refresh runs inside a task SwiftUI cancels the moment the
             * gesture settles, so a perfectly normal refresh was ending in a
             * red pill reading "Annulé". A cancellation is not a failure the
             * user needs told about — the next foreground will sync anyway.
             */
            if announce, !isCancellation(error) {
                toast = ToastMessage(text: error.localizedDescription, kind: .failure)
            }
        }
        syncing = false
    }

    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let url = error as? URLError, url.code == .cancelled { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    private var flight = OverviewFlight()
    private var reading: Task<Void, Never>?
    private var readingToken = 0

    /// Lit l'apercu, ou attend celle qui est deja partie — voir
    /// `OverviewFlight`.
    func load(showSpinner: Bool = true) async {
        let need = LedgerStamp.current
        if flight.joinable(at: need), let reading {
            await reading.value
            return
        }
        readingToken += 1
        let token = readingToken
        flight.begin(at: need)
        /*
         * Non structuree, expres.
         *
         * Les quatre appelants attendent la MEME tache ; si elle etait fille
         * de l'un d'eux, l'abandon de celui-la — un tire-pour-rafraichir que
         * le doigt quitte — annulerait la lecture des trois autres.
         */
        let task = Task { await self.fetch(showSpinner: showSpinner) }
        reading = task
        await task.value
        if readingToken == token {
            reading = nil
            flight.end()
        }
    }

    private func fetch(showSpinner: Bool) async {
        /*
         * A server that cannot be reached is answered from the cache at once.
         *
         * The catch below already falls back to it, but only after the request
         * has spent its twenty seconds — twenty seconds of a spinner on a
         * screen whose figures are sitting on disk. The device ledger is
         * exempt: it is a file, and a file needs no network.
         */
        if !isLocalLedger, !Reachability.shared.online, overview == nil,
           let cached = SnapshotCache.read(client.overviewKey),
           let data = try? JSONDecoder().decode(Overview.self, from: cached.data) {
            staleSince = cached.savedAt
            state = .loaded(data)
            return
        }
        if showSpinner, case .loaded = state {} else if showSpinner { state = .loading }
        do {
            let data = try await client.overview()
            staleSince = nil
            state = .loaded(data)
            Self.publishWidgetSnapshot(data)
        } catch {
            // Same reasoning as sync: a cancelled read is not an outage, and
            // replacing a loaded screen with "Florin est injoignable" because
            // the user let go of a pull is a lie.
            guard !isCancellation(error) else { return }
            /*
             * Unreachable is not the same as having nothing to show.
             *
             * The last good payload is on disk; an hour-old balance beats an
             * error screen every time, as long as the screen says so. A bad
             * *response* — 401, 404 — is different: that is a configuration
             * problem the user has to fix, and quietly serving yesterday's
             * numbers would hide it.
             */
            let recoverable = (error as? FlorinError).map {
                if case .unreachable = $0 { return true } else { return false }
            } ?? true
            if recoverable, overview == nil,
               let cached = SnapshotCache.read(client.overviewKey),
               let data = try? JSONDecoder().decode(Overview.self, from: cached.data) {
                staleSince = cached.savedAt
                state = .loaded(data)
                return
            }
            if overview == nil { state = .failed(error.localizedDescription) }
        }
    }
}
