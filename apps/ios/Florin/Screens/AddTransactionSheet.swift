import SwiftUI

/// Record a transaction from the phone — or change one already recorded.
///
/// The amount is the hero of this sheet, so it gets hero treatment: large,
/// centred, and focused on open. `.decimalPad` is deliberate — `.numberPad`
/// has no separator key, which is exactly the key you need to type 12,40.
///
/// One sheet, two verbs. Editing used to be a `Form` of four fields — payee,
/// amount, date, note — in the system's grey slabs: a different screen, in a
/// different material, offering less than the screen that had created the row.
/// Everything chosen when adding was then unchangeable. The sign was typed as
/// a minus in front of the amount, the account and the category were simply
/// absent, and "en prévision" could be switched on at birth and never off —
/// so a payment entered ahead of the bank stayed out of the balance for good.
/// Two sheets could not be kept in step; there is no longer a second one.
struct AddTransactionSheet: View {
    let accounts: [Account]
    let categories: [Category]
    let localeTag: String
    let currency: String
    let t: Strings
    var submit: (NewTransaction) async throws -> Void = { _ in }
    var onTransfer: (NewTransfer) async throws -> Void = { _ in }
    var onInstalments: (InstalmentPlan) async throws -> Void = { _ in }
    /// Changing a row rather than creating one. Everything below reads the
    /// same; only the title and what `save` calls differ.
    var editing: Transaction?
    var onPatch: (TxPatch) async -> Void = { _ in }
    /// The account the sheet was opened from, when it was opened from one.
    /// Without it the only entry point was the dashboard, which always started
    /// on the first account in the list — so adding a row to anything else
    /// meant knowing to open a menu three rows down.
    var presetAccountId: String?
    /// The device's own ledger. Only there can a row wait for the bank, and
    /// only there can an edit move a row to another account: the server's
    /// PATCH knows neither verb and drops what it does not recognise.
    var isLocalLedger = false

    @Environment(\.dismiss) private var dismiss
    @FocusState private var amountFocused: Bool
    @FocusState private var payeeFocused: Bool

    /*
     * Three things a row can be, not two.
     *
     * Without a transfer, moving money to savings has to be entered as an
     * expense that is not one — it shrinks the account it left, never fills
     * the account it reached, and lands in a budget as spending. The sign
     * toggle was the whole vocabulary; this adds the third word.
     */
    private enum Kind { case expense, income, transfer }
    @State private var kind: Kind
    @State private var toAccountId = ""
    private var isExpense: Bool { kind == .expense }
    @State private var amount: String
    @State private var payee: String
    @State private var accountId: String
    @State private var categoryId: String
    @State private var date: Date
    @State private var memo: String
    @State private var upcoming: Bool
    /// Tant que personne n'a touché l'interrupteur, il suit le compte choisi.
    @State private var decidedUpcoming = false
    /*
     * Un achat payé en plusieurs fois.
     *
     * `1` veut dire « pas de partage », et c'est le seul état où le reste de
     * la sheet se comporte comme avant. La mensualité reste vide tant qu'on ne
     * la corrige pas : vide, elle vaut le prix divisé, et c'est le cas sans
     * frais. La saisir est ce qui fait apparaître ce que l'offre coûte.
     */
    @State private var instalmentCount = 1
    @State private var instalmentEach = ""
    /// Les marchands déjà rencontrés, lus une fois à l'ouverture : le nom
    /// affiché et la clé qu'il produit. Voir `LocalQueries.knownPayees`.
    @State private var known: [(name: String, key: String)] = []
    /// Les catégories que le grand livre propose pour ce qui est écrit, la
    /// plus probable en tête. Recalculées à chaque frappe, comme la devinette.
    @State private var categoryHints: [Category] = []
    /// Vrai dès que la catégorie affichée vient du classificateur et non
    /// d'un choix. On ne devine plus une fois que quelqu'un a tranché.
    @State private var guessedCategory = false
    /// Le sélecteur de catégorie, ouvert en feuille.
    @State private var picking = false
    @State private var linking = false
    /// La dépense que cette rentrée rembourse, choisie avant d'écrire la
    /// ligne. Voir `refundRow`.
    @State private var reimburses: LocalReimbursements.Entry?
    @State private var saving = false
    /*
     * Le dernier compte débité, retenu d'une saisie à l'autre.
     *
     * Le `kind` ne départage pas deux comptes courants, et l'ordre de la
     * liste est celui de l'écran Comptes : les deux peuvent mettre un livret
     * ou le second compte en tête. Ce qu'on veut est plus simple — le compte
     * d'où l'argent sort d'habitude, c'est-à-dire celui d'où il est sorti la
     * dernière fois.
     */
    @AppStorage("florin.lastAccountId") private var lastAccountId = ""

    @State private var errorMessage: String?

    init(
        accounts: [Account],
        categories: [Category],
        localeTag: String,
        currency: String,
        t: Strings,
        submit: @escaping (NewTransaction) async throws -> Void = { _ in },
        onTransfer: @escaping (NewTransfer) async throws -> Void = { _ in },
        onInstalments: @escaping (InstalmentPlan) async throws -> Void = { _ in },
        editing: Transaction? = nil,
        onPatch: @escaping (TxPatch) async -> Void = { _ in },
        presetAccountId: String? = nil,
        isLocalLedger: Bool = false,
        /// Ouverte sur « reçu » plutôt que sur « dépense ». Les quatre gestes
        /// de l'accueil éditorial nomment les deux séparément : sans ça,
        /// « Reçu » ouvrait la même feuille que « Dépense » et il fallait
        /// retrouver la bascule.
        presetIncome: Bool = false
    ) {
        self.accounts = accounts
        self.categories = categories
        self.localeTag = localeTag
        self.currency = currency
        self.t = t
        self.submit = submit
        self.onTransfer = onTransfer
        self.onInstalments = onInstalments
        self.editing = editing
        self.onPatch = onPatch
        self.presetAccountId = presetAccountId
        self.isLocalLedger = isLocalLedger

        if let editing {
            _kind = State(initialValue: editing.amount < 0 ? .expense : .income)
        } else {
            _kind = State(initialValue: presetIncome ? .income : .expense)
        }
        // Typed as the locale writes it, so a French reader edits "12,40" —
        // and unsigned, because the sign is the chips above it.
        _amount = State(
            initialValue: editing.map { Self.plain(abs($0.amount), locale: localeTag) } ?? ""
        )
        _payee = State(initialValue: editing?.payee ?? "")
        _accountId = State(initialValue: editing?.accountId ?? "")
        _categoryId = State(initialValue: editing?.categoryId ?? "")
        _date = State(initialValue: editing?.day ?? Date())
        _memo = State(initialValue: editing?.memo ?? "")
        _upcoming = State(initialValue: editing?.isPending ?? false)
    }

    private var isEditing: Bool { editing != nil }

    private var usableAccounts: [Account] {
        accounts.filter {
            // A loan is repaid, not spent from — except that the row being
            // edited may already sit on one, and a picker that cannot show
            // where the row *is* would move it somewhere else on save.
            !$0.isArchived && (!$0.isLoan || $0.id == editing?.accountId)
        }
    }

    /*
     * Only an account the bank syncs: elsewhere nothing would ever come to
     * replace the row, and it would wait under "upcoming" forever.
     *
     * A row already waiting is the exception, and the reason this switch had
     * to become editable at all. Whatever made it upcoming — a tap Wallet
     * saw, an account since disconnected — the way out has to be on the sheet
     * that edits it, or the row stays out of the balance with no way to say
     * it has landed.
     */
    private var offersUpcoming: Bool {
        guard isLocalLedger, kind != .transfer, editing?.isTransfer != true else { return false }
        if editing?.isPending == true { return true }
        return usableAccounts.first { $0.id == accountId }?.isSynced == true
    }

    /// Moving a row between accounts is a device-ledger write; see
    /// `isLocalLedger`. Creating one always chooses an account.
    private var offersAccount: Bool { !isEditing || isLocalLedger }

    /*
     * Sur un compte que la banque synchronise, « en prévision » est l'état
     * normal d'une saisie.
     *
     * On note une dépense le soir même, et la banque la passera demain ou
     * après-demain : la ligne saisie est une annonce, pas une écriture. Non
     * cochée, elle entrait dans le solde tout de suite et la vraie ligne
     * arrivait par-dessus deux jours plus tard — deux fois la même dépense,
     * à corriger à la main. Sur un compte non synchronisé rien ne viendra
     * jamais la relayer : l'interrupteur n'y est même pas offert.
     *
     * Dès que quelqu'un touche l'interrupteur, c'est son choix qui vaut, et
     * le compte n'y touche plus (`decidedUpcoming`).
     */
    private func followAccount() {
        guard !isEditing, !decidedUpcoming else { return }
        upcoming = offersUpcoming
    }

    private var magnitude: Double {
        Double(amount.replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: " ", with: "")) ?? 0
    }

    /*
     * Le partage ne s'offre que là où les échéances peuvent s'éteindre.
     *
     * Ce sont des opérations à venir, donc les mêmes conditions : le grand
     * livre de l'appareil, un compte que la banque synchronise, une dépense.
     * Modifier une ligne existante ne la partage pas — ce serait en créer
     * d'autres derrière le dos de quelqu'un qui croyait corriger un montant.
     */
    private var offersInstalments: Bool { offersUpcoming && !isEditing && kind == .expense }

    /// Ce qui sera prélevé chaque mois : le prix divisé, ou la mensualité
    /// telle qu'elle est écrite sur l'offre quand on l'a saisie.
    private var instalmentAmounts: [Double] {
        guard instalmentCount > 1, magnitude > 0 else { return [] }
        let typed = Double(
            instalmentEach.replacingOccurrences(of: ",", with: ".")
                .replacingOccurrences(of: " ", with: "")
        )
        guard let each = typed, each > 0 else {
            return LocalInstalments.split(magnitude, over: instalmentCount)
        }
        return LocalInstalments.quoted(each, count: instalmentCount, total: magnitude)
    }

    private var isValid: Bool {
        guard magnitude > 0, !accountId.isEmpty else { return false }
        // A transfer needs a destination rather than a payee: the two account
        // names are the description, and asking for one as well would be
        // asking the user to name something they have already chosen twice.
        if kind == .transfer { return !toAccountId.isEmpty && toAccountId != accountId }
        guard !payee.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        /*
         * Pas de catégorie, pas d'enregistrement — sur une ligne NEUVE.
         *
         * « Sans catégorie » était la valeur de départ, donc oublier de
         * répondre et répondre « aucune » produisaient la même ligne : elle
         * partait grossir la file « à revoir », où il fallait la reprendre
         * plus tard sans se souvenir de ce qu'on avait acheté. Le bouton
         * attend maintenant la réponse, qui est à une tape puisque les
         * pastilles proposent déjà les trois plus probables.
         *
         * Sur une MODIFICATION, non : une ligne de banque peut légitimement
         * n'en avoir aucune, et refuser d'enregistrer un libellé corrigé
         * parce que la catégorie manque serait bloquer la correction sur un
         * reproche qui ne la concerne pas.
         */
        return isEditing || !categoryId.isEmpty
    }

    /*
     * Deux habillages, une seule feuille.
     *
     * Ce qui change en Éditorial, c'est le cadre : la barre de navigation
     * devient une pastille et une croix, le montant passe de 52 à 80 points,
     * « Enregistrer » descend en bouton pleine largeur. Ce qui ne change pas,
     * c'est `fields` — la catégorie devinée, le partage en plusieurs fois,
     * l'échéance, le ticket de caisse. Une copie éditoriale de tout ça serait
     * une seconde occasion de s'en écarter.
     *
     * La queue de modificateurs ne regarde pas la mise en page non plus
     * (préremplissage du compte, préchauffage du classificateur, sélecteur de
     * catégorie), d'où `plumbed` : écrite une fois, appliquée aux deux.
     */
    private var editorial: Bool { FlorinPalette.selected == .editorial }

    var body: some View {
        if editorial {
            plumbed(editorialShell)
        } else {
            plumbed(classicShell)
        }
    }

    @ViewBuilder
    private var classicShell: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    direction
                    figure
                    fields
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(size: 13))
                            .foregroundStyle(Florin.negative)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Florin.gutter)
                    }
                }
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Backdrop(tint: Florin.sheetTint, floor: true))
            .navigationTitle(
                isEditing ? t("v2.common.edit", "Modifier") : t("v2.add.title", "Ajouter")
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("v2.common.cancel", "Annuler")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "…" : t("v2.common.save", "Enregistrer"), action: save)
                        .disabled(!isValid || saving)
                        .fontWeight(.semibold)
                }
            }
        }
    }

    // MARK: Éditorial

    /*
     * Le bandeau en haut, le bouton en bas, le reste défile entre les deux.
     *
     * Tout était dans le même `ScrollView`, et le champ du montant prend le
     * clavier dès l'ouverture : SwiftUI fait alors défiler le champ visé dans
     * la zone qui reste, ce qui emportait le bandeau hors de l'écran et
     * tranchait le chiffre de 80 points en deux sur le bord haut. Le bouton
     * « Ajouter », lui, finissait sous le clavier — le geste qui valide
     * demandait d'abord de ranger le clavier pour le retrouver.
     *
     * Les deux sont maintenant des marges sûres de la feuille : `safeAreaInset`
     * les pose hors du défilement, et le clavier pousse l'insert du bas au lieu
     * de le recouvrir.
     */
    private var editorialShell: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                edDirection
                edFigure
                fields
                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 13))
                        .foregroundStyle(Florin.negative)
                        .padding(.horizontal, Ed.gutter)
                        .padding(.top, 14)
                }
            }
            .padding(.bottom, 20)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .top, spacing: 0) {
            edHeader.background(Florin.bg)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            edSave.background(Florin.bg)
        }
        .background(Florin.bg)
    }

    private var edHeader: some View {
        HStack {
            EdPill(text: isEditing
                ? t("v2.common.edit", "Modifier")
                : t("v2.add.title", "Nouvelle opération"))
            Spacer(minLength: 8)
            EdIconButton(symbol: "xmark", label: t("v2.common.cancel", "Annuler")) {
                dismiss()
            }
        }
        // Voir `TransactionDetailSheet.edHeader` : une fonte d'entrée dans une
        // marge sûre n'a pas de défilement pour lui rendre sa phase d'identité,
        // et finit par effacer le bandeau.
        .environment(\.edEnterApplied, true)
        .padding(.horizontal, Ed.gutter)
        .padding(.trailing, -10)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    /*
     * Les trois sens, dans la pastille de tout le reste de l'app.
     *
     * Ils étaient étirés : `maxWidth: .infinity` sur 40 pt de haut, donc trois
     * capsules de cent treize points pour un mot de quatorze — l'essentiel de
     * chacune était du vide, et la rangée pesait plus lourd que le montant
     * qu'elle sert à signer. Une pastille se taille sur son mot ; c'est déjà ce
     * que font les onglets de l'Analyse, et c'est le même `EdPill`.
     *
     * Aucune couleur par sens : le signe devant le montant le dit déjà, et
     * trois teintes dans un écran qui n'en tient qu'une le déferaient.
     */
    private var edDirection: some View {
        HStack(spacing: 8) {
            edKindPill(t("v2.add.expense", "Dépense"), .expense)
            edKindPill(t("v2.add.income", "Entrée"), .income)
            if !isEditing, usableAccounts.count > 1 {
                edKindPill(t("v2.add.transfer", "Virement"), .transfer)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Ed.gutter)
    }

    private func edKindPill(_ label: String, _ target: Kind) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            withAnimation(EdMotion.spring) { kind = target }
        } label: {
            EdPill(text: label, filled: kind == target, large: true)
                .contentShape(Capsule())
        }
        .buttonStyle(.edPress)
    }

    /// Le montant à 80 points : c'est le sujet de la feuille, il s'écrit à la
    /// taille d'un titre et non à celle d'un champ.
    private var edFigure: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(kind == .income ? "+" : "−")
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(figureTint.opacity(magnitude > 0 ? 1 : 0.35))
            amountField(
                font: .system(size: figureSize, weight: .medium),
                kerning: Ed.tracking(figureSize, 0.045),
                centred: false
            )
            Text(Money.currencySymbol(locale: localeTag, currency: currency))
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(figureTint.opacity(0.4))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Ed.gutter)
        .padding(.top, 14)
        .padding(.bottom, 4)
    }

    /*
     * Le chiffre tapé se dessine PAR-DESSUS le champ, jamais dedans.
     *
     * UIKit range la couleur dans les attributs du texte déjà saisi : quand
     * le sens changeait, le signe et la devise viraient — ce sont des `Text`,
     * ils se redessinent — et le montant restait de l'ancienne couleur
     * jusqu'à la frappe suivante, qui seule réapplique les attributs de
     * saisie. Un champ transparent ne porte plus que la saisie et le curseur ;
     * la teinte est à un `Text` au-dessus, qui n'a pas cette mémoire.
     *
     * Le champ garde son « 0 » d'invite pour réserver sa largeur : sans texte,
     * `fixedSize` le réduirait à rien et le zéro n'aurait plus où se poser.
     */
    private func amountField(font: Font, kerning: CGFloat, centred: Bool) -> some View {
        TextField("0", text: $amount)
            .keyboardType(.decimalPad)
            .focused($amountFocused)
            .multilineTextAlignment(centred ? .center : .leading)
            .font(font)
            .monospacedDigit()
            .kerning(kerning)
            .foregroundStyle(.clear)
            .tint(figureTint)
            .overlay {
                Text(amount.isEmpty ? "0" : amount)
                    .font(font)
                    .monospacedDigit()
                    .kerning(kerning)
                    .foregroundStyle(figureTint.opacity(amount.isEmpty ? 0.25 : 1))
                    .allowsHitTesting(false)
            }
            .fixedSize()
    }

    /*
     * Le montant prend la couleur de son sens.
     *
     * Le signe le disait déjà, mais il fait quatre points de large à côté
     * d'un chiffre de quatre-vingts : on le lit après, pas avant. La teinte
     * se voit du premier coup d'œil, et c'est la même que celle des montants
     * partout ailleurs dans l'app — on ne crée pas un code de plus.
     *
     * Un virement ne gagne ni ne perd : il reste à l'encre en éditorial, où
     * l'accent est réservé au héros, et prend l'accent ailleurs.
     */
    private var figureTint: Color {
        switch kind {
        case .income: return Florin.positive
        case .expense: return Florin.negative
        case .transfer: return editorial ? Florin.text : Florin.accent
        }
    }

    /// Le chiffre descend quand il s'allonge : « 123 456,78 » à 80 points
    /// déborde largement d'un écran de téléphone, et un montant tronqué est un
    /// montant faux.
    private var figureSize: CGFloat {
        switch amount.count {
        case ...6: return 80
        case 7, 8: return 60
        default: return 44
        }
    }

    private var edSave: some View {
        Button(action: save) {
            Text(saving
                ? "…"
                : isEditing ? t("v2.common.save", "Enregistrer") : t("v2.nav.add", "Ajouter"))
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Florin.onAccent)
                .frame(maxWidth: .infinity)
                .frame(height: 56)
                .background(Capsule().fill(Florin.accent))
                // Un bouton éteint garde sa place et perd son aplomb : le
                // faire disparaître ferait sauter la page sous le doigt.
                .opacity(isValid && !saving ? 1 : 0.35)
        }
        .buttonStyle(.edPress)
        .disabled(!isValid || saving)
        .padding(.horizontal, Ed.gutter)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func plumbed(_ content: some View) -> some View {
        content
        .presentationBackground(.clear)
        /*
         * En partant, elle prévient.
         *
         * Plutôt qu'à chacune des quatre sorties de `save()` — opération,
         * virement, échéancier, modification : une feuille qui se ferme a pu
         * écrire, et c'est au compteur de dire si elle l'a fait.
         */
        .onDisappear { LedgerStamp.touch() }
        .onAppear {
            if accountId.isEmpty {
                /*
                 * Le compte courant d'abord.
                 *
                 * `usableAccounts.first` est le premier de la liste des
                 * comptes, et cette liste est triée pour l'écran Comptes, pas
                 * pour la saisie : un livret pouvait s'y trouver en tête. Une
                 * dépense se paie à 99 % depuis le compte courant, donc c'est
                 * lui qui s'ouvre — et le compte passé en paramètre
                 * (`presetAccountId`, quand on arrive depuis un compte) garde
                 * la priorité.
                 */
                accountId = presetAccountId
                    ?? usableAccounts.first { $0.name == editing?.accountName }?.id
                    ?? usableAccounts.first { $0.id == lastAccountId }?.id
                    ?? usableAccounts.first { $0.kind == "checking" }?.id
                    ?? usableAccounts.first { $0.kind == "cash" }?.id
                    ?? usableAccounts.first?.id ?? ""
            }
            if isEditing, categoryId.isEmpty {
                // A server row carries the category's name and not its id.
                categoryId = categories.first { $0.name == editing?.categoryName }?.id ?? ""
            }
            // Not on a transfer: there the two accounts are the decision and
            // the amount follows, so a keypad sitting over both pickers is in
            // the way rather than ahead of you. Nor when editing: the figure
            // is already right far more often than not, and a keypad over the
            // rest of the sheet hides what was actually opened to change.
            amountFocused = kind != .transfer && !isEditing
        }
        // Relire le grand livre prend un instant : autant le faire pendant
        // que la feuille s'ouvre, pas entre deux lettres tapées.
        .task {
            if !isEditing { await CategoryHint.warm() }
            // Une fois par ouverture : quelques centaines de libellés, et la
            // liste ne bouge pas pendant qu'on remplit le formulaire.
            if let store = LocalStore.shared {
                known = (try? LocalQueries.knownPayees(store.database)) ?? []
            }
        }
        .onChange(of: amount) { guess() }
        .onChange(of: kind) { guess() }
        .onChange(of: accountId) { guess(); followAccount() }
        .onAppear { followAccount() }
        .sheet(isPresented: $picking) {
            CategoryPicker(
                categories: categories,
                selected: categories.first { $0.id == categoryId }?.name,
                t: t,
                onPick: { id in
                    categoryId = id ?? ""
                    guessedCategory = false
                },
                hints: categoryHints
            )
        }
    }

    /*
     * Two glass chips, not a system segmented control.
     *
     * The sign is the single most consequential choice on this sheet — get it
     * wrong and the figure lands on the wrong side of every total — so it is
     * the first thing on screen, at a size you cannot mis-tap, in the same
     * material as the rest of the app rather than a grey slab that belonged to
     * the Form this sheet used to be.
     */
    private var direction: some View {
        HStack(spacing: 10) {
            directionChip(t("v2.add.expense", "Dépense"), kind: .expense, tint: Florin.negative)
            directionChip(t("v2.add.income", "Entrée"), kind: .income, tint: Florin.positive)
            /*
             * Not when editing.
             *
             * Turning a recorded row into a transfer is pairing it with the
             * account the money reached, which this sheet does not ask about —
             * "Catégoriser" does, and it is the right place: a transfer is the
             * answer to "what was this", not a third sign.
             */
            if !isEditing {
                directionChip(t("v2.add.transfer", "Virement"), kind: .transfer, tint: Florin.accent)
            }
        }
        .padding(.horizontal, Florin.gutter)
    }

    private func directionChip(_ label: String, kind target: Kind, tint: Color) -> some View {
        let active = kind == target
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            withAnimation(.snappy(duration: 0.2)) { kind = target }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: target == .expense ? "arrow.down.left"
                        : target == .income ? "arrow.up.right" : "arrow.left.arrow.right")
                    .font(.system(size: 13, weight: .bold))
                Text(label).font(.system(size: 15, weight: active ? .semibold : .medium))
            }
            .foregroundStyle(active ? tint : Florin.text2)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(
                active ? tint.opacity(0.16) : Color.clear,
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    active ? tint.opacity(0.5) : Florin.text.opacity(0.10),
                    lineWidth: 1
                )
            )
        }
        .buttonStyle(.plain)
    }

    /// Centred at every length, sign in front of it, so what you are recording
    /// is legible at a glance before you commit it.
    private var figure: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(kind == .income ? "+" : "−")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(figureTint)
                .opacity(magnitude > 0 ? 1 : 0.25)
            amountField(
                font: .system(size: 52, weight: .light),
                kerning: 0,
                centred: true
            )
            Text(Money.currencySymbol(locale: localeTag, currency: currency))
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(figureTint.opacity(0.45))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    private var fields: some View {
        RowGroup {
            // A transfer has no payee: the two account names describe it, and
            // asking for one as well is asking the user to name something they
            // are about to choose twice.
            if kind != .transfer {
                HStack(spacing: 13) {
                    RowIcon("person.crop.circle")
                    TextField(t("v2.add.payee", "Bénéficiaire"), text: $payee)
                        .textInputAutocapitalization(.words)
                        .font(.system(size: 15.5, weight: .medium))
                        .focused($payeeFocused)
                        .onChange(of: payee) { guess() }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, editorial ? 11 : 15)

                suggestions

                Hairline()
            }

            if offersAccount {
            pickerRow(
                symbol: "building.columns",
                label: t("v2.add.account", "Compte")
            ) {
                /*
                 * A Menu, not a Picker.
                 *
                 * `.pickerStyle(.menu)` renders its current value as a Text
                 * that wraps, and "Sans catégorie" promptly took two lines and
                 * pushed itself over the Date row below. A Menu lets the label
                 * be ours, so it can be held to one line and truncated like any
                 * other value in a row.
                 */
                Menu {
                    Picker("", selection: $accountId) {
                        ForEach(usableAccounts) { Text($0.name).tag($0.id) }
                    }
                } label: {
                    menuValue(
                        usableAccounts.first { $0.id == accountId }?.name
                            ?? editing?.accountName
                            ?? t("v2.add.account", "Compte")
                    )
                }
            }
                Hairline()
            }

            if kind == .transfer {
                pickerRow(
                    symbol: "arrow.down.right",
                    label: t("v2.add.toAccount", "Vers")
                ) {
                    Menu {
                        Picker("", selection: $toAccountId) {
                            ForEach(usableAccounts.filter { $0.id != accountId }) {
                                Text($0.name).tag($0.id)
                            }
                        }
                    } label: {
                        menuValue(
                            usableAccounts.first { $0.id == toAccountId }?.name
                                ?? t("v2.add.pickAccount", "Choisir")
                        )
                    }
                }
                Hairline()
            }

            // A transfer has no payee and no category: the two account names
            // describe it, and money moved between them is not spending to
            // classify.
            if kind != .transfer {
            /*
             * Le sélecteur, pas un menu de soixante lignes.
             *
             * Un `Picker` en menu déroule tout le plan comptable d'un bloc,
             * sans groupes et sans recherche : trouver « Abonnements &
             * services » y est un défilement au pouce. `CategoryPicker` est
             * déjà la feuille qu'ouvre chaque autre écran pour la même
             * question — groupée, cherchable, et elle porte les mêmes
             * propositions que les pastilles juste dessous.
             */
            refundRow

            pickerRow(symbol: "tag", label: t("v2.add.category", "Catégorie")) {
                Button { picking = true } label: {
                    let selected = categories.first { $0.id == categoryId }
                    HStack(spacing: 6) {
                        if guessedCategory && !categoryId.isEmpty {
                            // Dire que c'est une supposition, parce qu'une
                            // valeur déjà remplie se lit comme une décision.
                            Text(t("v2.add.guessed", "proposée"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Florin.text3)
                        }
                        menuValue(
                            selected.map { EdSymbols.label($0.emoji, $0.name) }
                                ?? t("v2.add.pickCategory", "Choisir")
                        )
                    }
                }
                .buttonStyle(.plain)
            }

            categorySuggestions

                Hairline()
            }

            /*
             * « Date » ment sur une attente de remboursement.
             *
             * Partout ailleurs la date est le jour où l'argent a bougé. Ici
             * il n'a pas bougé et personne ne sait quand il bougera — ni
             * l'enseigne, ni nous. Ce jour-là est celui où on s'est MIS À
             * ATTENDRE, et c'est aussi lui que compte le retard : laissé
             * sous le mot « Date », il se lisait comme une échéance, donc
             * comme une promesse que l'app ne peut pas tenir.
             *
             * Le champ reste modifiable, et c'est tout son intérêt : une
             * attente saisie dix jours après l'achat se recale sur le jour
             * de l'achat, et le mois de patience se compte à partir de là.
             *
             * Et seulement tant que l'attente dure. Rendu sur-le-champ, le
             * remboursement a une date connue : « En prévision » s'éteint,
             * la ligne redevient une entrée ordinaire de sa journée — et le
             * mot redevient « Date », puisque c'est de nouveau le jour où
             * l'argent a bougé. L'interrupteur qui existe déjà dit donc les
             * deux cas, et il n'y a rien à choisir en plus.
             */
            let awaited = upcoming && memo == t("v2.refund.memo", "Remboursement attendu")
            pickerRow(
                symbol: awaited ? "hourglass" : "calendar",
                label: awaited
                    ? t("v2.add.waitingSince", "Attendu depuis")
                    : t("v2.add.date", "Date")
            ) {
                DatePicker("", selection: $date, displayedComponents: .date)
                    .labelsHidden()
            }

            Hairline()

            /*
             * « En prévision » d'abord, et il ne disparaît plus.
             *
             * Une échéance est toujours en prévision, donc le réglage n'a
             * plus rien à décider dès qu'on paie en plusieurs fois — il
             * s'effaçait. Un réglage qui s'évapore ne se lit pas comme
             * « déjà répondu » mais comme « plus disponible », et on se
             * demande si la ligne sera bien annoncée. Il reste donc là,
             * allumé, éteint à la main : la réponse est visible, et la
             * phrase dessous dit d'où elle vient.
             */
            if offersUpcoming {
                let forced = instalmentCount > 1
                let bound = Binding(
                    get: { upcoming },
                    set: { upcoming = $0; decidedUpcoming = true }
                )
                Toggle(isOn: forced ? .constant(true) : bound) {
                    HStack(spacing: 13) {
                        RowIcon("clock")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t("v2.wallet.guide.flowUpcoming", "En prévision"))
                                .font(.system(size: 14.5))
                                .foregroundStyle(Florin.text)
                            /*
                             * Sur une RENTRÉE, l'interrupteur ne dit pas ça.
                             *
                             * « Jusqu'à ce que la banque l'enregistre » décrit
                             * une sortie : l'argent a quitté la main, il ne
                             * manque que la ligne, et la journée serait fausse
                             * sans elle — c'est pourquoi une dépense en
                             * prévision compte quand même dans son total.
                             *
                             * Une entrée, non : depuis qu'une rentrée annoncée
                             * a quitté « Aujourd'hui » et le total du jour,
                             * l'interrupteur décide si cet argent est à vous.
                             * Allumé, il dit « personne ne m'a encore rien
                             * envoyé ». La phrase parlait pourtant de la
                             * banque, donc on l'allumait sur un virement déjà
                             * reçu — et la somme disparaissait de la journée.
                             *
                             * L'appariement, lui, ne dépend pas de cet
                             * interrupteur : la ligne reste écrite par Florin,
                             * et `settle` la reconnaît éteinte comme allumée.
                             * Éteindre ne fabrique donc aucun doublon le jour
                             * où la banque publie le virement.
                             */
                            Text(
                                forced
                                    ? t("v2.add.upcomingAlways",
                                        "Une échéance est toujours en prévision")
                                    : kind == .income
                                        ? t("v2.add.upcomingHintIn",
                                            "L'argent n'est pas encore arrivé")
                                        : t("v2.add.upcomingHint",
                                            "Jusqu'à ce que la banque l'enregistre")
                            )
                            .font(.system(size: 12))
                            .foregroundStyle(Florin.text3)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .tint(Florin.control)
                .disabled(forced)
                .padding(.horizontal, 16)
                .padding(.vertical, rowPad)

                Hairline()
            }

            if offersInstalments {
                instalmentRow
                Hairline()
            }

            HStack(spacing: 13) {
                RowIcon("text.alignleft")
                TextField(t("v2.add.memo", "Note"), text: $memo, axis: .vertical)
                    .font(.system(size: 16))
                    .lineLimit(1...3)
            }
            .padding(.horizontal, Florin.gutter)
            .padding(.vertical, editorial ? 11 : 14)
        }
        .padding(.horizontal, Florin.gutter)
    }

    /// One line, truncated, with the chevron the row would have had anyway.
    private func menuValue(_ text: String) -> some View {
        /*
         * The value carries the weight, and says it can be changed.
         *
         * Label and value were the same size in the same direction, so a row
         * read as a sentence rather than as a choice. The value is now the
         * heavier of the two and sits in a chip you can see is a target — the
         * date already had one, and the rest looked inert beside it.
         */
        HStack(spacing: 5) {
            Text(text)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 10, weight: .bold))
                .opacity(0.7)
        }
        /*
         * En éditorial la pastille garde sa forme et perd sa teinte : l'accent
         * y est réservé au héros et aux alertes, et quatre pastilles orange
         * dans une même feuille feraient passer le choix d'un compte pour un
         * avertissement.
         */
        .foregroundStyle(editorial ? Florin.text : Florin.accent)
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(editorial ? Color.clear : Florin.accent.opacity(0.14), in: Capsule())
        .overlay {
            if editorial { Capsule().strokeBorder(Florin.text.opacity(0.28), lineWidth: 1) }
        }
        .frame(maxWidth: 200, alignment: .trailing)
    }

    /*
     * Le montant signé, et un centime tant qu'il n'est pas tapé.
     *
     * De tout le montant, la devinette a surtout besoin du SIGNE : c'est lui
     * qui décide qu'une catégorie de recettes n'est pas recevable pour une
     * dépense (`LocalCategoriser.fits`). À zéro il n'y a pas de signe —
     * `-0.0 >= 0` est vrai — donc on préférait ne rien répondre, et le
     * bénéficiaire tapé avant le montant ne proposait jamais rien. C'est
     * pourtant l'ordre naturel dès qu'on touche le champ du nom.
     *
     * Un centime dit « une dépense, taille inconnue ». Le montant ne pèse de
     * toute façon dans le score que s'il retombe au centime près ou dans le
     * même ordre de grandeur, et tout se recalcule à la première touche du
     * clavier numérique.
     */
    private var signedAmount: Double {
        let size = max(magnitude, 0.01)
        return kind == .expense ? -size : size
    }

    /// Ce que le grand livre propose pour ce qui est écrit — les candidats,
    /// pas le seul candidat. Même question que `guess`, donc même moment.
    private func refreshHints() {
        guard kind != .transfer else { categoryHints = []; return }
        let name = payee.trimmingCharacters(in: .whitespaces)
        guard name.count >= 3 else { categoryHints = []; return }
        categoryHints = CategoryHint.shortlist(
            payee: name,
            amount: signedAmount,
            accountId: accountId,
            date: String(
                ISO8601DateFormatter.florinNoFraction.string(from: noonOn(date)).prefix(10)
            ),
            in: categories
        )
    }

    /*
     * La catégorie devinée pendant qu'on tape le bénéficiaire.
     *
     * `CategoryHint` répond déjà à cette question ailleurs dans l'app — le
     * meilleur candidat du catégoriseur, gardé même sous le seuil
     * d'application, parce qu'une proposition attend un geste et ne peut donc
     * rien classer de travers. C'est la même règle ici, juste posée plus tôt :
     * au moment de la saisie plutôt qu'à la relecture.
     *
     * Deux choses ne sont jamais écrasées : une catégorie choisie à la main,
     * et celle d'une opération qu'on est en train de modifier.
     */
    private func guess() {
        refreshHints()
        guard !isEditing, kind != .transfer else { return }
        guard categoryId.isEmpty || guessedCategory else { return }
        let name = payee.trimmingCharacters(in: .whitespaces)
        // Deux lettres ne décrivent personne, et vider le champ efface la
        // proposition plutôt que de laisser traîner la précédente.
        guard name.count >= 3 else {
            if guessedCategory { categoryId = ""; guessedCategory = false }
            return
        }
        guard let hit = CategoryHint.suggest(
            payee: name,
            amount: signedAmount,
            accountId: accountId,
            date: String(
                ISO8601DateFormatter.florinNoFraction.string(from: noonOn(date)).prefix(10)
            )
        ), categories.contains(where: { $0.id == hit.categoryId }) else { return }
        categoryId = hit.categoryId
        guessedCategory = true
    }


    /*
     * Ce qu'on a déjà, plutôt que ce qu'on retape.
     *
     * Le nom d'un marchand est la seule chose qu'on connaisse de lui, et une
     * lettre de travers en fabrique un second : sans tête, sans historique,
     * une ligne de plus dans l'analyse. Les propositions ne corrigent pas
     * après coup, elles évitent d'avoir à corriger.
     *
     * Le champ vide propose les plus fréquents, parce que c'est presque
     * toujours l'un d'eux. Une proposition déjà exactement tapée disparaît :
     * elle ne propose plus rien.
     */
    @ViewBuilder
    private var suggestions: some View {
        SuggestionPills(items: matchingPayees.map { merchant in
            let face = MerchantLogos.shared.face(for: merchant.name)
            return SuggestionPills.Item(
                id: merchant.key, label: merchant.name,
                emoji: face?.emoji, logo: face?.logo,
                chosen: merchant.key == MerchantNames.key(payee)
            )
        }) { picked in
            payee = picked.label
            payeeFocused = false
        }
        .padding(.bottom, matchingPayees.isEmpty ? 0 : 13)
    }

    private var matchingPayees: [(name: String, key: String)] {
        guard kind != .transfer, !known.isEmpty else { return [] }
        let typed = MerchantNames.key(payee)
        let exact = known.filter { $0.key == typed && !typed.isEmpty }

        /*
         * Hors focus il reste la confirmation, pas la liste.
         *
         * Taper un nom en entier laissait la pastille cochée en place ; la
         * CHOISIR dans la liste la faisait disparaître avec tout le reste,
         * parce que la poignée range le clavier (`payeeFocused = false`) et
         * que la rangée entière était conditionnée au focus. Le même marchand
         * reconnu s'affichait donc coché ou pas selon la façon dont on l'avait
         * écrit, ce qui ne veut rien dire.
         *
         * Les propositions n'ont de sens qu'en train d'écrire ; la coche, qui
         * dit « c'est bien celui-là que tu connais », n'en dépend pas.
         */
        guard payeeFocused else { return Array(exact.prefix(1)) }

        let hits = known.filter { typed.isEmpty || $0.key.contains(typed) }
        // Le marchand exactement écrit passe devant et reste.
        return Array((exact + hits.filter { $0.key != typed }).prefix(5))
    }

    /*
     * Trois catégories plausibles, au lieu d'une seule pré-remplie.
     *
     * Une case déjà remplie se lit comme une décision : quand la devinette
     * tombe à côté, il faut la défaire, ouvrir le sélecteur et chercher. Les
     * pastilles rendent visible ce que le moteur tenait derrière son premier
     * choix, et elles restent après la tape, cochées — un réglage qui
     * s'évapore ne se lit pas comme « déjà répondu ».
     */
    @ViewBuilder
    private var categorySuggestions: some View {
        SuggestionPills(items: categoryHints.map { category in
            SuggestionPills.Item(
                id: category.id, label: category.name,
                emoji: category.emoji, chosen: category.id == categoryId
            )
        }) { picked in
            categoryId = picked.id
            guessedCategory = false
        }
        .padding(.bottom, categoryHints.isEmpty ? 0 : 13)
    }

    /*
     * « Remboursement de », à la saisie et non après coup.
     *
     * Une rentrée qui rembourse une dépense n'a pas de catégorie à elle :
     * elle prend celle de la dépense, sans quoi le poste ne se solde pas net.
     * Or la feuille EXIGE une catégorie avant d'enregistrer, et le lien ne se
     * posait que sur la fiche d'une ligne déjà écrite. Il fallait donc en
     * choisir une au hasard, écrire la ligne, la rouvrir, lier — et la
     * catégorie recopiée écrasait alors celle qu'on venait d'inventer.
     *
     * Désigner la dépense remplit la catégorie du même geste, et le bouton
     * s'allume : la question à laquelle on sait répondre — « c'est le
     * remboursement de quoi ? » — remplace celle à laquelle on ne sait pas.
     *
     * Seulement sur une rentrée neuve du grand livre de l'appareil : le lien
     * est porté par la rentrée (voir `LocalReimbursements`), le serveur n'en
     * a pas la notion, et une MODIFICATION a déjà sa rangée sur la fiche.
     */
    @ViewBuilder
    private var refundRow: some View {
        if isLocalLedger, !isEditing, kind == .income {
            pickerRow(
                symbol: "arrow.uturn.left",
                label: t("v2.detail.reimburses", "Remboursement de")
            ) {
                Button { linking = true } label: {
                    menuValue(
                        reimburses.map { PayeeText.title($0.payee, category: nil) }
                            ?? t("v2.detail.linkExpense", "Lier une dépense")
                    )
                }
                .buttonStyle(.plain)
            }
            .sheet(isPresented: $linking) {
                ReimbursementPicker(
                    income: provisional, t: t, locale: localeTag, currency: currency,
                    linked: reimburses != nil, onPick: {},
                    onChoose: { picked in
                        reimburses = picked
                        // La catégorie de la dépense, parce que c'est elle qui
                        // fait que le poste se solde net. Modifiable juste en
                        // dessous, comme n'importe quelle supposition.
                        guard let picked else { return }
                        categoryId = categories.first { $0.name == picked.category }?.id ?? categoryId
                        guessedCategory = false
                        // Et son nom, pour la même raison que sa catégorie :
                        // un remboursement vient de qui a été payé. Le bouton
                        // restait éteint sur la seule question à laquelle on
                        // venait de répondre.
                        if payee.trimmingCharacters(in: .whitespaces).isEmpty {
                            payee = picked.payee
                        }
                    }
                )
            }

            Hairline()
        }
    }

    /*
     * La ligne telle qu'elle sera, pour que la feuille de choix ait de quoi
     * travailler : elle ne lit que le montant, le jour et l'identifiant —
     * qu'on lui donne vide, puisque la ligne n'existe pas encore et qu'il ne
     * sert qu'à s'exclure soi-même de la liste.
     */
    private var provisional: Transaction {
        Transaction(
            id: "", date: ISO8601DateFormatter.florinNoFraction.string(from: noonOn(date)),
            amount: abs(magnitude), payee: payee.trimmingCharacters(in: .whitespaces),
            memo: nil, categoryName: nil, categoryEmoji: nil,
            accountName: usableAccounts.first { $0.id == accountId }?.name ?? "",
            isTransfer: false, needsReview: false, isPending: false, isScheduled: false
        )
    }

    private func pickerRow<Content: View>(
        symbol: String,
        label: String,
        @ViewBuilder control: () -> Content
    ) -> some View {
        HStack(spacing: 13) {
            RowIcon(symbol)
            // The label is the quieter half: what matters on each row is the
            // value, which is also the thing you tap.
            Text(label)
                .font(.system(size: 14.5))
                .foregroundStyle(Florin.text2)
            Spacer(minLength: 10)
            control()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, rowPad)
    }

    /*
     * Un cran de moins par ligne, en éditorial.
     *
     * Huit lignes à 12 pt de marge verticale débordaient de la feuille : la
     * date et la note, qui sont les deux dernières, demandaient un
     * défilement — et on ne défile pas un formulaire qu'on croit avoir fini.
     * Trois points de moins par ligne, plus les 28 gagnés en haut, et tout
     * tient sous le bouton.
     */
    private var rowPad: CGFloat { editorial ? 9 : 12 }

    private func save() {
        guard isValid, !saving else { return }
        saving = true
        if !isEditing, kind != .transfer { lastAccountId = accountId }
        errorMessage = nil
        let trimmedMemo = memo.trimmingCharacters(in: .whitespacesAndNewlines)

        if let editing {
            Task {
                await onPatch(
                    TxPatch(
                        categoryId: .some(categoryId.isEmpty ? nil : categoryId),
                        payee: payee.trimmingCharacters(in: .whitespaces),
                        memo: .some(trimmedMemo.isEmpty ? nil : trimmedMemo),
                        amount: isExpense ? -abs(magnitude) : abs(magnitude),
                        occurredAt: ISO8601DateFormatter.florinNoFraction
                            .string(from: noonOn(date)),
                        // Sent only when it moved, and only where it means
                        // something: see `offersAccount` and `offersUpcoming`.
                        accountId: offersAccount && accountId != editing.accountId
                            ? accountId : nil,
                        upcoming: offersUpcoming && upcoming != editing.isPending
                            ? upcoming : nil
                    )
                )
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                saving = false
                dismiss()
            }
            return
        }

        Task {
            do {
                if kind == .transfer {
                    try await onTransfer(
                        NewTransfer(
                            fromAccountId: accountId,
                            toAccountId: toAccountId,
                            amount: abs(magnitude),
                            occurredAt: ISO8601DateFormatter.florinNoFraction.string(from: noonOn(date)),
                            memo: trimmedMemo.isEmpty ? nil : trimmedMemo
                        )
                    )
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    dismiss()
                    saving = false
                    return
                }
                if offersInstalments, instalmentCount > 1, !instalmentAmounts.isEmpty {
                    try await onInstalments(
                        InstalmentPlan(
                            accountId: accountId,
                            payee: payee.trimmingCharacters(in: .whitespaces),
                            purchase: abs(magnitude),
                            instalments: instalmentAmounts,
                            first: noonOn(date),
                            memo: trimmedMemo.isEmpty ? nil : trimmedMemo,
                            categoryId: categoryId.isEmpty ? nil : categoryId
                        )
                    )
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    dismiss()
                    saving = false
                    return
                }
                try await submit(
                    NewTransaction(
                        accountId: accountId,
                        // Expenses are stored negative. The toggle is the only
                        // place anyone should have to think about the sign.
                        amount: isExpense ? -abs(magnitude) : abs(magnitude),
                        payee: payee.trimmingCharacters(in: .whitespaces),
                        occurredAt: ISO8601DateFormatter.florinNoFraction.string(from: noonOn(date)),
                        memo: trimmedMemo.isEmpty ? nil : trimmedMemo,
                        categoryId: categoryId.isEmpty ? nil : categoryId,
                        upcoming: upcoming && offersUpcoming,
                        reimburses: reimburses?.id
                    )
                )
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
            saving = false
        }
    }

    // MARK: - En plusieurs fois

    /// Les échéanciers qu'on rencontre : quatre fois sans frais est la forme
    /// la plus courante des facilités proposées à la caisse, trois fois celle
    /// des cartes bancaires, six et dix celles des enseignes.
    private static let instalmentChoices = [2, 3, 4, 6, 10]

    /// Celui qu'on obtient sans rien choisir, parce que c'est celui qu'on
    /// rencontre le plus souvent.
    private static let defaultInstalmentCount = 4

    /*
     * Un interrupteur, et le choix seulement une fois qu'il est mis.
     *
     * Six capsules posées en permanence sous la date donnaient un écran qui
     * pose une question que personne ne se pose : la plupart des dépenses se
     * paient en une fois, et le partage doit se demander, pas s'afficher. Le
     * nombre de fois reste la seule source de vérité — un « 1 » veut dire
     * éteint — pour qu'un interrupteur et un échéancier ne puissent jamais se
     * contredire.
     */
    private var splitting: Binding<Bool> {
        Binding(
            get: { instalmentCount > 1 },
            set: { on in
                UISelectionFeedbackGenerator().selectionChanged()
                withAnimation(.snappy(duration: 0.2)) {
                    instalmentCount = on ? Self.defaultInstalmentCount : 1
                    instalmentEach = ""
                }
            }
        )
    }

    /*
     * Le nombre de fois, la mensualité, et ce que ça coûte vraiment.
     *
     * Les mêmes capsules que le choix dépense/entrée/virement, parce que c'est
     * la même sorte de décision : un petit nombre de possibilités qu'on veut
     * voir toutes à la fois, et non une liste déroulante système qui cache
     * cinq choix derrière un chevron et ne ressemble à rien d'autre ici.
     *
     * La mensualité reste vide tant qu'il n'y a pas de frais : c'est le cas
     * d'un « quatre fois sans frais », et un champ prérempli inviterait à
     * corriger un chiffre déjà juste. La saisir est ce qui fait apparaître le
     * coût réel.
     */
    private var instalmentRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: splitting) {
                HStack(spacing: 13) {
                    RowIcon("calendar.badge.clock")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t("v2.add.instalments", "En plusieurs fois"))
                            .font(.system(size: 14.5))
                            .foregroundStyle(Florin.text)
                        Text(t("v2.add.instalmentsHint", "Une échéance par mois, en prévision"))
                            .font(.system(size: 12))
                            .foregroundStyle(Florin.text3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .tint(Florin.control)

            if instalmentCount > 1 {
                HStack(spacing: 8) {
                    ForEach(Self.instalmentChoices, id: \.self) { count in
                        instalmentChip(count)
                    }
                }
            }

            // Pas avant qu'il y ait un prix : à zéro, le récapitulatif
            // annonçait « 0 × 0,00 € », ce qui est faux et ce qu'on voit
            // forcément puisque le partage se choisit avant de taper le
            // montant aussi souvent qu'après.
            if instalmentCount > 1, !instalmentAmounts.isEmpty {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Text(t("v2.add.instalmentsEach", "Mensualité"))
                            .font(.system(size: 14))
                            .foregroundStyle(Florin.text2)
                        Spacer(minLength: 8)
                        TextField(
                            Self.plain(instalmentAmounts.first ?? 0, locale: localeTag),
                            text: $instalmentEach
                        )
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .font(.system(size: 15, weight: .medium))
                        .frame(maxWidth: 110)
                    }
                    Hairline()
                    instalmentTotals
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    private func instalmentChip(_ count: Int) -> some View {
        let active = instalmentCount == count
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            withAnimation(.snappy(duration: 0.2)) {
                instalmentCount = count
                // Changer d'échéancier rend caduque une mensualité saisie pour
                // le précédent : la garder afficherait un coût qui n'est celui
                // d'aucune des deux offres.
                instalmentEach = ""
            }
        } label: {
            Text("\(count)×")
                .font(.system(size: 14.5, weight: active ? .semibold : .medium))
                .lineLimit(1)
                // Six capsules sur la largeur d'un iPhone mini laissent
                // quarante-six points chacune : « Non » y tient, mais de peu,
                // et une langue plus longue n'y tiendrait pas.
                .minimumScaleFactor(0.8)
                .foregroundStyle(active ? Florin.accent : Florin.text2)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(active ? Florin.accent.opacity(0.16) : Color.clear, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        active ? Florin.accent.opacity(0.5) : Florin.text.opacity(0.10),
                        lineWidth: 1
                    )
                )
        }
        .buttonStyle(.plain)
    }

    /*
     * Deux lignes : ce qu'on rend, et ce que ça coûte.
     *
     * La seconde est la raison d'être de tout le reste. « 2 % de frais en
     * trois fois » n'est pas un crédit à 2 % : un tiers est rendu tout de
     * suite et les deux autres ne sont empruntés qu'un mois et deux mois, si
     * bien que le taux annuel équivalent tourne autour de vingt-cinq pour
     * cent — l'ordre de grandeur d'un découvert. Il est teinté comme une
     * dépense au-delà de dix pour cent, parce qu'à ce niveau ce n'est plus une
     * facilité mais un crédit, et que personne ne lit un chiffre gris.
     */
    @ViewBuilder
    private var instalmentTotals: some View {
        let amounts = instalmentAmounts
        let due = amounts.reduce(0, +)
        let fees = LocalInstalments.fees(purchase: magnitude, instalments: amounts)
        let rate = LocalInstalments.annualRate(purchase: magnitude, instalments: amounts)
        VStack(spacing: 7) {
            HStack {
                Text(Self.shape(amounts, locale: localeTag, currency: currency))
                    .foregroundStyle(Florin.text2)
                Spacer(minLength: 8)
                Text(Money.string(due, locale: localeTag, currency: currency))
                    .foregroundStyle(Florin.text)
                    .fontWeight(.medium)
            }
            HStack {
                Text(t("v2.add.instalmentsFees", "Frais"))
                    .foregroundStyle(Florin.text2)
                Spacer(minLength: 8)
                if fees > 0.004, let rate, rate > 0 {
                    Text(
                        "\(Money.string(fees, locale: localeTag, currency: currency))  ·  "
                            + t("v2.add.instalmentsPerYear", "{rate} par an",
                                ["rate": Money.percent(rate, locale: localeTag)])
                    )
                    .foregroundStyle(rate > 0.10 ? Florin.negative : Florin.text)
                    .fontWeight(.medium)
                } else {
                    Text(t("v2.add.instalmentsNoFees", "Sans frais"))
                        .foregroundStyle(Florin.positive)
                        .fontWeight(.medium)
                }
            }
        }
        .font(.system(size: 13))
    }

    /// L'échéancier tel qu'il sera écrit, groupes d'échéances égales compris.
    private static func shape(_ amounts: [Double], locale: String, currency: String) -> String {
        LocalInstalments.describe(amounts) {
            Money.string($0, locale: locale, currency: currency)
        }
    }

    /// Book at midday so a timezone shift can never move a transaction to the
    /// day before, which would silently land it in the wrong month.
    private func noonOn(_ day: Date) -> Date {
        Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: day) ?? day
    }

    /// An amount the way the reader's locale writes it, and no grouping — a
    /// space between the thousands is a character the decimal pad cannot type.
    private static func plain(_ value: Double, locale: String) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: locale)
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
}
