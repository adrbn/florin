import PhotosUI
import SwiftUI
import UIKit

/// Donner à un marchand le nom sous lequel on le connaît, et sa tête.
///
/// Le nom, puis ce que montre sa bulle : le logo pris sur son site, ou un
/// emoji. En haut, la bulle telle qu'elle apparaîtra, qui change pendant qu'on
/// tape. En bas, combien d'opérations sont concernées — toutes celles de ce
/// marchand, passées et à venir. Sans ce compte, on ne saurait pas si l'on
/// modifie une ligne ou trois ans d'historique.
struct MerchantNameSheet: View {
    let key: String
    /// Le libellé de la banque, nettoyé : ce qu'on renomme, dit en clair.
    let bankLabel: String
    let t: Strings
    /// What the row shows without a logo, so the preview matches it.
    var categoryEmoji: String?
    /// « Renommer le marchand », sauf quand la clé ne désigne qu'une série.
    var title: String?
    /// Ce que le renommage atteindra, quand ce n'est pas un marchand et que
    /// compter ses opérations ne veut rien dire — un achat en plusieurs fois,
    /// par exemple, dont la portée est son échéancier et rien d'autre.
    var reach: String?

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var logos = MerchantLogos.shared
    @State private var name: String
    @State private var site: String
    @State private var emoji: String
    /// Le site de l'aperçu, pris une fois la frappe posée : pas une requête
    /// par lettre tapée.
    @State private var previewSite: String?
    @State private var count: Int?
    @State private var failure: String?
    /// L'image choisie pour ce marchand, et si elle a bougé depuis l'ouverture.
    @State private var picture: UIImage?
    @State private var picked: PhotosPickerItem?
    @State private var pictureChanged = false
    /// La feuille de Contacts, ouverte à la demande. Voir `ContactPicker` :
    /// elle ne demande aucune permission et ne rend qu'un contact.
    @State private var pickingContact = false
    /// Une adresse d'image collée, et le téléchargement en cours.
    @State private var askingURL = false
    @State private var pastedURL = ""
    @State private var fetching = false
    @FocusState private var focused: Bool
    /// Les noms déjà donnés à des libellés voisins — voir
    /// `MerchantNames.neighbours(of:)`.
    @State private var nearby: [String] = []

    private let existing: String?
    private let existingMark: MerchantLogos.Mark?
    /*
     * La marque montrée est-elle celle d'un AUTRE libellé ?
     *
     * Deux libellés du même commerce se lisent l'un l'autre : la tape hérite
     * de la tête posée sur la ligne du relevé, et rien n'est recopié — le
     * lien se relit à chaque affichage. La feuille, elle, préremplissait le
     * site et l'emoji avec ces valeurs héritées, et `retryable` suffisait à
     * les RÉÉCRIRE sous la clé d'ici au premier enregistrement, fût-ce pour
     * un simple renommage. La copie était partielle — la photo ne suit pas,
     * elle se lit sous la clé qui la porte — et la copie, étant exacte,
     * passait devant l'originale : la boutique perdait son logo pour l'emoji,
     * le jour où on lui donnait son nom.
     *
     * Une marque héritée ne se réécrit donc pas toute seule. Et si on la
     * modifie vraiment, elle se matérialise ENTIÈRE, photo comprise.
     */
    private let inheritedMark: Bool

    init(key: String, bankLabel: String, t: Strings, categoryEmoji: String? = nil,
         title: String? = nil, reach: String? = nil) {
        self.key = key
        self.bankLabel = bankLabel
        self.t = t
        self.categoryEmoji = categoryEmoji
        self.title = title
        self.reach = reach
        let existing = MerchantNames.shared.name(forKey: key)
        self.existing = existing
        let mark = MerchantLogos.shared.mark(forKey: key)
        let markKey = MerchantLogos.shared.markKey(forKey: key)
        self.existingMark = mark
        self.inheritedMark = markKey != nil && markKey != key
        _name = State(initialValue: existing ?? "")
        _site = State(initialValue: mark?.domain ?? "")
        _emoji = State(initialValue: mark?.emoji ?? "")
        _previewSite = State(initialValue: mark?.domain)
        _picture = State(initialValue: mark?.hasPicture == true
                         ? MerchantLogos.shared.picture(forKey: markKey ?? key) : nil)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var typedSite: String { site.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var domain: String? { MerchantLogos.normalizedDomain(typedSite) }
    private var siteIsValid: Bool { typedSite.isEmpty || domain != nil }
    /// The name being typed counts first: renaming a label "Netflix" shows
    /// Netflix's logo before saving.
    private var known: String? {
        KnownMerchants.domain(forKey: key)
            ?? (trimmed.isEmpty ? nil : KnownMerchants.domain(forKey: trimmed))
            ?? logos.knownDomain(forKey: key)
    }

    private var nameChanged: Bool { trimmed != (existing ?? "") }
    private var markChanged: Bool {
        domain != existingMark?.domain || (emoji.isEmpty ? nil : emoji) != existingMark?.emoji
    }
    /*
     * Le meme site, retape expres, vaut un nouvel essai.
     *
     * Une adresse qui n'a pas donne d'icone est retenue comme un echec, et
     * seul un enregistrement l'oublie. Or `markChanged` est faux quand on
     * retape la meme : le bouton se grisait precisement dans le cas ou il
     * faudrait reessayer — et « https://www.site.fr/de » se normalise en
     * « site.fr », donc l'ecran semblait ignorer une adresse differente.
     */
    private var retryable: Bool {
        !inheritedMark && domain != nil && domain == existingMark?.domain
    }

    /*
     * La phrase sous le champ dit où on en est, pas seulement ce qu'on peut.
     *
     * Une adresse tapée partait chercher son icône en silence : la bulle
     * restait vide, et rien ne disait si c'était en cours, si le site n'en
     * avait pas, ou si l'adresse était à refaire. Les trois se disent ici,
     * et la recherche l'emporte sur les conseils — c'est ce qu'on regarde
     * quand on vient de taper.
     */
    private var logoNote: String {
        guard siteIsValid else { return t("v2.merchant.badSite", "Ce n'est pas une adresse de site") }
        if picture == nil, emoji.isEmpty, logos.enabled, let domain = previewSite {
            switch logos.outcome(domain: domain) {
            case .searching: return t("v2.merchant.logoSearching", "Recherche de l'icône…")
            case .found: return t("v2.merchant.logoFound", "Icône trouvée")
            case .missing:
                return t(
                    "v2.merchant.logoMissing",
                    "Ce site ne livre pas d'icône. Un emoji ou une image fera l'affaire."
                )
            }
        }
        return retryable
            ? t("v2.merchant.sameSite", "Même site : « Enregistrer » redemande l'icône")
            : t("v2.merchant.logoHint", "Le logo vient de ce site, sauf si vous choisissez un emoji")
    }

    private var logoNoteTone: Color {
        guard siteIsValid else { return Florin.negative }
        if picture == nil, emoji.isEmpty, logos.enabled, let domain = previewSite,
           case .found = logos.outcome(domain: domain) {
            return Florin.positive
        }
        return Florin.text3
    }
    private var canSave: Bool {
        siteIsValid && (nameChanged || markChanged || pictureChanged || retryable)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    preview

                    VStack(alignment: .leading, spacing: 10) {
                        Eyebrow(text: t("v2.merchant.name", "Nom affiché"))
                        TextField(PayeeText.bankName(bankLabel), text: $name)
                            .font(.system(size: 17))
                            .focused($focused)
                            .submitLabel(.done)
                            .padding(.vertical, 13)
                            .padding(.horizontal, 16)
                            .florinGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                        /*
                         * Le nom qu'on a déjà donné à côté.
                         *
                         * Deux libellés ne se réunissent que sous un nom
                         * identique au caractère près : le retaper de mémoire
                         * est l'endroit exact où l'on fabrique un doublon.
                         * Les pastilles rendent le nom existant au lieu de le
                         * faire deviner.
                         */
                        SuggestionPills(items: nearbyMatches.map { name in
                            let face = MerchantLogos.shared.face(for: name)
                            return SuggestionPills.Item(
                                id: name, label: name,
                                emoji: face?.emoji, logo: face?.logo,
                                chosen: name == trimmed
                            )
                        }, inset: 0) { picked in
                            name = picked.label
                            focused = false
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Eyebrow(text: t("v2.merchant.logo", "Logo"))
                        HStack(spacing: 10) {
                            TextField(
                                known ?? t("v2.merchant.sitePlaceholder", "exemple.fr"),
                                text: $site
                            )
                            .font(.system(size: 17))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(.vertical, 13)
                            .padding(.horizontal, 16)
                            .florinGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                            // A glyph, not an emoji, when empty: a coloured 🙂 there
                            // read as one already chosen.
                            TextField("", text: $emoji)
                                .font(.system(size: 22))
                                .overlay {
                                    if emoji.isEmpty {
                                        Image(systemName: "face.smiling")
                                            .font(.system(size: 20))
                                            .foregroundStyle(Florin.text3)
                                            .allowsHitTesting(false)
                                    }
                                }
                                .multilineTextAlignment(.center)
                                .frame(width: 60)
                                .padding(.vertical, 9)
                                .florinGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .onChange(of: emoji) { _, new in
                                    let kept = new.last(where: Self.isEmoji).map(String.init) ?? ""
                                    if kept != new { emoji = kept }
                                }
                        }
                        Text(logoNote)
                            .font(.system(size: 12.5))
                            .foregroundStyle(logoNoteTone)
                    }

                    /*
                     * Quand aucun site ne donne de logo.
                     *
                     * Un petit commerçant n'a souvent ni icône ni site, et
                     * l'emoji ne ressemble pas toujours à ce qu'on a en tête.
                     * Une photo prise soi-même — la devanture, une carte de
                     * visite — fait alors le travail. Elle est réduite avant
                     * d'être gardée : la bulle est ronde et petite, la base
                     * se sauvegarde et se recopie.
                     */
                    VStack(alignment: .leading, spacing: 10) {
                        Eyebrow(text: t("v2.merchant.picture", "Image"))
                        HStack(spacing: 12) {
                            PhotosPicker(selection: $picked, matching: .images, photoLibrary: .shared()) {
                                Label(
                                    picture == nil
                                        ? t("v2.merchant.pictureChoose", "Choisir une image")
                                        : t("v2.merchant.pictureChange", "Changer l'image"),
                                    systemImage: "photo.on.rectangle.angled"
                                )
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Florin.text)
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                                .florinGlass(in: Capsule())
                            }
                            .buttonStyle(.plain)

                            /*
                             * Une image se trouve plus souvent sur le web que
                             * dans la photothèque : on tombe sur le logo d'un
                             * commerçant en le cherchant, et le faire passer
                             * par une capture d'écran puis un recadrage, pour
                             * une bulle de trente-quatre points, est un détour
                             * que rien ne justifie. Même destination que la
                             * photothèque — `setPicture` ne sait pas d'où
                             * l'image vient et n'a pas à le savoir.
                             */
                            /*
                             * Une personne n'a ni site ni logo : elle a une
                             * tête, et elle est déjà dans le téléphone.
                             *
                             * Les lignes de gens — l'addition qu'on partage,
                             * l'argent qu'on se rend — arrivaient sous un
                             * prénom nu, à qui il fallait ensuite trouver une
                             * image dans la photothèque. Le carnet en a déjà
                             * une, et le nom avec : la feuille remplit les
                             * deux d'un geste. Voir `ContactPicker` pour ce
                             * qu'elle lit — ce contact-là, et rien d'autre.
                             */
                            Button { pickingContact = true } label: {
                                Image(systemName: "person.crop.circle")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(Florin.text)
                                    .frame(width: 46, height: 46)
                                    .florinGlass(in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                t("v2.merchant.pictureContact", "Depuis mes contacts")
                            )

                            Button { askingURL = true } label: {
                                Image(systemName: fetching ? "arrow.down.circle" : "link")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(Florin.text)
                                    .frame(width: 46, height: 46)
                                    .florinGlass(in: Circle())
                                    .symbolEffect(.pulse, isActive: fetching)
                            }
                            .buttonStyle(.plain)
                            .disabled(fetching)

                            if picture != nil {
                                Button {
                                    picture = nil
                                    picked = nil
                                    pictureChanged = true
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(Florin.negative)
                                        .frame(width: 46, height: 46)
                                        .florinGlass(in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        Text(t(
                            "v2.merchant.pictureHint",
                            "Recadrée au carré et compressée. Elle passe avant le site et l'emoji."
                        ) + " " + t(
                            "v2.merchant.pictureContactHint",
                            "Un contact donne son nom et sa photo ; Florin ne lit que celui que vous choisissez."
                        ))
                        .font(.system(size: 12.5))
                        .foregroundStyle(Florin.text3)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    if let reach {
                        Text(reach)
                            .font(.system(size: 13.5))
                            .foregroundStyle(Florin.text2)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let count {
                        Text(MerchantNames.series(of: key) != nil
                            ? t(
                                "v2.merchant.reachSeries",
                                "S'applique à ses {count} opérations de ce montant, et à celles qui arriveront. Les autres opérations de ce bénéficiaire gardent leur nom.",
                                ["count": count]
                            )
                            : t(
                                "v2.merchant.reach",
                                "S'applique à ses {count} opérations, et à celles qui arriveront.",
                                ["count": count]
                            ))
                        .font(.system(size: 13.5))
                        .foregroundStyle(Florin.text2)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    Button { save() } label: {
                        Text(t("v2.common.save", "Enregistrer"))
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Florin.onAccent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 54)
                            .background(Florin.accent, in: Capsule())
                            .opacity(canSave ? 1 : 0.4)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSave)

                    if existing != nil {
                        Button { save(name: "") } label: {
                            Text(t("v2.merchant.reset", "Revenir au nom de la banque"))
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Florin.negative)
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, Florin.gutter)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(title ?? t("v2.merchant.title", "Renommer le marchand"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("v2.common.cancel", "Annuler")) { dismiss() }
                }
            }
        }
        .presentationBackground { Backdrop(tint: TabRoute.activity.tint, floor: true) }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .task {
            count = MerchantNames.shared.usage(ofKey: key)
            nearby = MerchantNames.shared.neighbours(of: key)
            focused = true
        }
        .task(id: picked) {
            guard let picked,
                  let data = try? await picked.loadTransferable(type: Data.self),
                  let image = UIImage(data: data)
            else { return }
            picture = image
            pictureChanged = true
        }
        .sheet(isPresented: $pickingContact) {
            ContactPicker { chosen, image in
                // Le nom d'abord, et seulement s'il y en a un : un contact
                // sans prénom ni nom ne doit pas effacer celui qu'on a tapé.
                let clean = chosen.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { name = clean }
                // La photo quand le carnet en a une. Sinon le nom suffit, et
                // la bulle garde ses initiales — c'est déjà ce qu'elle fait.
                if let image {
                    picture = image
                    picked = nil
                    pictureChanged = true
                }
            }
            .ignoresSafeArea()
        }
        .alert(
            t("v2.merchant.pictureURL", "Adresse de l'image"),
            isPresented: $askingURL
        ) {
            TextField("https://…", text: $pastedURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button(t("v2.common.cancel", "Annuler"), role: .cancel) { pastedURL = "" }
            Button(t("v2.merchant.pictureFetch", "Charger")) { Task { await fetchPicture() } }
        } message: {
            Text(t(
                "v2.merchant.pictureURLHint",
                "Colle l'adresse d'une image. Elle est téléchargée une fois puis gardée sur l'appareil."
            ))
        }
        .task(id: typedSite) {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            previewSite = domain
        }
        .alert(
            title ?? t("v2.merchant.title", "Renommer le marchand"),
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
        ) {
            Button("OK", role: .cancel) { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    /// Ce qui ressemble à ce qu'on écrit — et tout, quand rien n'y ressemble :
    /// un nom neuf en cours de frappe ne doit pas faire disparaître ceux qui
    /// restent à une tape.
    private var nearbyMatches: [String] {
        guard !trimmed.isEmpty else { return nearby }
        let hits = nearby.filter { $0.localizedCaseInsensitiveContains(trimmed) }
        return hits.isEmpty ? nearby : hits
    }

    /// La bulle et le nom, comme dans la liste des opérations.
    private var preview: some View {
        let site = typedSite.isEmpty ? known : previewSite
        // Ce que la bulle montrera, dans l'ordre où elle choisit.
        let logo = picture ?? (emoji.isEmpty && logos.enabled ? site.flatMap(logos.logo(domain:)) : nil)
        return HStack(spacing: 14) {
            Bubble(
                label: bankLabel,
                name: trimmed.isEmpty ? bankLabel : trimmed,
                chosen: picture == nil && !emoji.isEmpty ? emoji : nil,
                emoji: picture != nil ? nil : categoryEmoji,
                size: 52, logo: logo
            )
            VStack(alignment: .leading, spacing: 3) {
                Text(trimmed.isEmpty ? PayeeText.bankName(bankLabel) : trimmed)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Florin.text)
                    .lineLimit(1)
                Text(bankLabel)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Florin.text3)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .florinSurface()
    }

    /*
     * Télécharger l'image d'une adresse collée.
     *
     * Une seule requête, et ce qui en revient doit être une image : un lien
     * vers une PAGE qui montre une image rend du HTML, que `UIImage` refuse —
     * d'où le message plutôt qu'une bulle restée vide sans explication. Rien
     * n'est gardé de l'adresse : l'image est copiée sur l'appareil et le lien
     * oublié, sinon la bulle dépendrait d'un serveur tiers pour s'afficher.
     */
    private func fetchPicture() async {
        let text = pastedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        pastedURL = ""
        guard var url = URL(string: text), url.host() != nil else {
            failure = t("v2.merchant.pictureBadURL", "Cette adresse n'est pas valide.")
            return
        }
        if url.scheme == nil { url = URL(string: "https://" + text) ?? url }
        guard url.scheme == "https" || url.scheme == "http" else {
            failure = t("v2.merchant.pictureBadURL", "Cette adresse n'est pas valide.")
            return
        }
        fetching = true
        defer { fetching = false }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let image = UIImage(data: data)
        else {
            failure = t(
                "v2.merchant.pictureNotImage",
                "Rien d'affichable à cette adresse. Vérifie que le lien pointe sur l'image elle-même."
            )
            return
        }
        picture = image
        pictureChanged = true
    }

    private func save(name reset: String? = nil) {
        let newName = reset ?? trimmed
        do {
            if newName != (existing ?? "") { try MerchantNames.shared.rename(key: key, to: newName) }
            if markChanged || retryable {
                // `setMark` oublie l'echec retenu pour ce domaine : reecrire
                // la meme valeur est ce qui relance la recherche d'icone.
                try logos.setMark(key: key, domain: domain, emoji: emoji.isEmpty ? nil : emoji)
                // Une identité héritée se matérialise entière ou pas du tout :
                // le site et l'emoji viennent d'être posés ici, la photo les suit.
                if inheritedMark, !pictureChanged, let picture {
                    try logos.setPicture(key: key, image: picture)
                }
            }
            if pictureChanged { try logos.setPicture(key: key, image: picture) }
            dismiss()
        } catch {
            failure = error.localizedDescription
        }
    }

    /// A pictograph, not a digit or a "#" — which Unicode also counts as emoji.
    static func isEmoji(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        if scalars.contains(where: \.properties.isEmojiPresentation) { return true }
        return scalars.count > 1 && scalars.first?.properties.isEmoji == true
    }
}
