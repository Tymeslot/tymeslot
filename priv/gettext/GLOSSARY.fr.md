# Tymeslot: French (fr) Translation Style Guide & Termbase

Authoritative. Mined from the ~3,800 already-translated French msgstrs, with the drifting
terms resolved in a single terminology pass (marked **[SETTLED]**). Follow this exactly.
Where this guide contradicts an existing msgstr in the repo, **this guide wins**: the
existing string is drift and is being corrected.

French decisions are made on French grounds. Do not port a choice across from
[`GLOSSARY.de.md`](GLOSSARY.de.md); the two languages resolve the same ambiguity differently
(German keeps *Dashboard* as a loanword, French translates it).

---

## 1. REGISTER

**Formal *vous* / *votre* is the rule.** Dashboard, admin, account mail and marketing use
nothing else, and it is the first text of every guest-facing string. The guest catalogues
carry *tu* as a second text beside it: see *Second form for guests* below. *Tu* stands
nowhere outside a marker, apart from the share message described next.

**One exception in the dashboard: words the host sends, in their own voice, to someone they
know.** The onboarding share message (`Hi %{name}, you can pick a time with me here: %{url}`
and its no-name variant) is written in *tu*: *Bonjour %{name}, tu peux choisir un créneau avec moi
ici : %{url}*. The email-signature line (`Book a time with me: %{url}`) reaches strangers
and stays *vous* (*Réservez un créneau avec moi*); the share subject is an infinitive
(*Réserver un créneau avec moi*) so it fits either.

**Imperative vs infinitive** follows the standard French-UI split, and it is consistent
across the catalogue:

- **Infinitive for buttons and actions**: `Annuler`, `Enregistrer`, `Ajouter`, `Supprimer`,
  `Modifier`, `Reporter`, `Réserver la réunion`, `Sélectionner une date`.
- **Imperative for instructional prose and help text**: `Choisissez votre style`,
  `Saisissez votre mot de passe`, `Connectez au moins un calendrier`.

**Confirmation dialogs** open with `Voulez-vous vraiment …`, not `Êtes-vous sûr(e) de
vouloir …`. The first is the house form and the majority.

### Second form for guests

A host can have their guests addressed as *tu* instead of *vous*. In the guest catalogues (the booking pages and guest mail: `booking*`, `common`, `datetime`, `emails`, `emails_booking*`, `emails_polls`, `embed`, `errors`, `errors_input`, and `saas_booking` in the managed overlay) both forms sit in one msgstr, inside a marker: `<<vous text|tu text>>`, always in that order.

**The marker**

- The first text is the *vous* wording, and reading only the first texts must give a complete, correct *vous* sentence. Change it like any other translation, then bring the second text into line.
- Mark whole words, and the smallest run that differs: `<<Choisissez|Choisis>> une option`. Neighbouring words that both change share one marker: `<<Vérifiez votre|Vérifie ton>> e-mail de confirmation.` Elided forms are whole words too: `<<vous est|t’est>>`, never `t’` alone.
- At most two markers in a sentence. Beyond that, one marker holds the whole changing stretch.
- No nesting, one `|` per marker, the same `%{placeholders}`, tags and spacing on both sides.
- A plural is marked in both `msgstr[0]` and `msgstr[1]`, or in neither.
- An entry whose English says *you*, *your* or *please* but whose French addresses nobody gets the translator comment `# one form` above it and no marker: *Tout est prêt !*, *Rendez-vous %{time_until} !* (a noun here, so it fits both).
- An imperative without a pronoun (*Choisissez*, *Rechargez*, *Votez*) needs a marker, and no check finds it: it is the translator's to notice. Infinitive buttons (*Réserver la réunion*) and first-person plurals (*Prenons rendez-vous !*) need none.
- Text only the host reads, in a guest catalogue, is marked like the rest. The host always gets the first form. Left unmarked, it needs the comment `# host only`.

**The *tu* wording**

- Same terms, tone, punctuation and length as the *vous* text. Nothing chummier: no *salut*, no added exclamation marks, no slang, and *Bonjour %{name}* stays.
- *Veuillez* + infinitive becomes a plain imperative: *Veuillez réessayer* → *Réessaie*. No *s’il te plaît*, no *merci de*, unless the *vous* text has it. A second infinitive governed by *veuillez* becomes an imperative as well: *Veuillez actualiser la page et réessayer* → *Actualise la page et réessaie*.
- Imperatives in -er take no -s (*vérifie*, *clique*, *annule*, *réessaie*), except before *en* and *y*: *supprimes-en*, *demandes-en un nouveau*, *sélectionnes-en un autre*. *Réessayer* gives *réessaie*, and *payer* *tu paies*; not *réessaye*, *payes*.
- Pronouns move behind the verb when *veuillez* goes: *Veuillez l’activer* → *Active-le*, *Veuillez en choisir au moins* → *Choisis-en au moins*. *L’* hides the gender and *-le* / *-la* shows it, so check what is meant: *Cette application nécessite JavaScript …* → *Active-le* (JavaScript, not the application), *Veuillez l’ouvrir en HTTPS* → *Ouvre-la* (the page).
- *Te* elides before a vowel, with U+2019: *t’envoyer*, *t’appeler*, *nous t’avons envoyé*. *Tu* never elides: *tu as*, not *t’as*.
- *Ton / ta / tes* agree with the noun, and *ton* stands before a feminine noun starting with a vowel: *ton adresse*, *ton invitation*, *ton absence*, but *ta propre adresse*, *ta dernière action*.
- Questions keep the inversion of the *vous* text (*Souhaites-tu*, *Peux-tu*, *Quand es-tu disponible ?*).
- **The guest's gender is unknown.** A participle or adjective that would agree with *tu* is rephrased in the second text, with no *(e)*, slash or middle dot, even where the *vous* text shows a masculine or a *(e)*. Epicene words (*disponible*) are fine, and so is a participle with *avoir* and nothing to agree with (*tu as reçu*).

**Worked examples**

| English | msgstr |
|---|---|
| Please select a date | `<<Veuillez sélectionner\|Sélectionne>> une date` |
| Host could not be found. Please refresh and try again. | `Impossible de trouver l’organisateur. <<Veuillez actualiser\|Actualise>> la page et <<réessayer\|réessaie>>.` |
| Need to reschedule? Check your confirmation email. | `Besoin de reporter ? <<Vérifiez votre\|Vérifie ton>> e-mail de confirmation.` |
| Let me know what you'd like to discuss... | `<<Dites-moi\|Dis-moi>> de quoi <<vous souhaitez\|tu souhaites>> discuter...` |
| We'll call you | `Nous <<vous appellerons\|t’appellerons>>` |
| Your booking is held until %{time}. | `Le créneau <<vous est\|t’est>> réservé jusqu’à %{time}.` |
| The guest email must differ from your own address | `L’adresse e-mail de l’invité doit être différente de la <<vôtre\|tienne>>` |
| This voting link is no longer valid. Please ask for a new one on the poll's page. | `Ce lien de vote n’est plus valide. <<Demandez-en\|Demandes-en>> un nouveau sur la page du sondage.` |
| I'm looking forward to our conversation! | `Au plaisir de discuter avec <<vous\|toi>> !` |
| If you have any questions, please don't hesitate to reach out. | `<<N’hésitez\|N’hésite>> pas à me contacter si <<vous avez\|tu as>> des questions.` |

Rephrased so that the guest's gender does not show:

| *vous* text | *tu* text |
|---|---|
| Êtes-vous sûr de vouloir annuler ce rendez-vous ? | Veux-tu vraiment annuler ce rendez-vous ? |
| SEREZ-VOUS PRÉSENT(E) ? | SERAS-TU LÀ ? |
| … vous êtes intégralement remboursé. | … ton paiement t’est intégralement remboursé. |
| … la personne qui vous a invité ou l’organisateur. | … la personne qui t’a envoyé l’invitation ou l’organisateur. |
| %{host} vous a invité à aider à choisir un horaire … | %{host} t’a proposé d’aider à choisir un horaire … |
| … ajouter votre propre adresse e-mail comme invité. | … ajouter ta propre adresse e-mail à la liste des invités. |

And three whose *vous* wording has no direct counterpart: *Veuillez excuser ce désagrément.* → *Je te présente mes excuses pour ce désagrément.* (the house apology, §6; *Excuse-moi* is too casual for a cancelled appointment); *Vérification... veuillez patienter.* → *Vérification... un instant.* (*patiente* there reads as an adjective); *Si vous souhaitez toujours vous rencontrer* → *Si tu souhaites toujours que la réunion ait lieu*.

---

## 2. GLOSSARY

The core domain terms. The left column is the **English source word**, and the mapping is
one-way and strict: the same English word gets the same French word everywhere.

| English | French |
|---|---|
| **meeting** | **réunion** **[SETTLED]**, never *rendez-vous* |
| **appointment** | **rendez-vous** **[SETTLED]**, never *réunion* |
| booking (noun) | **réservation** |
| to book | **réserver** |
| meeting type | **type de réunion** |
| event type | **type d’événement** (the English source distinguishes the two; so does the French) |
| **slot / time slot** | **créneau** **[SETTLED]**, never *plage horaire* for a single bookable slot |
| **host** (the person) | **organisateur** **[SETTLED]**, never *hôte* |
| **organiser / organizer** | **organisateur**: the same person as *host*; French uses one word for both |
| hosted by | **organisé par** |
| host page (embed target) | **page hôte**: the *only* surviving use of *hôte*, and a different sense (a machine, not a person) |
| attendee | **participant** |
| guest | **invité** / **invités** |
| **availability** | **disponibilités** (plural) for the nav item and the page title **[SETTLED]**; *disponibilité* (singular) only for the abstract concept ("la disponibilité est calculée en direct") |
| available times | **créneaux disponibles** |
| **buffer / buffer time** | **marge** / **temps de marge** **[SETTLED]**, never *tampon* |
| calendar | **calendrier** **[SETTLED]**, never *agenda*, also in emails (*mon calendrier est déjà à jour*) and compounds (*invitation de calendrier*, *entrée de calendrier*); *agenda* only for the calendar’s Agenda view, the English *diary*, and Google Agenda |
| schedule (verb) | **planifier** |
| scheduling (noun), product and dashboard sense | **planification** (the *Planification* feature section, "core scheduling is free" → *la planification de base*) |
| **scheduling** in marketing taglines, page titles, SEO titles and the product descriptor | **prise de rendez-vous** **[SETTLED]**: "Open-Source Meeting Scheduling Software" → *Logiciel open source de prise de rendez-vous*, "the open-source scheduling platform" → *la plateforme open source de prise de rendez-vous*, "scheduling tool" in a title or FAQ question → *outil de prise de rendez-vous*. French readers search for *prise de rendez-vous*; *planification* reads as project planning there |
| **reschedule** (verb) | **reporter** **[SETTLED]**, never *reprogrammer* |
| reschedule (noun) | **report** |
| cancel a meeting | **annuler** |
| cancel an action / dialog button | **Annuler** |
| cancelled | **annulé** / **annulée** |
| confirm / confirmation | **confirmer** / **confirmation** |
| **going** (guest RSVP) | **présent** **[SETTLED]**, never *confirmé* (which is what a *booking* is) |
| declined (a guest) | **refusé**, distinct from **annulé** (a cancelled meeting) |
| timezone | **fuseau horaire** |
| duration | **durée** |
| theme (Quill/Rhythm booking theme) | **thème** (Quill/Rhythm stay verbatim) |
| event (calendar event) | **événement** |
| **dashboard** | **tableau de bord** **[SETTLED]**, never left as *Dashboard*, including *tableau de bord Stripe* |
| settings | **paramètres** |
| profile | **profil** |
| account | **compte** |
| log in / sign in (verb) | **se connecter** |
| sign up (verb) | **s’inscrire** |
| password | **mot de passe** |
| user | **utilisateur** |
| admin / administrator | **administrateur** |
| automation | **automatisation** |
| integration | **intégration** / **intégrations** |
| webhook | **webhook** (loanword) |
| subscription | **abonnement** |
| **plan** (pricing tier) | **forfait** **[SETTLED]**, never *offre* |
| **tier** (a rung of a pricing ladder) | **palier** **[SETTLED]**: "higher tiers" → *paliers supérieurs*, "per-seat tiers" → *paliers par siège* |
| free plan / free tier | **forfait gratuit**: the same product object; do not split it into two French words |
| billing | **facturation** |
| upgrade | **mettre à niveau** |
| payment | **paiement** |
| **refund** | **remboursement**: full → **remboursement intégral** **[SETTLED]** (never *total*); partial → **remboursement partiel** |
| card network (Visa, Mastercard: who holds a disputed payment's money) | **réseau de cartes bancaires** |
| video call | **appel vidéo** |
| location | **lieu** |
| reminder | **rappel** |
| **invalid** | **invalide** **[SETTLED]**, never *non valide* |

### Extended termbase

Settled while translating; reuse rather than re-coining.

| English | French |
|---|---|
| **tracker** | **traceur** **[SETTLED]**, never *traqueur*. This is the CNIL's own term ("cookies et autres traceurs"), so it is the register a French reader meets in privacy law and cookie banners. *Traqueur* is an anglicism-driven coinage. "tracker-free booking pages" → **pages de réservation sans traceurs** |
| **Privacy Policy** | **Politique de confidentialité** **[SETTLED]**, never *Règles de confidentialité* |
| Terms of Service | **Conditions d’utilisation** |
| privacy | **confidentialité** |
| privacy-first | **la confidentialité avant tout** |
| GDPR | **RGPD** |
| self-hosting / to self-host / self-hosted | **auto-hébergement** / **auto-héberger** / **auto-hébergé** |
| open source | **open source** (invariable, no hyphen) |
| closed-source | **code fermé** |
| managed cloud | **cloud géré** |
| data residency | **résidence des données** |
| data ownership | **maîtrise des données** |
| lock-in | **verrouillage propriétaire** |
| flat pricing | **tarification forfaitaire** |
| **platform fee** | **frais de plateforme** **[SETTLED]** (plural: *des frais de plateforme de 0,5 %*, *sans frais de plateforme*). Never *commission de plateforme* |
| **deposit** | **acompte** **[SETTLED]**, never *arrhes* (which carry a specific legal meaning in French consumer law) |
| **no-shows** | **rendez-vous non honorés** **[SETTLED]**. *Absences* is accepted as the short form in running prose where it takes a complement (*les absences aux séances*); never *no-shows* or *lapins* |
| **first-class CalDAV** | **CalDAV pris en charge à part entière** **[SETTLED]**; "first-class CalDAV support" → *prise en charge CalDAV à part entière* |
| managed service | **service géré** (same object as *cloud géré*) |
| per-seat / per-user | **par siège** / **par utilisateur** |
| "Free" as a price value | **Gratuit** (but tier *names* stay verbatim: Cloud Free, Cloud Pro, Pro, Enterprise) |
| two-way sync | **synchronisation bidirectionnelle** |
| free/busy | **libre/occupé** |
| booking link | **lien de réservation** |
| link (the username field: the host's address at `/<username>`) | **lien** (*Votre lien*, *Commencez votre lien par une lettre…*); never *nom d’utilisateur* in the onboarding wizard |
| **keep** (your link: save it somewhere you will find it) | **garder** (*Ou gardez-le pour plus tard*, *Commencez par envoyer ou garder votre lien*); never *conserver* or *enregistrer* here, which read as a save action |
| **Live** (onboarding step name and badge) | **En ligne** (*Votre page est en ligne*, *Presque en ligne*); *Live Preview* stays **Aperçu en direct** (see the *Preview / Live Preview* row) |
| Look (onboarding step: the theme) | **Style** (*Votre style*, *Comparer les styles*) |
| double bookings | **doubles réservations** |
| minimum notice | **préavis minimum** |
| booking window | **fenêtre de réservation** |
| interface language | **langue de l’interface** |
| Custom (a user-defined value) | **Personnalisé** |
| in-person (location) | **En personne** |
| unlisted | **Non répertorié** |
| Healthy (status badge) | **Opérationnel** |
| gradient | **dégradé** |
| week number / Wk | **semaine** / **Sem.** |
| **embed** (the concept: putting Tymeslot on your own site) | **intégration (sur votre site)** **[SETTLED]**; add *sur votre site* wherever *intégration* alone could be read as a calendar or video *intégration*. Never bare *l’embed* / *les embeds* |
| to embed | **intégrer** (*intégrer la page de réservation à votre site*) |
| the embedded element | **widget** (*widget de réservation*, *un thème par widget*) |
| embed guide | **guide d’intégration** |
| **inline embed** | **Intégration en ligne** **[SETTLED]**: Core's dashboard wording wins over marketing's *Embed inline*; in running prose *directement dans la page* or *calendrier intégré à la page* |
| **popup modal** | **Fenêtre modale** **[SETTLED]**, over marketing's *Modale popup*; in prose *en fenêtre modale* |
| floating button | **Bouton flottant** |
| Close modal | **Fermer la fenêtre modale** **[SETTLED]**, distinct from *Close dialogs* → **Fermer les boîtes de dialogue**; the English keeps modal and dialog apart, so French does too |
| **bookable times** (the hatched layer on the organiser's calendar) | **plages réservables**; *bookable* (pill) → **Réservable**. Not *disponibilités* and not *créneaux libres*: *free* is the opposite of *busy* |
| **Open for booking** (opening extra time for a meeting type) | **Ouvrir à la réservation**; the toast "Open for %{name} …" → **Ouvert pour %{name} …**; "Just this once" → **Uniquement cette fois**, "Every week" → **Chaque semaine** |
| **Layers** (calendar rail heading) | **Calques** |
| **Treat as Busy / Treat as Free** | **Considérer comme occupé / libre**; "Treat as" → **Considérer comme** |
| Block this time / Blocked | **Bloquer ce créneau** / **Bloqué** |
| Copy free times | **Copier les créneaux libres** |
| Request (pill for a booking awaiting approval) / Expired | **Demande** / **Expirée** (feminine, agreeing with *demande*) |
| **tell guests** (notify guests of a change to an event) | **prévenir les invités** (*Prévenir les invités*, *Supprimer et prévenir les invités*, *Impossible de prévenir les invités*, *Prévenez les invités une fois l’enregistrement terminé*); never *notifier* or *informer*. The message they receive is **une mise à jour** (*Les invités recevront une mise à jour*); the held, cancellable update is **en attente d’envoi** (*Cette mise à jour n’est plus en attente d’envoi*) |
| **Tymeslot meeting** (a booked meeting sent from the calendar) | **réunion Tymeslot** (*Envoyer comme réunion Tymeslot*, *Ajoutez un invité pour envoyer une réunion Tymeslot*), kept apart from a plain calendar entry, which is an **événement**. Never *événement Tymeslot*, and never bare *réunion* where the two could be confused |
| **Syncing** (a calendar write the provider has not confirmed yet) | **Synchronisation en cours**; in a sentence *Synchronisation avec votre calendrier en cours*. Never the bare *Synchronisation*, which reads as a setting or a section name |
| **Preview** / **Live Preview** | **Aperçu** (noun: *Aperçu du thème*, *Aperçu de la réservation*) and **prévisualiser** (verb: *Connectez un calendrier pour prévisualiser*) / **Aperçu en direct**. *Live* here is **en direct**, not the onboarding badge's *En ligne* |
| translation (noun; booking-page languages) | **traduction** (f., pl. **traductions**); *%{language} translations* → **Traductions : %{language}**, *Your %{language} translations* → **Vos traductions (%{language})**: `%{language}` is filled with the language’s own name, so it goes after a colon or in brackets, never after *en* or *de* |
| translate | **traduire**; the participle agrees with *textes* (*%{translated}/%{total} traduits*) |
| original language (the language the host writes their texts in) | **langue d’origine**; *in %{language}* → **dans la langue d’origine (%{language})**; the original text is **l’original** (*s’affiche dans sa version originale*); the badge beside that language is **originale**, agreeing with *langue* |
| translation language (a language the host translates into) | **langue de traduction** (pl. **langues de traduction**) |
| language switcher (the visitor-facing control on the booking page) | **sélecteur de langue** |
| Outdated (a translation whose original changed) | **Obsolète** (pl. **obsolètes**) |
| Missing (a text not translated yet) | **Manquant** as the status pill; in running text the verb **manquer** (*certains textes manquent*) |
| Translated (status) | **Traduit** |
| Review (the link to a language's review page) | **Vérifier** |
| **bot check** (the check itself, as an admin chooses it: ALTCHA or reCAPTCHA) | **vérification anti-bots** **[SETTLED]** (*Vérification anti-bots*, *la vérification anti-bots choisie ci-dessus*, *choisissez une autre vérification anti-bots*, *la vérification anti-bots facultative est émise et validée par votre propre serveur*). Never *vérification anti-spam* (the English says *bot*, not *spam*) and never *anti-robots*: *bot* is the word the catalogue already uses for Slack and Telegram bots. A bare "check" in the same admin context stays **vérification** |
| **bot protection** (the feature an admin switches on per form) | **protection anti-bots** **[SETTLED]** (*Protection anti-bots*, *Protection anti-bots pour l’inscription*, *Protection anti-bots pour les formulaires de réservation activée / désactivée*). Never *protection anti-robots* |
| **security verification** / **security check** (the neutral wording visitors see in errors) | **vérification de sécurité** **[SETTLED]** for both English words (*La vérification de sécurité a échoué*, *La vérification de sécurité n’a pas pu être effectuée*): visitors are not told what kind of check it is, so never *anti-bots* or *anti-spam* here, and French gains nothing from splitting *verification* and *check* into two words |
| **spam** | **spam** (m.), only where the English says *spam*: *protégés contre le spam*, *vérification anti-spam* (*spam check*), *finissent en spam*. Never a stand-in for the bot check. The mail folder is **dossier des spams** **[SETTLED]** (*vérifiez votre dossier des spams*) |
| **proof of work** | **preuve de travail**; "a proof-of-work check" → *une vérification par preuve de travail* |
| **site owner** (whoever runs the Tymeslot instance or the website the page is on, as visitors are told) | **responsable du site** **[SETTLED]** (*Veuillez prévenir le responsable du site*). Not *propriétaire du site* (the person running it need not own it) and never *organisateur*: it is not the host of a meeting |

**Weekday abbreviations:** `Lun.` · `Mar.` · `Mer.` · `Jeu.` · `Ven.` · `Sam.` · `Dim.`
**[SETTLED]**, with the full stop. French abbreviation by truncation takes a point, and
`Sem.` (Wk) already does.

> The **all-caps** msgids (`MON`, `TUE`, …) are a *separate* string used in the compact
> calendar strip, and they stay periodless: `LUN`, `MAR`, … Do not "fix" them to match.

### Booking series

A **series** is several sessions of one meeting type that a booker books with a host in one go; each **session** is one meeting of that series. The terms below are the ones `emails_booking_series` uses; keep them in every series string.

| English | fr |
|---|---|
| session (one meeting within a booking series) | **séance** (`Séance %{position} sur %{count}`, `Gérer toutes les séances`); never `session` |
| series (a booking series) | **série** (`Nouvelle série`) |
| recurring bookings (the Pro feature that lets a booker book a series) | **réservations récurrentes** (`Réservations récurrentes`, `Réservations de groupe et récurrentes`); always with the noun *réservation*, never *événement*. A recurring calendar event is another notion: **événement récurrent** |

### Packages of fixed dates

A **package** is all the fixed dates of one group meeting type, sold together at one price: the booker picks nothing, pays once and is booked on every date.

| English | fr |
|---|---|
| package (all the fixed dates of a group event, booked and paid as one) | **pack** (m., pl. **packs**; `un pack de %{count} dates`, `le pack entier`). Studios and course providers sell several dates at one price as a *pack*; never *forfait*, which is the pricing plan and appears on the same dashboard screens, nor *cycle*, which misreads in `Gérer votre cycle` |
| date (one meeting of a package, or of any fixed-dates type, with its day and time) | **date** (f.; `Date %{position} sur %{count}`), the word the fixed-dates strings already use; never *séance*, which is a *session* of a series |
| remaining dates / dates still to come | **dates restantes** / **dates à venir** |

### Booking pages (a host's extra pages)

A host has one **main page** at `/<username>` and may add extra **booking pages**, each at `/<username>/<page>` with its own theme and meeting types. An extra page is still a booking page, so it uses the same noun as the generic entry; the main page is told apart by its name, never by a different noun.

| English | fr |
|---|---|
| booking page (any public page guests book through, extra or main) | **page de réservation** (plural **pages de réservation**) |
| main page (the host's own page at `/<username>`, as opposed to their extra booking pages) | **page principale** (always with the qualifier; never the bare word for *home page*) |
| draft (a booking page not public yet because it lists no meeting type) | **brouillon** (same word as the poll draft) |
| address (the URL path of a page, `/<username>/<page>`) | **adresse** Jamais *URL* ni *chemin*; l'adresse e-mail et l'adresse d'un lieu sont d'autres notions avec leur propre traduction |

### Third-party UI labels: never guess

When a setup instruction tells the user to click something in another company's product, the
label must match what that product actually shows **in French**. Invent one and the user hunts
for a menu item that does not exist. Look it up on the vendor's own French-language page, and
note the surface: the web app and the mobile app often differ.

| Context | English | French |
|---|---|---|
| Apple (`account.apple.com`) | Sign-In and Security | **Connexion et sécurité** |
| Apple | App-Specific Passwords (menu label) | **Mots de passe pour applications** |
| Apple | app-specific password (running prose) | **mot de passe pour application** |
| Apple | Apple Account / Apple ID | **compte Apple** (*le mot de passe de votre compte Apple*, *E-mail du compte Apple*) |

> Verified against `support.apple.com/fr-fr/102654` in November 2026 (*Dans la section
> Connexion et sécurité, sélectionnez Mots de passe pour applications*). Older entries in
> `dashboard_calendar_providers.po` still say *spécifique(s) à l’application/aux applications*
> and *Apple ID* / *identifiant Apple*; they are drift to be aligned.
>
> ⚠️ Apple periodically renames these screens (and has renamed "Apple ID" to "Apple Account"). **Re-verify against
> `support.apple.com/fr-fr` before editing them**. Do not treat this table as a licence to
> stop checking.

### Sample and placeholder values

Illustrative values inside input placeholders follow one rule:

- **Localise prose-shaped samples**: `e.g. John Doe` → `p. ex. Jean Dupont`,
  `e.g. Jane Smith` → `p. ex. Jeanne Dupont`, `e.g. Lunch` → `p. ex. Déjeuner`.
- **Keep format-shaped samples verbatim**: URLs and hosts (`https://caldav.example.com`),
  API keys, and (**[SETTLED]**) the domain `example.com` in every e-mail sample. It is
  reserved by RFC 2606 for documentation; `exemple.com` and `exemple.fr` are real,
  registrable domains and must not be used. Localise only the **local part**:
  `john@example.com` → `jean.dupont@example.com`, `your.email@example.com` →
  `votre.email@example.com`.

**e.g.** → **`p. ex.`** **[SETTLED]**, never bare `ex.`, and **no comma after it**, even
where the English writes "e.g.,".

**Common UI labels:** Save→Enregistrer · Cancel→Annuler · Continue→Continuer · Back→Retour ·
Next→Suivant · Done→Terminé · Add→Ajouter · Close→Fermer · Skip→Passer · Got it→Compris ·
Delete→Supprimer · Edit→Modifier · Confirm→Confirmer · Copy→Copier · Today→Aujourd’hui ·
Enabled/Disabled→Activé/Désactivé · Required→Obligatoire · Pending→En attente ·
Analytics→Statistiques.

---

## 3. DO NOT TRANSLATE: keep verbatim

**Tymeslot**, Stripe, Stripe Checkout, Stripe Connect, reCAPTCHA, ALTCHA, Google,
Google Meet, GitHub, Outlook, Microsoft Teams, Zoom, CalDAV, Nextcloud, iCloud, Fastmail,
Zimbra, Radicale, mailbox.org, MiroTalk, Keycloak, Authentik, Lemonldap, JavaScript, OAuth,
OIDC, SSO, Oban, UTM, Cloudron.

**One exception: Google Calendar → Google Agenda** **[SETTLED]**. It is Google's own French
product name, and every French file uses it, including *l’API Google Agenda*. Outlook,
iCloud and the rest keep their English names.

Plan names stay verbatim **as labels**: **Free**, **Pro**, **Enterprise**, **Cloud Free**,
**Cloud Pro**, **Self-Hosted** (pricing cards, plan badges, comparison columns). In running
text, self-hosting is **auto-hébergement** (*en auto-hébergement*, *la version
auto-hébergée*), not *Self-Hosted*; the free plan in a sentence is *le forfait gratuit*.

Loanwords kept as-is: **webhook**, **slug**, **open source**, **cloud**, **SaaS**.

**Environment-variable and config names verbatim**, always: `REGISTRATION_ENABLED`,
`PASSWORD_AUTH_ENABLED`, `STRIPE_SECRET_KEY`, `RECAPTCHA_SITE_KEY`, `GITHUB_CLIENT_ID`,
`OAUTH_*`, and friends. Same for HTML data attributes quoted in marketing copy
(`data-theme`, `data-primary-color`, `data-locale`).

---

## 4. PLACEHOLDERS, MARKUP, TYPOGRAPHY

**Placeholders `%{name}` (the hard rule):**

- Reproduce **byte-for-byte**. Never translate, rename, add, or drop one.
- If the msgid has three placeholders, the msgstr must have exactly those three.
- You **may and should reorder** them to fit French syntax.
- A build gate checks this. A dropped or invented placeholder is a runtime crash.

> **`%{organizer}` is not a bare name.** In `booking.po` it already expands to a *translated*
> string (`"avec Jean Dupont"`), because `ConfirmationText.organizer_fragment/1` renders
> `dgettext("booking", "with %{name}")` before interpolating. So the French msgstr must **not**
> add its own *avec*, or the page reads "votre réunion **avec avec** Jean Dupont". The English
> msgids deliberately omit the preposition for this reason. (In `emails.po`, by contrast,
> `%{organizer}` *is* a bare name and the "avec" belongs in the msgstr. Check the call site.)

**`%{profession}` vs `%{profession_in_text}`** (SaaS `/for` pages). `%{profession}` is the
capitalised plural for titles, labels and card headings (`Coachs de carrière`); a msgstr that
must use it mid-phrase is built around it (`%{profession} : prise de rendez-vous`) rather than
leaving a capital in the middle of a sentence. `%{profession_in_text}` is the bare lowercase
plural, without article, for use inside a sentence (`coachs de carrière`, `professeurs de
Pilates`, proper nouns keep their capital). The French msgstr supplies the article:
`Tout ce dont les %{profession_in_text} ont besoin.`, `pour les %{profession_in_text}`.
Going through *les* keeps every preposition contraction (*des*, *aux*) out of the value.

**Markup / entities:** keep verbatim inside the msgstr. `<strong>…</strong>`, `&` (literal,
not `&amp;`), bullets `•`, checkmarks `✓`, arrows `→` and emoji are preserved. When French
grammar forces an agreement inside a tag, change the *text*, never the tag:
`<strong>supprimé …</strong>` → `<strong>supprimée …</strong>`.

**Typography (use these characters):**

- **Apostrophe `’` (U+2019), always.** Never the ASCII `'`. The whole French catalogue is
  normalised to `’`, and the gettext completeness test fails on an ASCII `'` between two
  letters in any French msgstr. `l’organisateur`, `n’est`, `d’origine`.
- Quotes: **guillemets `« … »`**, with a space inside each guillemet: `« %{title} »`.
  Never `"…"`.
- **A space before `? ! : ;`**: `Voulez-vous vraiment continuer ?`, `Réunion : %{title}`.
  This is applied in ~450 strings and is not optional. **[SETTLED]** The catalogues and the
  website use an **ordinary space (U+0020)** there, before `%` and inside `« »`, not a
  non-breaking or narrow no-break space. Follow that; do not mix in U+00A0 or U+202F.
- Ellipsis `…` or the source's own `...`: follow the msgid.
- **No em dashes.** Use commas, colons, parentheses or full stops for asides; do not mirror an
  English dash with `—`.
- Decimal comma: `0.5%` → `0,5 %`, with a space before the `%`.
- Currency symbol **after** the number: `29 $`, `12 €`, `99 $/an`.
- **Times in prose**: `8 h 15`, `19 h 30`, `14 h` (spaces around `h`, no `:`, no leading
  zero). Slot values fed to UI widgets (`"08:30"` in profession files) are data, not prose,
  and stay as they are.

---

## 5. PLURALS

French is `nplurals=2; plural=(n>1);`.

`msgstr[0]` = n is 0 or 1. `msgstr[1]` = everything else. **Note this differs from German**:
in French, **zero takes the singular form**.

Both forms must be filled. Placeholders present in a form must appear in that form.

```po
msgid "hour"
msgid_plural "hours"
msgstr[0] "heure"
msgstr[1] "heures"
```

Invariant nouns keep the same string in both forms (`mois` → `mois`). Do not invent a
spurious "(s)".

---

## 6. TONE BY REGISTER

- **Marketing**: warm, direct, confident. Not stiff corporate French. Rephrase idioms rather
  than calquing them; a headline must land as a headline, not as a translated headline.
  Keep *vous*, but let the sentences breathe.
- **Dashboard / admin UI**: terse, functional. Buttons are infinitives (`Enregistrer`,
  `Reporter`) or nouns. Toggle states are adjectives (`Activé` / `Désactivé`). System feedback
  is clean declarative: `Le paramètre n’a pas pu être mis à jour.` No filler, no exclamation
  marks except on genuine success.
- **Transactional email**: polite, clear, human. Greeting `Bonjour %{name},`. Apologies
  courteous: `Je vous présente mes excuses pour ce désagrément.` Guest mail also carries the *tu*
  text (§1).
- **Booking flow (public)**: friendly, encouraging. Prompts guide the invitee:
  `Veuillez sélectionner une date pour voir les créneaux disponibles` (with its *tu* text, §1).
  Success is upbeat:
  `Réservation confirmée !`

---

## 7. OPEN QUESTIONS

Not settled: flagged rather than decided unilaterally, because each needs a product call.

- **`Indisponible` is doing double duty** for both `Unavailable` and the toggle state `Off`.
  Two English strings, one French word.

---

## 8. ONE-LINE SUMMARY

Formal **vous**, with a second **tu** text in the guest catalogues only (`<<vous|tu>>`, §1). **réunion** (meeting) vs **rendez-vous** (appointment) · **réservation** ·
**créneau** · **organisateur** (host *and* organiser) · **participant** · **invité** ·
**tableau de bord** · **forfait** (plan) vs **palier** (tier) · **marge** (buffer) ·
**reporter** (reschedule) · **traceur** (tracker) · **invalide** · **prise de rendez-vous**
in titles and taglines, **planification** in the product · **intégration sur votre site** /
**widget** (embed) · **frais de plateforme** · **acompte** · **Google Agenda**. Keep **Tymeslot / brand
names / plan names / env vars / `example.com` / `%{…}`** verbatim. Typographic apostrophe
**`’`** always, **« … »**, ordinary space before **`? ! : ;`** and `%`, currency after the
number, times as `8 h 15`, no em dashes. Never drop
or invent a placeholder, and never add "avec" to `%{organizer}` in `booking.po`.
