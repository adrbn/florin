import SwiftUI

extension Notification.Name {
    /*
     * « Donne le clavier au champ de recherche d'Activité. »
     *
     * Passer la demande par le chemin de l'onglet la rendait coûteuse : le
     * chemin porte un jeton qui change à chaque route, et l'identité de la
     * vue est ce chemin — Activité était donc reconstruite entièrement. On
     * voyait la barre disparaître en fondu puis revenir, et le champ à qui on
     * venait de donner le focus n'existait déjà plus.
     *
     * Une notification ne touche pas à l'identité : l'écran est déjà là, son
     * champ aussi, et le clavier monte.
     */
    static let florinFocusSearch = Notification.Name("florin.focusSearch")
    /// Un appui sur l'onglet déjà ouvert. L'objet porte le `TabRoute` visé.
    static let florinTabReselected = Notification.Name("florin.tabReselected")
}

/// Activité, natively — and the review queue with it.
///
/// There is no separate "à vérifier" screen because there is no separate list:
/// the queue is this list with one filter on, exactly as the web surface models
/// it. One screen means one set of gestures, one detail sheet and one place for
/// a bug to live.
struct ActivityScreen: View {
    @ObservedObject var overview: OverviewModel
    var route: (TabRoute, String) -> Void = { _, _ in }
    var onOpenSettings: () -> Void = {}
    /// Set by a link from elsewhere in the app ("À vérifier" on the dashboard).
    var startNeedsReview = false


    /// The served table when there is one, the bundled one until then: this tab
    /// can be opened before the first feed arrives, and `.empty` would draw the
    /// title and the whole list in French.
    private var t: Strings { overview.overview?.t ?? .device }

    /// Incrémenté par la loupe d'Aperçu. Seul cet écran écoute : une page de
    /// compte héberge la même liste et n'a pas à prendre le clavier avec elle.
    @State private var searchRequest = 0

    var body: some View {
        TransactionList(
            base: overview.base,
            tint: TabRoute.activity.tint,
            title: t("v2.nav.activity", "Activité"),
            locale: overview.overview?.localeTag ?? "fr-FR",
            currency: overview.overview?.currency ?? "EUR",
            t: t,
            /*
             * Approving here has to reach Aperçu too.
             *
             * Each tab holds its own copy of the ledger, so rows cleared on
             * this screen went on showing their amber chip on the dashboard —
             * the same transaction, reviewed in one place and still pending in
             * another. The overview is refetched quietly, without the spinner,
             * so the tab is already correct by the time it is opened.
             */
            onLedgerChanged: { await overview.load(showSpinner: false) },
            startNeedsReview: startNeedsReview,
            searchRequest: searchRequest,
            onProfile: onOpenSettings
        )
        .onReceive(NotificationCenter.default.publisher(for: .florinFocusSearch)) { _ in
            searchRequest += 1
        }
    }
}

/// The list itself, reused by Activité and by an account's ledger.
struct TransactionList<Banner: View>: View {
    let base: URL
    let tint: Color
    let title: String
    /*
     * The heading follows the filter.
     *
     * Opening an account fixed the title, the caption and the hero at that
     * moment, and the filter inside the sheet then changed which account's rows
     * were listed without any of them noticing — so the page said "Prêt
     * étudiant" over the PEA's transactions and its balance. The list knows
     * which account is being shown; the title should ask it rather than
     * remember what it was opened with.
     */
    private var filteredAccount: Account? {
        guard let id = model.filter.accountId else { return nil }
        return model.accounts.first { $0.id == id }
    }

    let locale: String
    let currency: String
    let t: Strings
    /// Called after anything that changes a row's stored state, so screens
    /// holding their own copy of the ledger can refetch.
    var onLedgerChanged: () async -> Void = {}
    var preset: ActivityRoute?
    var heroValue: Double?
    var heroCaption: String?
    var startNeedsReview = false
    /// Change quand on demande le clavier ; voir `florinFocusSearch`.
    var searchRequest = 0
    var showsBack = false
    var onProfile: () -> Void = {}
    /// Boutons propres à l'écran qui héberge la liste, posés à gauche des
    /// filtres. Une page de compte a des gestes que la page Activité n'a pas —
    /// ajouter une opération sur ce compte-là, le modifier — et ils appartiennent
    /// au coin, avec les autres commandes, pas au contenu.
    var extraActions: AnyView?
    /// Optional block between the hero and the filters — a portfolio summary on
    /// a broker account, nothing at all everywhere else.
    @ViewBuilder var banner: Banner

    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: ActivityModel
    @State private var draft = ""
    @State private var detail: Transaction?
    /// Le virement replié qu'on vient de toucher — voir `open(_:)`.
    @State private var movement: Transaction?
    /// La jambe demandée depuis la feuille du mouvement, ouverte une fois
    /// celle-ci refermée : deux feuilles ne se croisent pas dans la même image.
    @State private var legAfterMovement: Transaction?
    /// What a long press on a row asked for; see `TransactionMenu`.
    @State private var menuRequest: TxActionRequest?
    @State private var filtering = false
    /// Non-nil while picking rows to approve in one go.
    @State private var selection: Set<String>?
    @State private var upcomingExpanded = false
    @State private var instalmentsExpanded = false
    /// L'échéancier dont on regarde le détail.
    @State private var openPlan: LocalInstalments.Schedule?
    /// L'échéance qu'on vient de toucher, ouverte une fois l'échéancier
    /// refermé — deux feuilles à la fois, SwiftUI en escamote une.
    @State private var stepAfterPlan: Transaction?
    @FocusState private var searchFocused: Bool
    /// En éditorial, la recherche est une loupe qui s'ouvre — voir `bar`.
    @State private var searching = false

    private var editorial: Bool { FlorinPalette.selected == .editorial }
    /// Les marchands que le grand livre connaît, lus une fois : voir
    /// `LocalQueries.knownPayees`.
    @State private var knownPayees: [(name: String, key: String)] = []

    init(
        base: URL,
        tint: Color,
        title: String,
        locale: String,
        currency: String,
        t: Strings,
        onLedgerChanged: @escaping () async -> Void = {},
        preset: ActivityRoute? = nil,
        heroValue: Double? = nil,
        heroCaption: String? = nil,
        startNeedsReview: Bool = false,
        searchRequest: Int = 0,
        showsBack: Bool = false,
        onProfile: @escaping () -> Void = {},
        extraActions: AnyView? = nil,
        @ViewBuilder banner: () -> Banner = { EmptyView() }
    ) {
        self.base = base
        self.tint = tint
        self.title = title
        self.locale = locale
        self.currency = currency
        self.t = t
        self.onLedgerChanged = onLedgerChanged
        self.preset = preset
        self.heroValue = heroValue
        self.heroCaption = heroCaption
        self.startNeedsReview = startNeedsReview
        self.searchRequest = searchRequest
        self.showsBack = showsBack
        self.onProfile = onProfile
        self.extraActions = extraActions
        self.banner = banner()
        _model = StateObject(wrappedValue: ActivityModel(base: base))
    }

    @AppStorage("florin.hint.reviewLearns") private var hintDismissed = false
    /// Open by default: unlike what has not happened yet, these are waiting on
    /// the person looking at them.
    @State private var reviewExpanded = true
    /// Faux tant que l'onglet n'a pas déjà été quitté une fois.
    @State private var visited = false
    /// The rows a batch is about to validate, and the unfiled subset standing
    /// between it and the ledger.
    @State private var filing: (ids: [String], missing: [Transaction])?

    private enum Scope: Hashable { case all, expense, income, review }

    private var scope: Binding<Scope> {
        Binding(
            get: {
                if model.filter.needsReview { return .review }
                switch model.filter.direction {
                case .expense: return .expense
                case .income: return .income
                case .all: return .all
                }
            },
            set: { next in
                var filter = model.filter
                filter.needsReview = next == .review
                filter.direction = next == .expense ? .expense : (next == .income ? .income : .all)
                model.filter = filter
                Task { await model.reload() }
            }
        )
    }

    var body: some View {
        TabScaffold(tint: tint, refresh: { await model.reload() }) {
            header
            if let heroValue {
                HeroBlock(
                    // The account being shown, and its balance — both follow
                    // the filter rather than what the screen was opened with.
                    caption: filteredAccount?.name ?? heroCaption ?? title,
                    value: filteredAccount?.displayValue ?? heroValue,
                    locale: locale,
                    currency: currency,
                    size: 48
                )
                .padding(.bottom, 2)
            }
            // `Banner` is `EmptyView` on every screen but a broker account, and
            // an empty card is a stray rectangle.
            if Banner.self != EmptyView.self {
                FlorinCard { banner }
                    .padding(.horizontal, Florin.gutter)
            }
            ChipBar(options: chips, selection: scope)
            if scope.wrappedValue == .review, !pending.isEmpty { learningHint }
            /*
             * Le compte et la liste ne font qu'un.
             *
             * `TabScaffold` espace ses blocs de 30 points, ce qui est le bon
             * rythme entre deux idées — et le mauvais entre une liste et sa
             * propre légende. « 8 opérations » flottait à mi-chemin, plus près
             * des filtres au-dessus que des lignes qu'il compte.
             */
            VStack(alignment: .leading, spacing: 8) {
                summary
                list
            }
        }
        /*
         * A floating pill, clear of the tab bar.
         *
         * A full-width bar pinned to the bottom is the obvious shape, and it
         * cannot work here: the shell draws its tab bar above every tab's
         * content, so the bar rendered *behind* it and its material ghosted
         * through the glass. Sitting the controls above that zone sidesteps
         * z-order entirely — and it still has to say how many, because
         * "Valider 7" is a different decision from "Valider 1".
         */
        .overlay(alignment: .bottom) {
            if let picked = selection {
                HStack(spacing: 10) {
                    Button {
                        selection = picked.count == pending.count ? [] : Set(pending.map(\.id))
                    } label: {
                        Text(
                            picked.count == pending.count
                                ? t("v2.review.selectNone", "Aucune")
                                : t("v2.review.selectAll", "Tout")
                        )
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Florin.text)
                        .frame(width: 104, height: 54)
                        .florinGlass(in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        let ids = Array(picked)
                        /*
                         * Transfers are excluded on purpose.
                         *
                         * Money moving between two of your own accounts is not
                         * spending and has no category by design — asking for
                         * one would be the app inventing a problem and then
                         * making the person answer for it.
                         */
                        let missing = pending.filter {
                            picked.contains($0.id) && $0.categoryName == nil && !$0.isTransfer
                        }
                        withAnimation(.snappy(duration: 0.2)) { selection = nil }
                        guard missing.isEmpty else {
                            filing = (ids, missing)
                            return
                        }
                        Task {
                            await model.approve(ids, t: t)
                            await onLedgerChanged()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 16, weight: .bold))
                            Text(
                                t("v2.review.approveCount", "Valider {count}",
                                  ["count": picked.count])
                            )
                            .font(.system(size: 17, weight: .semibold))
                        }
                        .foregroundStyle(Florin.onAccent)
                        // Takes the rest of the row: it is the action, and a
                        // thumb reaching the bottom of the screen should not
                        // have to aim.
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .background(Florin.positive, in: Capsule())
                        .shadow(color: .black.opacity(0.4), radius: 14, y: 6)
                    }
                    .buttonStyle(.plain)
                    .disabled(picked.isEmpty)
                    .opacity(picked.isEmpty ? 0.4 : 1)
                }
                .padding(.horizontal, Florin.gutter)
                // Right on top of the tab bar: the two together read as one
                // control zone, and it keeps the list visible above them.
                .padding(.bottom, 86)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(isPresented: $filtering) {
            FilterSheet(
                filter: $model.filter,
                accounts: model.accounts,
                categories: model.categories,
                t: t
            ) {
                Task { await model.reload() }
            }
        }
        .task {
            if startNeedsReview { model.filter.needsReview = true }
            if let preset {
                model.filter.accountId = preset.accountId
                model.filter.categoryId = preset.categoryId
            }
            if model.rows.isEmpty { await model.reload() }
            if let store = LocalStore.shared {
                knownPayees = (try? LocalQueries.knownPayees(store.database)) ?? []
            }
        }
        .reloadsOnLedgerChange { await model.reload() }
        // Une question posée replie les deux volets d'attente : voir
        // `EditorialActivity`, qui porte les mêmes et pour la même raison.
        .onChange(of: model.filter.search) { _, text in
            guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            withAnimation(.snappy(duration: 0.2)) {
                upcomingExpanded = false
                instalmentsExpanded = false
            }
        }
        .onChange(of: searchRequest) { _, _ in searchFocused = true }
        /*
         * Revenir sur un filtre qui ne montre plus rien.
         *
         * On vérifie la dernière ligne de la file, l'écran se vide, et « À
         * vérifier » reste accroché : au retour sur l'onglet, « Aucune
         * opération » sous un filtre qu'on ne se rappelle plus avoir posé.
         * C'est un cul-de-sac, et il ment — le grand livre n'est pas vide,
         * c'est la file qui l'est.
         *
         * Jamais à la première venue : un lien profond pose le filtre et la
         * page n'a encore rien chargé, donc un compte à zéro n'y veut rien
         * dire. Et jamais tant qu'une ligne reste à l'écran — se défiltrer
         * sous le doigt de qui range sa file lui retirerait le moment où elle
         * se vide, qui est justement celui qu'il cherchait.
         */
        .onAppear {
            defer { visited = true }
            guard visited, model.filter.needsReview,
                  model.reviewCount == 0, pending.isEmpty else { return }
            model.filter.needsReview = false
            Task { await model.reload() }
        }
        .transactionActions(
            request: $menuRequest,
            categories: model.categories,
            accounts: model.accounts,
            locale: locale,
            currency: currency,
            t: t,
            onPatch: { tx, patch in
                await model.apply(patch, to: tx.id, t: t)
                await onLedgerChanged()
            },
            onDelete: { tx in
                await model.delete(tx.id, t: t)
                await onLedgerChanged()
            },
            onAttach: { tx, accountId in
                await model.attachTransfer(tx.id, to: accountId, t: t)
                await onLedgerChanged()
            },
            onRefunded: {
                await model.reload()
                await onLedgerChanged()
            },
            isLocalLedger: model.isLocalLedger
        )
        .sheet(item: $openPlan, onDismiss: {
            if let step = stepAfterPlan {
                stepAfterPlan = nil
                detail = step
            }
        }) { plan in
            InstalmentPlanSheet(
                plan: plan, locale: locale, currency: currency, t: t,
                onOpen: { stepAfterPlan = $0 },
                onForget: {
                    model.toast = ToastMessage(
                        text: t("v2.instalments.forgotten", "Échéancier supprimé"), kind: .success
                    )
                    Task { await model.reload() }
                },
                categories: model.categories
            )
        }
        .sheet(item: $movement, onDismiss: {
            if let leg = legAfterMovement {
                legAfterMovement = nil
                detail = leg
            }
        }) { tx in
            MovementSheet(
                tx: tx, locale: locale, currency: currency, t: t,
                onOpenLeg: { legAfterMovement = tx },
                onDeleteBoth: {
                    await model.delete(tx.id, t: t)
                    // Les deux, ou aucune : une seule laisse un demi-virement,
                    // qui déséquilibre deux soldes au lieu d'un.
                    if let other = tx.transferCounterId {
                        await model.delete(other, t: t)
                    }
                    await onLedgerChanged()
                }
            )
        }
        .sheet(item: $detail) { tx in
            TransactionDetailSheet(
                tx: tx,
                categories: model.categories,
                accounts: model.accounts,
                locale: locale,
                currency: currency,
                t: t,
                onPatch: { patch in
                    await model.apply(patch, to: tx.id, t: t)
                    await onLedgerChanged()
                },
                onDelete: {
                    await model.delete(tx.id, t: t)
                    await onLedgerChanged()
                },
                onAttachTransfer: { accountId in
                    await model.attachTransfer(tx.id, to: accountId, t: t)
                    await onLedgerChanged()
                },
                isLocalLedger: model.isLocalLedger
            )
        }
        .sheet(isPresented: Binding(
            get: { filing != nil },
            set: { if !$0 { filing = nil } }
        )) {
            if let batch = filing {
                ReviewCategorySheet(
                    transactions: batch.missing,
                    categories: model.categories,
                    locale: locale,
                    currency: currency,
                    t: t,
                    onAssign: { id, categoryId in
                        await model.apply(TxPatch(categoryId: .some(categoryId)), to: id, t: t)
                    },
                    onFinish: {
                        let ids = batch.ids
                        filing = nil
                        Task {
                            await model.approve(ids, t: t)
                            await onLedgerChanged()
                        }
                    }
                )
            }
        }
        .florinToast($model.toast)
    }

    // MARK: - Pieces

    /*
     * Why this queue is worth the minute it costs.
     *
     * Florin has no rule engine and no model: it copies what the user has
     * already decided. That makes the first weeks feel like unpaid work — you
     * file thirty rows and nothing files itself — unless somebody says what the
     * filing is *for*. Said once, in the queue, next to the rows it is about,
     * and dismissible for good: an explanation that cannot be turned off stops
     * being an explanation and becomes furniture.
     */
    @ViewBuilder
    private var learningHint: some View {
        if !hintDismissed {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "wand.and.sparkles")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Florin.accent)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(t("v2.review.learnsTitle", "Florin apprend de vous"))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Florin.text)
                    Text(
                        t(
                            "v2.review.learnsBody",
                            "Chaque opération que vous classez ici devient un modèle. La prochaine fois qu'un libellé semblable arrive, il est classé tout seul."
                        )
                    )
                    .font(.system(size: 12.5))
                    .foregroundStyle(Florin.text2)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button {
                    withAnimation(.snappy(duration: 0.2)) { hintDismissed = true }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Florin.text3)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(14)
            .florinSurface()
            .padding(.horizontal, Florin.gutter)
            .padding(.bottom, 4)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    private var chips: [(value: Scope, label: String, badge: Int)] {
        [
            (.all, t("v2.activity.all", "Tout"), 0),
            (.expense, t("v2.activity.expenses", "Dépenses"), 0),
            (.income, t("v2.activity.income", "Entrées"), 0),
            (.review, t("v2.review.title", "À vérifier"), model.reviewCount),
        ]
    }

    private var header: some View {
        VStack(spacing: 0) {
            bar
            if editorial, searching {
                searchField
                    .padding(.horizontal, Ed.gutter)
                    .padding(.top, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            searchHints
        }
        /*
         * L'écart sous le bandeau, moins celui que la colonne ajoute.
         *
         * `TabScaffold` espace ses blocs de 30 pt : le bandeau rendait 24 de
         * plus, donc cinquante-quatre points de blanc entre les pictogrammes
         * et la pastille du compte. C'est le haut de la page, l'endroit le
         * plus cher de l'écran, et il ne portait rien. Le négatif reprend ce
         * que la pile ajoute — ce n'est pas élégant, mais l'écart appartient à
         * la colonne et se corrige donc là où on le voit.
         */
        .padding(.bottom, editorial ? -16 : (heroValue == nil ? 14 : 24))
    }

    private var bar: some View {
        TopBar(onProfile: { showsBack ? dismiss() : onProfile() }, back: showsBack) {
            /*
             * Une loupe, pas un champ posé en travers du bandeau.
             *
             * Le champ permanent est juste sur l'onglet Activité d'Obsidienne,
             * où chercher EST la page. En éditorial l'onglet s'ouvre sur une
             * loupe et déroule le champ sous le bandeau ; la fiche d'un compte
             * gardait le champ, donc trois pictogrammes différents pour les
             * deux mêmes gestes selon l'écran où l'on se trouvait.
             */
            if editorial {
                EdIconButton(
                    symbol: "magnifyingglass",
                    label: t("v2.common.search", "Rechercher")
                ) {
                    withAnimation(EdMotion.spring) { searching.toggle() }
                    searchFocused = searching
                    if !searching, !draft.isEmpty { draft = ""; commitSearch("") }
                }
                .padding(.leading, -10)
            } else {
                searchField
            }
        } trailing: {
            /*
             * The corner is the filters, and stays the filters.
             *
             * It briefly held the "select rows" affordance instead, which made
             * the one control on the screen change meaning depending on whether
             * the queue happened to be empty — the filter button has to be
             * where it always is. Selecting is entered from the queue's own
             * header, next to the thing it acts on. While picking, the corner
             * is the way out.
             */
            if selection != nil {
                CircleButton(symbol: "xmark", size: 44) {
                    withAnimation(.snappy(duration: 0.2)) { selection = nil }
                }
            } else {
                HStack(spacing: editorial ? 0 : 8) {
                    // L'ordre d'Activité : le filtre, puis ce que l'écran
                    // ajoute. Le filtre est le même bouton au même endroit sur
                    // les deux pages, et c'est à ça qu'on le reconnaît.
                    if editorial {
                        filterButton
                        if let extraActions { extraActions }
                    } else {
                        if let extraActions { extraActions }
                        filterButton
                    }
                }
            }
        }
    }

    /*
     * Ce qu'on cherche, proposé pendant qu'on le tape.
     *
     * Un nom de marchand se tape en entier avant de rendre une page, et une
     * lettre de travers rend une liste vide — qui se lit « tu n'as jamais
     * acheté là » alors qu'elle dit « ce n'est pas écrit comme ça ». Les
     * pastilles répondent avec ce que le grand livre contient vraiment, et le
     * champ vide propose les plus fréquents, parce que c'est presque toujours
     * l'un d'eux.
     *
     * Une catégorie ne se cherche pas en texte : son nom n'est écrit sur
     * aucune ligne. Sa pastille pose donc le filtre, ce que la feuille des
     * filtres faisait en trois tapes.
     */
    @ViewBuilder
    private var searchHints: some View {
        SuggestionPills(items: searchItems, inset: Florin.gutter) { picked in
            if let id = picked.id.hasPrefix(Self.categoryPill)
                ? String(picked.id.dropFirst(Self.categoryPill.count)) : nil {
                draft = ""
                model.filter.categoryId = model.filter.categoryId == id ? nil : id
                searchFocused = false
                commitSearch("")
            } else {
                draft = picked.label
                searchFocused = false
                commitSearch(picked.label)
            }
        }
        .padding(.top, searchItems.isEmpty ? 0 : 10)
    }

    /// Ce qui distingue une catégorie d'un marchand dans la bande : les deux
    /// portent un identifiant, et seule une catégorie pose un filtre.
    /// Calculée, parce qu'un type générique ne stocke pas de statique.
    private static var categoryPill: String { "cat:" }

    private var searchItems: [SuggestionPills.Item] {
        guard searchFocused else { return [] }
        let typed = draft.trimmingCharacters(in: .whitespaces)
        let key = MerchantNames.key(typed)
        let merchants = knownPayees
            .filter { key.isEmpty || $0.key.contains(key) }
            .prefix(3)
            .map { merchant -> SuggestionPills.Item in
                let face = MerchantLogos.shared.face(for: merchant.name)
                return SuggestionPills.Item(
                    id: merchant.key, label: merchant.name,
                    emoji: face?.emoji, logo: face?.logo,
                    chosen: merchant.key == key
                )
            }
        let needle = Self.fold(typed)
        let matched = needle.isEmpty
            ? []
            : model.categories
                .filter { Self.fold($0.name).contains(needle) }
                .prefix(2)
                .map {
                    SuggestionPills.Item(
                        id: Self.categoryPill + $0.id, label: $0.name, emoji: $0.emoji,
                        chosen: model.filter.categoryId == $0.id
                    )
                }
        return merchants + matched
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// La liste répond à une question posée : une recherche, ou un filtre.
    private var narrowed: Bool {
        model.filter.isFiltered
            || !model.filter.search.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var filterButton: some View {
        ZStack(alignment: .topTrailing) {
            if editorial {
                // Le point sur la loupe des filtres dit qu'une liste est
                // tronquée sans qu'on ait à ouvrir la feuille. Même paire de
                // symboles que l'onglet Activité.
                EdIconButton(
                    symbol: model.filter.activeCount > 0
                        ? "line.3.horizontal.decrease.circle.fill"
                        : "line.3.horizontal.decrease",
                    label: t("v2.filters.title", "Filtres")
                ) { filtering = true }
            } else {
                CircleButton(symbol: "line.3.horizontal.decrease", size: 44) { filtering = true }
            }
            if model.filter.activeCount > 0, !editorial {
                Text("\(model.filter.activeCount)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Florin.accent, in: Capsule())
                    .offset(x: 3, y: -2)
            }
        }
        .accessibilityLabel(t("v2.filters.title", "Filtres"))
    }

    /// A real text field, not a button that opens one.
    ///
    /// The web surface put search behind a sheet, which on a phone means two
    /// taps and a layer of chrome before you can type a merchant's name — the
    /// single most common thing anyone does on a ledger.
    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Florin.text3)
            TextField(t("v2.common.search", "Rechercher"), text: $draft)
                .font(.system(size: 15))
                .foregroundStyle(Florin.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit { commitSearch(draft) }
            // Effacer sans viser la touche retour arrière : la croix rend la
            // page entière d'un geste, et garde le clavier pour la suite.
            if !draft.isEmpty {
                Button {
                    draft = ""
                    commitSearch("")
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(Florin.text3)
                        .frame(width: 32, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t("v2.common.clear", "Effacer"))
                .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.18), value: draft.isEmpty)
        .padding(.leading, 16)
        .padding(.trailing, draft.isEmpty ? 16 : 6)
        .frame(height: 44)
        .frame(maxWidth: .infinity)
        .florinGlass(in: Capsule())
        // Un champ de texte ne fait que la hauteur de sa ligne : dans une
        // capsule de 44 points, viser au-dessus ou au-dessous du texte, ou la
        // loupe, ne faisait rien. La capsule entière donne le clavier.
        .contentShape(Capsule())
        .onTapGesture { searchFocused = true }
        // Debounced: firing a query per keystroke over a LAN server means the
        // list flickers through four intermediate result sets on the way to
        // "carrefour".
        .onChange(of: draft) { _, value in
            Task {
                try? await Task.sleep(for: .milliseconds(320))
                guard value == draft, value != model.filter.search else { return }
                commitSearch(value)
            }
        }
    }

    private func commitSearch(_ value: String) {
        model.filter.search = value
        Task { await model.reload() }
    }

    private var summary: some View {
        HStack {
            Text(t("v2.activity.count", "{count} opérations", ["count": model.total]))
            Spacer()
            /*
             * Ce que pèse la liste qu'on regarde.
             *
             * « 95 opérations » dit combien, jamais combien ça fait — et
             * chercher un marchand, c'est presque toujours demander la
             * seconde. Le total vient de la requête, pas des lignes chargées,
             * sinon il ne compterait que la première page.
             *
             * Seulement quand la liste est resserrée : le solde net de tout
             * le grand livre ne répond à aucune question, et la somme d'une
             * page de virements internes encore moins.
             */
            if narrowed, let sum = model.sum {
                Text(Money.string(sum, locale: locale, currency: currency))
                    .monospacedDigit()
                    .foregroundStyle(sum < 0 ? Florin.negative : Florin.positive)
            }
            if model.loading { ProgressView().controlSize(.mini) }
            /*
             * Selecting works on the tab that is only about selecting.
             *
             * The control lived in the header of the inline queue, and that
             * header exists only when the queue is a section of a longer list —
             * so opening the "À vérifier" tab, the one place where every row is
             * waiting on a decision, left no way to pick several and validate
             * them at once. The floating bar was already built for it.
             */
            if scope.wrappedValue == .review, !pending.isEmpty {
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    withAnimation(.snappy(duration: 0.2)) {
                        selection = selection == nil ? [] : nil
                    }
                } label: {
                    Text(
                        selection == nil
                            ? t("v2.review.selectMany", "Sélectionner")
                            : t("v2.review.selectDone", "Désélectionner")
                    )
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Florin.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(Florin.text3)
        .padding(.horizontal, Florin.gutter)
    }

    @ViewBuilder
    private var list: some View {
        if let failure = model.failure, model.rows.isEmpty {
            emptyState(symbol: "wifi.exclamationmark", text: failure)
        } else if model.rows.isEmpty && !model.loading {
            emptyState(symbol: "tray", text: t("v2.activity.empty", "Aucune opération"))
        } else {
            VStack(alignment: .leading, spacing: 22) {
                /*
                 * The queue floats to the top of its own section.
                 *
                 * Interleaved by date, four rows needing a decision sat between
                 * twenty that did not, and the only thing distinguishing them
                 * was a caption. Anything asking for an action belongs in one
                 * place at the top — the rows are excluded from the day groups
                 * below so nothing is listed twice.
                 */
                /*
                 * What has not happened yet, folded away above what has.
                 *
                 * These are dated in the future — a bank publishes a direct
                 * debit days before taking it — so by date they land at the
                 * very top of the list, ahead of everything real. They are
                 * already out of every total; this keeps them out of the way
                 * without hiding them.
                 */
                /*
                 * Twelve points apart, like the dashboard.
                 *
                 * Two folded groups stacked at the list's own 22-point rhythm
                 * read as two sections of the screen rather than as two lines
                 * of the same waiting room.
                 */
                VStack(spacing: editorial ? 14 : 12) {
                    if !upcoming.isEmpty {
                        if editorial {
                            EdFold(
                                title: t(
                                    "v2.activity.upcomingCount", "{count} à venir",
                                    ["count": upcoming.count]
                                ),
                                total: upcoming.reduce(0) { $0 + $1.amount },
                                locale: locale, currency: currency,
                                open: $upcomingExpanded, inverse: false
                            ) {
                                ForEach(Array(upcoming.enumerated()), id: \.element.id) { index, tx in
                                    if index > 0 { EdRule() }
                                    row(tx, folded: true)
                                }
                            }
                        } else {
                            UpcomingGroup(
                                transactions: upcoming,
                                locale: locale,
                                currency: currency,
                                t: t,
                                expanded: $upcomingExpanded
                            ) { tx in
                                row(tx, folded: true)
                            }
                        }
                    }

                    /*
                     * Un achat par ligne, pas une échéance par ligne.
                     *
                     * Le pli annonçait « 10 opérations » et en listait dix,
                     * toutes au même niveau : les quatre échéances d'un voyage
                     * mêlées aux quatre d'un flacon de parfum, à un jour près
                     * les unes des autres. Or il n'y avait pas dix dépenses à
                     * venir, il y avait trois achats — et c'est de l'achat
                     * qu'on se souvient, pas de sa troisième mensualité.
                     *
                     * Le total du pli est ce qu'il reste à payer, somme des
                     * échéances non encore prélevées ; chaque ligne ouvre son
                     * échéancier.
                     */
                    if !schedules.isEmpty {
                        if editorial {
                            EdFold(
                                title: t(
                                    "v2.activity.instalmentPlanCount",
                                    "{count} en plusieurs fois",
                                    ["count": livePlanCount]
                                ),
                                total: -schedules.reduce(0) { $0 + $1.remaining },
                                locale: locale, currency: currency,
                                open: $instalmentsExpanded, inverse: true
                            ) {
                                ForEach(Array(schedules.enumerated()), id: \.element.id) { index, plan in
                                    if index > 0 { EdRule() }
                                    Button {
                                        guard !EdGesture.shared.swiping,
                                              !EdGesture.shared.scrubbing else { return }
                                        UISelectionFeedbackGenerator().selectionChanged()
                                        openPlan = plan
                                    } label: {
                                        InstalmentPlanRow(
                                            plan: plan, locale: locale,
                                            currency: currency, t: t
                                        )
                                    }
                                    .buttonStyle(.edPress)
                                }
                            }
                        } else {
                            UpcomingGroup(
                                items: schedules,
                                total: -schedules.reduce(0) { $0 + $1.remaining },
                                locale: locale,
                                currency: currency,
                                t: t,
                                symbol: "calendar",
                                caption: t(
                                    "v2.activity.instalmentPlanCount",
                                    "{count} paiements en plusieurs fois",
                                    ["count": livePlanCount]
                                ),
                                expanded: $instalmentsExpanded
                            ) { plan in
                                Button {
                                    guard !EdGesture.shared.swiping,
                                          !EdGesture.shared.scrubbing else { return }
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    openPlan = plan
                                } label: {
                                    InstalmentPlanRow(
                                        plan: plan, locale: locale, currency: currency, t: t
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    /*
                     * The same shape the dashboard uses.
                     *
                     * This was an eyebrow, a count in a capsule, two link-sized
                     * actions and an always-open list — a fourth way of
                     * presenting a group of transactions on a screen that
                     * already had three. The dashboard folds its queue into one
                     * line you can open; so does this, from the same component,
                     * so the two read as the same thing seen twice.
                     */
                    if !pending.isEmpty, !model.filter.needsReview {
                        if editorial {
                            /*
                             * Le troisième volet, et le seul qui attend une
                             * décision.
                             *
                             * Il était resté en Obsidienne sous les deux
                             * autres : une carte cerclée, un rond
                             * d'interrogation, des pastilles prune et deux
                             * liens de douze points — quatre façons de dire
                             * « à vérifier » sur un écran qui n'en a qu'une.
                             * C'est le même pli que « à venir », parce que
                             * c'est la même chose : un groupe qu'on déplie.
                             *
                             * En clair, pas en négatif : le noir plein est
                             * réservé au chiffre-clé de l'écran, et trois
                             * cartes noires empilées n'en désignent plus
                             * aucune.
                             */
                            EdFold(
                                title: t(
                                    "v2.review.toCheckCount", "{count} à vérifier",
                                    ["count": max(model.reviewCount, pending.count)]
                                ),
                                total: pending.reduce(0) { $0 + $1.amount },
                                locale: locale, currency: currency,
                                open: $reviewExpanded, inverse: false
                            ) {
                                ForEach(Array(pending.enumerated()), id: \.element.id) { index, tx in
                                    if index > 0 { EdRule() }
                                    row(tx)
                                }
                                EdRule()
                                edQueueActions
                            }
                        } else {
                        UpcomingGroup(
                            transactions: pending,
                            locale: locale,
                            currency: currency,
                            t: t,
                            symbol: "questionmark.circle",
                            tint: Florin.warn,
                            caption: t(
                                "v2.review.toCheckCount", "{count} à vérifier",
                                // The ledger's count, not this page's — they
                                // differ until every page is loaded, and the
                                // smaller of the two is the misleading one.
                                ["count": max(model.reviewCount, pending.count)]
                            ),
                            footer: AnyView(queueActions),
                            expanded: $reviewExpanded
                        ) { tx in
                            row(tx)
                        }
                        }
                    }
                }
                .padding(.horizontal, editorial ? Ed.gutter : Florin.gutter)

                ForEach(days, id: \.key) { day in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Eyebrow(text: DayLabel.string(day.date, locale: locale, t: t))
                            Spacer()
                            AmountText(
                                value: day.total, locale: locale, currency: currency,
                                decimals: false, signed: true, tone: .muted, size: 11.5,
                                weight: .semibold
                            )
                        }
                        .padding(.horizontal, editorial ? Ed.gutter : Florin.gutter)
                        .edEnterIfEditorial()

                        RowGroup {
                            ForEach(Array(day.rows.enumerated()), id: \.element.id) { index, tx in
                                if index > 0 { Hairline() }
                                row(tx).edEnterIfEditorial()
                            }
                        }
                        .padding(.horizontal, editorial ? Ed.gutter : Florin.gutter)
                    }
                }

                if model.hasMore {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .task { await model.loadMore() }
                }
            }
        }
    }

    /*
     * Les deux mêmes gestes, sans couleur.
     *
     * En éditorial un lien est un mot souligné — c'est ce que fait déjà
     * « Dépensé » sur le Plan. L'accent y sert d'alarme, pas de bouton, et
     * deux liens prune au bas d'une liste en noir et blanc tiraient l'œil
     * plus fort que les cinq opérations qu'ils servent.
     */
    private var edQueueActions: some View {
        HStack(spacing: 10) {
            Spacer()
            Button {
                edOpen {
                    UISelectionFeedbackGenerator().selectionChanged()
                    withAnimation(.snappy(duration: 0.2)) {
                        selection = selection == nil ? [] : nil
                    }
                }
            } label: {
                Text(
                    selection == nil
                        ? t("v2.review.selectMany", "Sélectionner")
                        : t("v2.review.selectDone", "Désélectionner")
                )
                .underline()
            }
            .buttonStyle(.edPress)

            Text("·").foregroundStyle(Florin.text3)

            Button {
                edOpen { scope.wrappedValue = .review }
            } label: {
                Text(t("v2.common.seeAll", "Tout voir")).underline()
            }
            .buttonStyle(.edPress)
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(Florin.text)
        .padding(.top, 14)
    }

    /// Select several, or open the tab that holds them all.
    private var queueActions: some View {
        HStack(spacing: 10) {
            Spacer()
            Button {
                UISelectionFeedbackGenerator().selectionChanged()
                // The same control has to be the way out, or it sits there
                // repeating an instruction the user has already followed.
                withAnimation(.snappy(duration: 0.2)) {
                    selection = selection == nil ? [] : nil
                }
            } label: {
                Text(
                    selection == nil
                        ? t("v2.review.selectMany", "Sélectionner")
                        : t("v2.review.selectDone", "Désélectionner")
                )
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Florin.accent)
            }
            .buttonStyle(.plain)

            Text("·")
                .font(.system(size: 12))
                .foregroundStyle(Florin.text3)

            Button {
                scope.wrappedValue = .review
            } label: {
                Text(t("v2.common.seeAll", "Tout voir"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Florin.accent)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, Florin.gutter)
        .padding(.vertical, 11)
    }

    /*
     * Une tuile repliée est un mouvement, pas une opération.
     *
     * Le pli garde la jambe qui sort et lui confie le nom du compte d'arrivée ;
     * c'est à ce nom qu'on reconnaît une tuile de virement, et c'est lui qui
     * décide quelle feuille s'ouvre. Les lignes montrées seules — une liste
     * filtrée par compte — n'en ont pas, et gardent leur feuille d'opération.
     */
    private func open(_ tx: Transaction) {
        /*
         * Un doigt qui revenait en arrière n'a rien ouvert.
         *
         * Les balayages de cette app sont des `simultaneousGesture` — « que
         * les deux gagnent » — et rien n'annule un bouton sous le doigt : un
         * retour balayé depuis la fiche d'un compte dépilait l'écran ET
         * ouvrait l'opération, par-dessus l'écran d'après.
         *
         * Le refus se lit ici, pas dans le style. Un `PrimitiveButtonStyle`
         * avec son propre `DragGesture` saurait dire non, mais à zéro point
         * de seuil il prend le pas sur le défilement des listes, et plus
         * aucun onglet ne défilait. `edSwipeBack` lève déjà le drapeau et ne
         * le baisse qu'un quart de seconde après la fin du geste, soit bien
         * après ce relâcher.
         */
        guard !EdGesture.shared.swiping, !EdGesture.shared.scrubbing else { return }
        if tx.isPairedTransfer { movement = tx } else { detail = tx }
    }

    private func row(_ tx: Transaction, folded: Bool = false) -> some View {
        let picking = selection != nil && tx.needsReview
        let picked = selection?.contains(tx.id) == true

        return Button {
            guard picking else { return open(tx) }
            UISelectionFeedbackGenerator().selectionChanged()
            if picked { selection?.remove(tx.id) } else { selection?.insert(tx.id) }
        } label: {
            TransactionRowView(
                hideUpcomingChip: folded, tx: tx, locale: locale, currency: currency, t: t
            )
                /*
                 * The row paints nothing.
                 *
                 * A tint on the row sat inside the card's clip as a second
                 * rounded shape with its own apparent radius, and the two never
                 * agreed. The queue's card carries the colour now — one shape,
                 * one radius, by construction. The amber chip beside the amount
                 * still marks a lone review row inside an untinted day group.
                 *
                 * Padding first, overlay second: the other way round the tick
                 * aligns to the content's own leading edge and lands on top of
                 * the category bubble instead of in the gutter just opened.
                 */
                .padding(.leading, picking ? 38 : 0)
                .overlay(alignment: .leading) {
                    if picking {
                        Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 21))
                            .foregroundStyle(picked ? Florin.positive : Florin.text3)
                            .padding(.leading, 16)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
        }
        .buttonStyle(.plain)
        .transactionMenu(
            tx, t: t, locale: locale, currency: currency,
            canTransfer: !tx.isTransfer && tx.amount < 0 && model.accounts.count > 1,
            request: $menuRequest,
            isLocalLedger: model.isLocalLedger
        )
        .animation(.snappy(duration: 0.2), value: picking)
    }

    private func emptyState(symbol: String, text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 28)).foregroundStyle(Florin.text3)
            Text(text).font(.system(size: 14)).foregroundStyle(Florin.text2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private struct Day {
        let key: String
        let date: Date
        /// Les virements déjà repliés : ce que la journée montre.
        let rows: [Transaction]
        /// La somme d'avant le pli. Une paire pèse zéro — ses deux jambes
        /// s'annulent — mais la ligne qu'on en garde porte encore son
        /// montant, et la laisser compter ferait d'un aller-retour nul une
        /// journée en négatif.
        let total: Double
    }

    /// Grouped on the *local* day, not the ISO string's date part: a
    /// transaction booked at 23:30 UTC belongs to tomorrow in Paris, and
    /// grouping on the prefix produced two separate "Hier" headings.
    /// Every loaded row awaiting a decision, newest first.
    ///
    /// Deliberately uncapped. It was capped at six on the theory that the
    /// section is a prompt rather than the queue itself, and that was wrong on
    /// its own terms: the header said nine, the list showed six, and approving
    /// three left it still showing six. A queue you cannot see the end of is
    /// not a queue. What the page has not fetched yet is what "Tout voir" is
    /// for.
    private var pending: [Transaction] {
        model.rows.filter { $0.needsReview && !$0.isUpcoming }
    }

    /*
     * Tout ce que la banque n'a pas encore écrit, plié en une ligne.
     *
     * Le pli est un récapitulatif, pas un classement : il dit combien
     * d'argent est engagé sans être comptabilisé. Une carte présentée
     * aujourd'hui y figure donc *et* reste dans le groupe de sa journée,
     * marquée « En attente », parce qu'elle a bien été dépensée aujourd'hui.
     * Réservé aux seules dates à venir, le pli se vidait et disparaissait de
     * l'écran dès que tout était daté du jour.
     *
     * Seules les lignes encore à venir sortent des groupes de journée — voir
     * `days` : sinon le prélèvement de demain ouvrirait un « DEMAIN » en tête
     * de liste, au-dessus de ce qui s'est réellement passé.
     */
    private var upcoming: [Transaction] {
        model.rows.filter { $0.isUpcoming && !$0.isInstalment }
    }

    /*
     * Les échéances d'un achat payé en plusieurs fois, à part.
     *
     * Une opération en prévision est une promesse de la banque : elle arrive,
     * on n'y peut rien, et on veut la voir. Une échéance est une décision
     * prise le jour de l'achat, connue d'avance et sans surprise — la ranger
     * avec les autres faisait d'un achat en quatre fois quatre nouvelles.
     *
     * Même composant, donc même pli et même total ; un autre glyphe et une
     * autre phrase, parce que ce n'est pas la même attente.
     */
    private var instalments: [Transaction] {
        model.rows.filter { $0.isScheduled && $0.isInstalment }
    }

    /*
     * Les soldés aussi, en queue de liste.
     *
     * Un achat fini sortait des deux listes d'un coup : avec lui partaient ce
     * qu'il a coûté, ses frais et son taux annuel — le seul chiffre que ce
     * module calcule, et qu'on ne vient relire qu'une fois l'achat derrière
     * soi. Il ne réclame plus rien, donc il ne monte pas : il attend sous
     * ceux qui courent, dans l'ordre où ils arrivent.
     *
     * Le compte du pli est celui des lignes qu'il contient : un en-tête qui
     * annonce trois et en déplie cinq se lit comme une erreur.
     *
     * ponytail: tous les soldés, sans borne d'ancienneté. S'ils se comptent
     * un jour par dizaines, c'est à l'onglet Analyse de les reprendre, pas à
     * ce pli de les empiler.
     */
    private var schedules: [LocalInstalments.Schedule] {
        let shown = model.schedules.filter { $0.matches(model.filter) }
        return shown.filter { !$0.isOver } + shown.filter(\.isOver)
    }

    /// Ce que le pli annonce : ce qui reste à payer, puisque c'est de cela
    /// que parle son total. Tout soldé, il compte ce qu'il garde plutôt que
    /// d'annoncer zéro au-dessus de lignes bien présentes.
    private var livePlanCount: Int {
        let live = schedules.filter { !$0.isOver }.count
        return live > 0 ? live : schedules.count
    }

    private var days: [Day] {
        var order: [String] = []
        var buckets: [String: [Transaction]] = [:]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let pinned = Set(pending.map(\.id))
        // Ce qui n'a pas encore eu lieu a son groupe au-dessus : laisser le
        // prélèvement de demain ici ouvrirait un « DEMAIN » en tête de liste.
        // Le reste du pli — les cartes présentées, datées d'aujourd'hui ou
        // d'hier — appartient à sa journée et y est compté.
        // L'échéance du jour garde sa journée — voir `ActivityModel.regroup`.
        let announced = Set(upcoming.filter { $0.isToCome && !$0.isAwaited }.map(\.id))
            .union(instalments.filter(\.isToCome).map(\.id))
        for tx in model.rows
        where !(pinned.contains(tx.id) && !model.filter.needsReview)
            && !announced.contains(tx.id) {
            let key = formatter.string(from: tx.day)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(tx)
        }
        return order.compactMap { key in
            guard let rows = buckets[key], let first = rows.first else { return nil }
            return Day(
                key: key, date: first.day,
                rows: TransferPairs.collapsed(rows),
                total: rows.reduce(0) { $0 + $1.amount }
            )
        }
    }
}
