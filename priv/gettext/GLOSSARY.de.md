# Tymeslot: German (de) Translation Style Guide & Termbase

Authoritative. Mined from the ~1,700 already-translated German msgstrs, with four
ambiguities resolved by the project owner (marked **[DECIDED]**). Follow this exactly.
Where this guide contradicts an existing msgstr in the repo, **this guide wins**: the
existing string is drift and is being corrected.

---

## 1. REGISTER

**Formal "Sie" / "Ihr" is the rule.** It is the only form in the dashboard, admin, account mail and marketing, and the first form of every string a guest can read. Never write "du" there.

**Strings a guest can read also carry "du", as a second form.** A host can choose to address their guests informally, so each of these strings holds both forms (next section). They live in the guest domains (`booking*`, `common`, `datetime`, `emails`, `emails_booking*`, `emails_polls`, `embed`, `errors`, `errors_input`) and in `saas_booking`. Some strings in them go to the host, such as the organiser's copy of a mail: mark those the same way, the app picks the form. A string in any other domain never has a second form.

### Second form for guests

Both forms sit in one msgstr, in a marker around the words that differ: `<<formal|informal>>`, always in that order.

**The marker**

- Mark whole words, never part of a word, and the smallest run that differs: `Bitte <<wählen Sie|wähle>> ein Datum`, not `Bitte wähl<<en Sie|e>> ein Datum`. Neighbouring words that both change share one marker: `<<Sie müssen Ihre|Du musst deine>> eigene E-Mail-Adresse`.
- At most two markers in a sentence. When a sentence needs more, or its word order changes, put the whole sentence in one marker. The limit counts per sentence, so a text of several sentences may hold more than two in all.
- No nesting, and exactly one `|` in each marker. Every plural form carries its own markers.
- Both texts hold the same `%{placeholders}` and the same HTML tags.

**What needs a marker or a comment**

- No `Sie`, `Ihnen` or `Ihr…` stays outside a marker. Where such a word means *they* or *she* at the start of a sentence, write `<<Sie|Sie>>`.
- An entry without a marker whose English contains *you*, *your*, *yours*, *yourself* or *please* needs `# one form` too, on its own line above the msgid. Typical cases are infinitives and impersonal wording: `Bitte warten…`, `Terminpaket verwalten`, `Jetzt abstimmen`, `Meinung geändert?`.
- Text only the host reads, in a guest catalogue, is marked like the rest; the host always gets the first form. Left unmarked, it needs the comment `# host only`.
- An entry never has both a marker and a comment.
- Look for more than the pronouns: `sich` that refers to the reader becomes `dich` or `dir`.

**Wording**

- `du`, `dich`, `dir` and `dein` are lowercase inside a sentence, also in mail. They take a capital only at the start of a sentence, a heading or a label, and after a colon that a full sentence follows (`Gruppentermin: <<Sie haben|Du hast>> …`).
- After a salutation the sentence goes on in lowercase (section 6), so a guest mail's opening line is `<<Ihr|dein>> Platz wurde auf %{to} verschoben.`, although it stands in its own msgid. Check in the template whether the string follows `Hallo %{name},`.
- Imperatives take the ending *-e* and no pronoun: *wähle*, *prüfe*, *klicke*, *versuche*, *lade … neu*, *buche*, *speichere*, *wende dich an*. Verbs that change their stem have none: *gib … ein*, *sieh … nach*, *hilf*, *tritt … bei*. *Lassen Sie uns* is *Lass uns*.
- Same terms, tone, punctuation and length as the formal text. Nothing chummier: no *Schau mal*, no *Klick einfach*, no added exclamation marks.
- `Sie eingeschlossen` is `dich eingeschlossen`, in the accusative.
- The sample address `ihr.name@beispiel.de` is `dein.name@beispiel.de`.

**Worked examples**

| Case | msgstr |
|---|---|
| Imperative | `Bitte <<versuchen Sie\|versuche>> es erneut.` |
| Separable verb | `Bitte <<geben Sie Ihren\|gib deinen>> Namen ein.` |
| Reflexive verb | `Bitte <<wenden Sie sich\|wende dich>> an den Gastgeber.` |
| Possessive, start and middle of a sentence | `<<Ihre\|Deine>> Buchung ist bestätigt` · `%{name}, <<Ihre\|deine>> Anfrage wurde gesendet.` |
| Pronoun and verb apart, two markers | `Wenn <<Sie\|du>> sie nicht <<bestätigen\|bestätigst>>, wird sie automatisch freigegeben.` |
| More than two changes, whole sentence | `<<Falls Sie Fragen haben, melden Sie sich gerne jederzeit.\|Falls du Fragen hast, melde dich gerne jederzeit.>>` |
| *Sie* meaning the request, beside another marker | `wir haben <<Ihre\|deine>> Anfrage an %{organizer} weitergeleitet. <<Sie\|Sie>> ist noch nicht bestätigt.` |
| Lowercase *sie* (*it*, *them*) | outside the marker: `<<Bestätigen Sie\|Bestätige>> sie zuerst` |
| Capitals | `<<KÖNNEN SIE\|KANNST DU>> NOCH TEILNEHMEN?` |

---

## 2. GLOSSARY

Capitalisation matters. `E-Mail` is always hyphenated, capital E and M.

| English | German |
|---|---|
| meeting (the booked entity, **default**) | **Termin** |
| meeting (warm email prose, "our meeting") | **Treffen** |
| meeting (the live video session / room) | **Meeting** ("Meeting beitreten", "Meetingraum") |
| appointment | **Termin** |
| booking (noun) | **Buchung** |
| to book | **buchen** |
| to book / arrange (marketing register) | **vereinbaren** |
| **meeting type / event type** | **Termintyp** **[DECIDED]** (never Terminart, Besprechungstyp, Stundentyp or Sitzungstyp, even where the English says *lesson type* or *session type* for the product entity) |
| one-to-one meeting type (a type that is not a group type) | **Einzeltermintyp** |
| slot / time slot | **Zeitfenster** **[DECIDED]** (never Zeitblock) |
| **organiser / organizer** | **Organisator** **[DECIDED]** (never Veranstalter) |
| **host** (noun) | **Gastgeber**, a distinct role from Organisator; keep them distinct |
| hosted by | **veranstaltet von** |
| attendee | **Teilnehmer** |
| guest | **Gast** / **Gäste** |
| invitee | **Gast** where it means guest, else **eingeladene Person** |
| availability | **Verfügbarkeit** |
| available times | **Verfügbare Zeiten** |
| buffer | **Puffer** / **Pufferzeit** |
| calendar | **Kalender** |
| schedule (verb) | **vereinbaren** / **planen** |
| scheduling (noun) | **Terminplanung** |
| reschedule (verb) | **verschieben** |
| reschedule (noun) | **Terminverschiebung** |
| cancel a meeting/appointment | **absagen** |
| cancel an action / dialog button | **abbrechen** |
| cancelled (a meeting) | **abgesagt** |
| confirm / confirmation | **bestätigen** / **Bestätigung** |
| timezone | **Zeitzone** |
| duration | **Dauer** |
| recurring | **wiederkehrend** |
| **theme** (Quill/Rhythm booking theme) | **Design** **[DECIDED]** (never "Theme"; Quill/Rhythm stay verbatim) |
| event (generic calendar event) | **Ereignis** |
| event (a booked meeting) | **Termin** |
| workspace | **Arbeitsbereich** |
| dashboard | **Dashboard** (loanword) |
| settings | **Einstellungen** |
| profile | **Profil** |
| account | **Konto** |
| sign in / log in (verb) | **anmelden** |
| login / sign-in (noun) | **Anmeldung** |
| sign up (verb) | **registrieren** |
| signup / registration (noun) | **Registrierung** |
| password | **Passwort** |
| authentication | **Authentifizierung** |
| user | **Nutzer** (never Benutzer) |
| admin / administrator | **Administrator** (noun); **Admin-** in compounds |
| workflow | **Workflow** (loanword) |
| automation | **Automatisierung** |
| integration | **Integration** / **Integrationen** |
| webhook | **Webhook** (loanword) |
| embed / embedded | **einbetten** / **eingebettet**; noun **Einbettung** (*Website-Einbettung*, *Anleitung zur Einbettung*, *Einbettungs-Block*). Never *Embed* as a German word. |
| subscription | **Abonnement** |
| plan (pricing tier) | **Tarif** |
| billing | **Abrechnung** |
| invoice | **Rechnung** |
| upgrade | **Upgrade** (loanword) |
| trial | **Testphase** |
| payment | **Zahlung** |
| payment receipt | **Zahlungsbeleg** |
| refund | **Rückerstattung** / **erstatten** |
| card network (Visa, Mastercard: who holds a disputed payment's money) | **Kartennetzwerk** |
| video call | **Videoanruf** |
| video meeting | **Video-Meeting** |
| location | **Ort** |
| reminder | **Erinnerung** |

### Extended termbase

Settled while translating; reuse rather than re-coining.

| English | German |
|---|---|
| GDPR | **DSGVO** |
| DPA / Data Processing Agreement | **Auftragsverarbeitungsvertrag (AVV)** **[DECIDED]**, short form "AVV"; "SLA" stays verbatim |
| self-hosting (noun) / to self-host / self-hosted | **Self-Hosting** / **selbst hosten** / **selbst gehostet** |
| open source | **Open Source** (noun) · **Open-Source-** (compound) · **quelloffen** (adj) |
| closed-source | **closed-source** (loanword) |
| managed cloud | **Managed Cloud** |
| data residency | **Datenresidenz** · EU data residency → **EU-Datenstandort** |
| data ownership | **Datenhoheit** |
| identity provider | **Identity Provider** |
| multi-tenant / tenant boundary | **mandantenfähig** / **Mandantengrenze** |
| compliance | **Compliance** |
| priority support | **Priority-Support** |
| lock-in | **Lock-in** |
| flat pricing | **Pauschalpreis** / **pauschal** |
| per-seat / per-user | **pro Platz** / **pro Nutzer** |
| free tier vs free plan | **kostenlose Stufe** vs **kostenloser Tarif** (keep distinct where English does) |
| "Free" as a *price value* | **Kostenlos** (but tier names "Cloud Free", "Cloud Pro", "Self-Hosted" stay verbatim) |
| two-way sync | **beidseitige Synchronisierung** |
| conflict checking | **Konfliktprüfung** |
| double bookings | **Doppelbuchungen** |
| free/busy | In prose: **frei oder belegt** (*ob Sie frei oder belegt sind*, *freie und belegte Zeiten*). **Frei/Gebucht** (matches Outlook DE) only where it is a UI label. |
| Healthy (status badge) | **Fehlerfrei** (vs "Connection issues" → Verbindungsprobleme) |
| read-only | **schreibgeschützt** |
| "Upgrade <X> permissions" | **„<X>-Berechtigungen erweitern"** (the bare button "Upgrade" stays a loanword) |
| week number / Wk | **Kalenderwoche** / **KW** |
| gradient / solid colour / hue / preset | **Farbverlauf** / **Volltonfarbe** / **Farbton** / **Voreinstellung** |
| booking flow / booking page / booking link | **Buchungsablauf** / **Buchungsseite** / **Buchungslink** |
| interface language | **Oberflächensprache** (avoids the banned "Benutzer") |
| Custom (a user-defined value) | **Benutzerdefiniert**, the only sanctioned use of "Benutzer-", a different sense from *user* |
| in-person (location) | **Vor Ort** |
| unlisted | **Nicht gelistet** |
| minimum notice | **Mindestvorlaufzeit** |
| advance booking window | **Vorausbuchungszeitraum** |
| conversion (analytics) | **Conversion** (loanword) · est. → **(gesch.)** |
| visit / unique visitors / traffic | **Besuch** / **Eindeutige Besucher** / **Zugriffe** |
| occurrence (recurrence) | **Vorkommen** |
| declined (a guest) | **abgelehnt**, distinct from **abgesagt** (a cancelled meeting) |
| avatar | **Avatar** |
| booking theme (the compound) | **Buchungs-Design**: hyphenated, never *Buchungsdesign*, never *Buchungs-Theme* |
| "%{name} theme preview" | **%{name}-Design-Vorschau**: the variable leads and takes the hyphen |
| Reconnect (button, and the action generally) | **Erneut verbinden**; never *Neu verbinden*, *Neuverbindung*, or *Wiederverbindung*. The noun form is the nominalised infinitive: *das erneute Verbinden*. |
| Testing / Testing… (in-flight status) | **Wird getestet** / **Wird getestet…**; never *Test läuft*. Scoped variants keep the passive: *Verbindung wird getestet…* |
| Keep Meeting (button) | **Termin beibehalten**, never *Termin behalten* |
| Custom \<X\> (a user-defined value) | **Benutzerdefiniert** everywhere, including marketing: *benutzerdefinierte Fragen / Antworten / Farben / Hintergründe*. Never *individuell*, never *eigen* in this sense. |
| custom domain | **eigene Domain**: a *different* sense (a domain you already own, not a value you define), so it keeps **eigen**. |
| custom deployment (enterprise sales) | **individuelle Lösung**: the "bespoke" sense, also distinct from a user-defined value. |
| `+%{count} more` (overflow badge) | **+%{count} weitere** in **both** plural forms. The elided noun differs per surface (Ereignis n., Teilnehmer m., Termin m., Kalender m.), so no gendered singular is right everywhere; the invariant plural form is the convention. |
| platform fee | **Plattformgebühr** (*0,5 % Plattformgebühr*, *eine Plattformgebühr von 0,5 %*) |
| booking questions / custom questions (the product feature) | **benutzerdefinierte Buchungsfragen**, short **Buchungsfragen** |
| intake questions / intake | **Aufnahmefragen** / **Aufnahme**, only where the English says *intake* |
| glassmorphism | **Glasmorphismus** (*im Glasmorphismus-Stil*); *frosted glass* stays **Milchglas** |
| booking approval / approval (per meeting type) | **Buchungsfreigabe** / **Freigabe** (*Freigabe vor der Bestätigung*, *Freigabe nötig*, *mit Freigabe*); approve / decline → **annehmen** / **ablehnen**. Never *Genehmigung*, *Zusage* or *Bestätigung* for the host's approval; *Bestätigung* is the booking confirmation, the confirmation email, or confirming an email address or password. Next to an approval, a slot that is released **wird wieder frei**, never *wird freigegeben*, which reads as approved. |
| an unanswered request expires | **die Anfrage verfällt** / **Anfragen verfallen**. Never *wird freigegeben*, which reads as the opposite. |
| bookable times / bookable (the calendar layer guests can book) | **buchbare Zeiten** / **Buchbar** (label); never *verfügbar* (availability) or *frei* (the opposite of busy) |
| Layers (calendar rail heading) | **Ebenen** |
| open for booking (organiser opens extra time) | **für Buchungen öffnen** / **für %{name} geöffnet**; never *freigeben*, reserved for booking approval |
| just this once / every week (open-for-booking repeat) | **Nur dieses Mal** / **Jede Woche** |
| treat as busy / free (local setting on a read-only event) | **Behandeln als** + **Beschäftigt** / **Frei**; *als beschäftigt behandelt*, matching the calendar's *Als beschäftigt angezeigt* |
| block this time / Blocked / unblock | **Diese Zeit blockieren** / **Blockiert** / **Blockierung aufgehoben** |
| request (calendar pill) / Expired (expired-request pill) | **Anfrage** / **Verfallen** (per the expiry term above) |
| hatched (bookable layer) | **schraffiert** |
| tell guests (notify guests of a change to an event) | **Gäste benachrichtigen** (*Löschen und Gäste benachrichtigen*, *Die Gäste konnten nicht benachrichtigt werden.*, *Die Gäste werden benachrichtigt.*); never *informieren* or *Bescheid geben*. The held, cancellable update is **die Benachrichtigung** (*Diese Benachrichtigung steht nicht mehr zum Versand aus.*), not *das Update* |
| Tymeslot meeting (a booked meeting sent from the calendar) vs a calendar event | **Tymeslot-Termin** (*Als Tymeslot-Termin senden*, *um einen Tymeslot-Termin zu senden*), per *meeting* = **Termin**; a plain calendar event stays **Ereignis**. Never *Tymeslot-Meeting* (*Meeting* is the video session) or *Tymeslot-Ereignis* |
| Syncing (a calendar write the provider has not confirmed yet) | **Wird synchronisiert** (status pill); in a sentence *Wird mit Ihrem Kalender synchronisiert*, *sobald die Änderung mit Ihrem Kalender synchronisiert wurde*. Never *Synchronisierung läuft*, matching the passive of *Wird getestet* |
| Preview / Live Preview | **Vorschau** (compounds close up: *Buchungsvorschau*, *Vorschaumodus*; *Design-Vorschau* keeps the hyphen after *Design*) / **Live-Vorschau**, always hyphenated, never *Livevorschau* or *Live Vorschau*. *Live* stays only in this compound; see the *Live* (go live) row below |
| time off | **Abwesenheit** (*als Abwesenheit eintragen*); holidays inside it stay *Urlaub* |
| rescheduling terms (a host's own policy) | **Bedingungen zur Terminverschiebung**, per *reschedule* above; never *Umbuchung* |
| starter setup (the /for page section) | **Starter-Einrichtung** |
| `%{profession_in_text}` (profession name mid-sentence) | The nominative plural, which German also uses after *für* (accusative plural is identical): *Alles, was %{profession_in_text} brauchen.* / *für %{profession_in_text}*. German nouns keep their capital, so it equals `profession` except for leading adjectives (*virtuelle Assistenzen*). |
| link (the setup wizard's name for the username field, the host's `/<username>` address) | **Link** (*Ihr Link*, *Dieser Link ist bereits vergeben.*); the full URL stays **Buchungslink** |
| keep (your link: save it somewhere you will find it again) | **speichern** (*Oder für später speichern*, *Senden oder speichern Sie zuerst Ihren Link*, *Ihr Link ist gespeichert*); never *aufbewahren* or *behalten* |
| Live (wizard step name, stage badge) / go live / you're live | **Online** / **online gehen** / **Sie sind online**, matching *Sie geht online* on booking pages. *Live-Vorschau* (live preview) is a different sense and keeps *Live*. |
| free time(s) (open bookable times shown on the page) | **freie Zeit** / **freie Zeiten**; a counted *open slot* is **Zeitfenster** (*%{count} freie Zeitfenster in dieser Woche*). Not *freier Termin*: *Termin* is the booked meeting. |
| Apple Account (Apple's current name) | **Apple Account**, untranslated, as Apple's German UI writes it; strings that still say *Apple ID* keep **Apple-ID** |
| a message the host sends to someone they know (wizard share text, *Hi %{name}, you can pick a time with me here*) | **du** alone, with no marker: the only sanctioned exception to the formal rule of section 1 outside the second form for guests, because the host is writing in their own voice to a contact. The wizard's own UI around it stays **Sie**. |
| translation (noun; booking-page languages) | **Übersetzung** (plural **Übersetzungen**); *%{language} translations* → **Übersetzungen: %{language}**, *Your %{language} translations* → **Ihre Übersetzungen für %{language}**: `%{language}` is filled with the language's own name and can't be inflected or compounded |
| translate | **übersetzen**; *%{translated}/%{total} translated* → **%{translated}/%{total} übersetzt** |
| original language (the language the host writes their texts in) | **Originalsprache**; *in %{language}* → **in der Originalsprache (%{language})**; the original text is **das Original**, and the badge beside that language reads **Original** |
| translation language (a language the host translates into) | **Übersetzungssprache** (plural **Übersetzungssprachen**) |
| language switcher (the visitor-facing control on the booking page) | **Sprachauswahl** |
| Outdated (a translation whose original changed) | **Veraltet**; *%{count} outdated* → **%{count} veraltet** |
| Missing (a text not translated yet) | **Fehlt** as the status pill; attributive **fehlend** (*Nur fehlende oder veraltete*) |
| Translated (status) | **Übersetzt** |
| Review (the link to a language's review page) | **Prüfen** |

**Weekday abbreviations:** Mo · Di · Mi · Do · Fr · Sa · So

### Booking series

A **series** is several sessions of one meeting type that a booker books with a host in one go; each **session** is one meeting of that series. The terms below are the ones `emails_booking_series` uses; keep them in every series string.

| English | de |
|---|---|
| session (one meeting within a booking series) | **Termin** (`Termin %{position} von %{count}`, `Alle Termine verwalten`); never `Sitzung` |
| series (a booking series) | **Serie** (`Neue Serie`) |
| recurring bookings (the Pro feature, as named in plans, pricing and marketing) | **wiederkehrende Buchungen** (`Wiederkehrende Buchungen`, `Gruppen- und wiederkehrende Buchungen`). A recurring calendar event is a different thing: **wiederkehrendes Ereignis** |
| series booking (the meeting-type setting that turns the feature on) | **Serienbuchung** (`Bei aktivierter Serienbuchung …`) |

### Packages (fixed dates sold together)

A **package** is every fixed date of a group meeting type booked and paid for in one go. The booker picks no date, and the dates can only be cancelled together. It is not a series: never call it **Serie**.

| English | de |
|---|---|
| package | **Terminpaket** (`Ihr Terminpaket aus %{count} Terminen ist gebucht`, `Terminpaket verwalten`). The bare *Paket* reads as a parcel in an email subject or a button, and *Kurspaket* fits only courses. Always the full word, with **aus** before the number of dates |
| date (one meeting of a package) | **Termin**, the word for a course date (`Termin %{position} von %{count}`); the same word as a series session, never *Datum* or *Sitzung*. *Datum* stays the label of a calendar-day field |
| remaining dates / dates still to come | **verbleibende Termine** / **noch anstehende Termine** |
| cancel a package or its dates / cancel a booking or a place | **absagen** / **stornieren** |

### Booking pages (a host's extra pages)

A host has one **main page** at `/<username>` and may add extra **booking pages**, each at `/<username>/<page>` with its own theme and meeting types. An extra page is still a booking page, so it uses the same noun as the generic entry; the main page is told apart by its name, never by a different noun.

| English | de |
|---|---|
| booking page (any public page guests book through, extra or main) | **Buchungsseite** (plural **Buchungsseiten**) |
| main page (the host's own page at `/<username>`, as opposed to their extra booking pages) | **Hauptseite** (always with the qualifier; never the bare word for *home page*) |
| draft (a booking page not public yet because it lists no meeting type) | **Entwurf** (same word as the poll draft) |
| address (the URL path of a page, `/<username>/<page>`) | **Adresse** Nie *URL* oder *Pfad*; E-Mail-Adresse und die Adresse eines Ortes sind andere Dinge und haben eigene Übersetzungen |

### Bot protection (ALTCHA, reCAPTCHA)

An administrator turns **bot protection** on for the signup and booking forms and chooses which **bot check** runs: ALTCHA (a proof-of-work check served by Tymeslot itself) or Google reCAPTCHA. Visitors never see the words *bot* or *spam* when the check goes wrong; their error messages use a deliberately neutral **security check**. Keep the feature, the check and the visitor wording apart.

| English | de |
|---|---|
| bot check (the check itself, as an admin chooses it: *Bot check*, *the bot check chosen above*, *choose another bot check*, *the optional bot check is issued and verified by your own server*) | **Bot-Prüfung** **[DECIDED]** (*Besucher müssen die oben gewählte Bot-Prüfung bestehen*, *wählen Sie eine andere Bot-Prüfung*). Where the English says a server *issues and verifies* the check, German says **ausstellen und verifizieren** (*die optionale Bot-Prüfung wird von Ihrem eigenen Server ausgestellt und verifiziert*, *eine Proof-of-Work-Prüfung, die unsere eigenen Server ausstellen und verifizieren*); never *läuft auf … Servern*, because the proof of work runs in the visitor's browser. A bare *check* in the same sense is **Prüfung** (*Welche Prüfung …*, *keine reCAPTCHA-Prüfung*, *gar keine Prüfung*). Never *Bot-Check* or *Captcha*, and never *Bot-Schutz* for the check itself |
| bot protection (the feature and its toggles: *Bot protection*, *Bot protection on signup*, *Bot protection on booking forms turned on/off*) | **Bot-Schutz** **[DECIDED]** (*Bot-Schutz bei Buchungsformularen*, *Bot-Schutz bei der Registrierung aktiviert/deaktiviert*). The feature is switched on; the check is chosen and passed |
| security verification / security check (the neutral wording visitors see in errors: *Security verification failed. Please try again.*, *The security check could not be completed …*) | **Sicherheitsprüfung** **[DECIDED]** for both English words (*Die Sicherheitsprüfung ist fehlgeschlagen. Bitte versuchen Sie es erneut.*). Never *Sicherheitsüberprüfung*. Never name bots, spam or the provider here |
| the ALTCHA widget's own labels (*Verification required!*, *Verification expired …*, *Verifying…*, *Verified*) | **Prüfung** / **Wird geprüft…** / **Verifiziert** (*Prüfung erforderlich!*, *Die Prüfung ist abgelaufen.*, *Wird geprüft… bitte warten.*); never *Überprüfung*, never *Prüfung läuft*. *I'm not a robot* → **Ich bin kein Roboter** |
| spam (only where the English says *spam*: *protected against spam*, *spam check*, *spam folder*) | **Spam** **[DECIDED]** (*schützt die Buchungsformulare vor Spam*, *Spam-Prüfung*, *Spam-Ordner*, *landen im Spam*). Never a stand-in for the bot check: where the English says *bot check*, German says *Bot-Prüfung*, not *Spam-Prüfung*, and the reverse |
| proof of work / proof-of-work check | **Proof-of-Work** (loanword, hyphenated in compounds): *Proof-of-Work-Prüfung*, *Proof-of-Work-Aufgabe*, *Proof-of-Work-Spam-Prüfung* where the English says *proof-of-work spam check* |
| site owner (whoever runs the Tymeslot instance or the website the page is on: *Please let the site owner know.*) | **Betreiber der Website** **[DECIDED]** (*Bitte informieren Sie den Betreiber der Website.*). Never *Gastgeber* or *Organisator*, who host the meeting, and never *Inhaber* or *Eigentümer*. Related: *whoever runs this Tymeslot service* → *der Betreiber dieses Tymeslot-Dienstes*; *server operator* → *Serverbetreiber* |
| ALTCHA, reCAPTCHA | Verbatim, compounds hyphenated: *ALTCHA-Schwierigkeit*, *reCAPTCHA-Schlüssel*, *reCAPTCHA-v3-Score* |

### Third-party UI labels: never guess

When a setup instruction tells the user to click something in another company's product, the label
must match what that product actually shows in German. Invent one and the user hunts for a menu item
that does not exist. Look it up on the vendor's own German-language page, and note the surface: the
web app and the mobile app often differ.

| Context | English | German |
|---|---|---|
| Apple, **web** (`appleid.apple.com`, now `account.apple.com`) | Sign-In and Security | **Anmelden und Sicherheit** |
| Apple, **iOS/macOS Settings** | Sign-In and Security | **Anmeldung & Sicherheit** (*different wording, note the ampersand*) |
| Apple | App-Specific Passwords (menu label) | **App-spezifische Passwörter** |
| Apple | app-specific password (running prose) | **App-spezifisches Passwort** |
| Apple | *Generate* an app-specific password | **Erstellen** (Apple's own verb; not "generieren") |
| mailbox.org | Settings → Security | **Einstellungen → Sicherheit** |

Source for the Apple labels: `support.apple.com/de-de/102654`. Our string links to the web page, so
it uses **"Anmelden und Sicherheit"**. Apple has renamed "Apple ID" to "Apple Account" (untranslated
in German), and `appleid.apple.com` now redirects to `account.apple.com`; our source string still
says "Apple ID", so the German keeps **Apple-ID** until the English is updated.

### Sample and placeholder values

Illustrative values inside input placeholders follow one rule:

- **Localise prose-shaped samples**: `yourname` → `ihrname`, `your-username` → `ihr-nutzername`,
  `e.g. Jane Smith` → a German name.
- **Keep format-shaped samples verbatim**: e-mail addresses (`your.email@example.com`), URLs and
  hosts (`https://caldav.example.com`), API keys (`your-api-key-here`), and any `example.com`.
  These are formats, not words, and `.com` is universal.

**Common UI labels:** Save→Speichern · Continue→Fortfahren · Back→Zurück · Next→Weiter ·
Submit→Absenden · Done/Finish→Fertig · Add→Hinzufügen · Close→Schließen ·
Skip→Überspringen · Got it→Verstanden · Required fields→Pflichtfelder ·
Select→wählen/auswählen · Privacy Policy→Datenschutzerklärung ·
Terms of Service→Nutzungsbedingungen · Enabled/Disabled→Aktiviert/Deaktiviert ·
Analytics→Analyse.

---

## 3. DO NOT TRANSLATE: keep verbatim

**Tymeslot** (compounds hyphenate: "Tymeslot-Konto", "Tymeslot-Dashboard"), Stripe,
Stripe Checkout, Stripe Connect, reCAPTCHA, ALTCHA, Google, Google Calendar, Google Meet, GitHub,
Outlook, Microsoft Teams, Zoom, CalDAV, Nextcloud, iCloud, Fastmail, Zimbra, Radicale,
mailbox.org, MiroTalk, Keycloak, Authentik, Lemonldap, JavaScript, OAuth, OIDC, SSO,
Oban, UTM, Cloudron.

Loanwords kept as-is: Dashboard, Meeting (the live session), Webhook, Slug, Score,
Upgrade, Workflow.

**Environment-variable and config names verbatim**, always: `REGISTRATION_ENABLED`,
`PASSWORD_AUTH_ENABLED`, `STRIPE_SECRET_KEY`, `RECAPTCHA_SITE_KEY`, `GITHUB_CLIENT_ID`,
`OAUTH_*`, etc.

---

## 4. PLACEHOLDERS, MARKUP, TYPOGRAPHY

**Placeholders `%{name}` (the hard rule):**
- Reproduce **byte-for-byte**. Never translate, rename, add, or drop one.
- If the msgid has three placeholders, the msgstr must have exactly those three.
- You **may and should reorder** them to fit German syntax:
  - `"%{month} %{day}, %{year}"` → `"%{day}. %{month} %{year}"`
  - `"You're booking %{duration} with %{name}"` → `"Sie buchen einen Termin (%{duration}) mit %{name}"`
- German date idiom: a `.` follows the day number: `"%{day}. %{month} %{year}"`.
- A build gate checks this. A dropped or invented placeholder is a runtime crash.

**Markup / entities:** keep verbatim inside the msgstr.
- `"<strong>removed from your external calendar</strong>"` → `"<strong>aus Ihrem externen Kalender entfernt</strong>"`
- `&` stays literal (not `&amp;`). Bullets `•`, checkmarks `✓`, emoji are preserved.

**Typography (use these characters):**
- Ellipsis **`…`** (U+2026), never `...`. **No space before it**: `Wird geladen…`, `Auswählen…`, not `Wird geladen …`. This is the project convention across every domain; apply it even where German typographic tradition would allow a space.
- En dash **`–`** for ranges and subject-line separators
- **No em dashes.** Use commas, colons, parentheses or full stops for asides, even where the English has an em dash.
- German quotes **`„…“`**: low-9 opening `„` (U+201E), high-6 closing `“` (U+201C)
- Decimal comma: `"0.0 and 1.0"` → `"0,0 und 1,0"`
- Percentages take a space: `"0.5%"` → `"0,5 %"` (a no-break space where the figure stands alone, as in the fee tile on /features).
- Prices: euro amounts follow the figure, **`12,95 €`**, **`0 €`**. US prices keep the dollar sign first with a decimal comma, **`$45`**, **`$29,99`**, **`$29,99/Monat`**, including where the English writes *US$45*; never *45 $* or *45 US$*. Thousands take a full stop: **`$15.000`**.
- `z. B.` (with space) for "e.g."

---

## 5. PLURALS

German is `nplurals=2; plural=(n != 1);`.
`msgstr[0]` = singular (n == 1). `msgstr[1]` = everything else, **including 0**.
Both must be filled. Placeholders present in a form must appear in that form.

```
msgid "hour"
msgid_plural "hours"
msgstr[0] "Stunde"
msgstr[1] "Stunden"
```

---

## 6. TONE BY REGISTER

- **Marketing**: warm, direct, confident. Not stiff corporate German. Rephrase idioms
  rather than calquing them. `"stop the back-and-forth and start booking"` →
  `"Schluss mit dem ewigen Hin und Her, ab jetzt wird direkt gebucht."` Keep Sie, but let
  sentences breathe. Headlines should land as headlines, not as translated headlines.
- **Dashboard / admin UI**: terse, functional. Buttons are imperatives or nouns
  (Speichern, Befördern). Toggle states are adjectives (Aktiviert/Deaktiviert). System
  feedback is clean declarative: `"Einstellung konnte nicht aktualisiert werden."`
  No filler, no exclamation marks except genuine success.
- **Transactional email**: polite, clear, human. Greeting `"Hallo %{name},"`.
  **The salutation ends in a comma, so the body sentence that follows it starts in
  lowercase**: `"Hallo Luka,"` / `"das passiert den Besten."`, never `"Das passiert
  den Besten."`. English capitalises here and the msgid always will; German does not.
  This bites hardest where the greeting and the opening line are separate msgids (the
  templates built on `Emails.Shared.Greeting`), because the msgid then looks like a
  standalone sentence. Only words capitalised in their own right keep the capital:
  nouns, proper names, and the formal `Sie`/`Ihr`/`Ihre`. Where the greeting is part of
  the same msgid (`"Hallo %{name}, wir haben …"`), the same rule already applies.
  Sign-off `"Best,"` → `"Beste Grüße,"` (no comma after the valediction if it stands
  alone on its line before a name). Apologies courteous: `"Bitte entschuldigen Sie die
  Unannehmlichkeiten."`
- **Booking flow (public)**: friendly, encouraging. Prompts guide the invitee:
  `"Bitte wählen Sie ein Datum, um verfügbare Zeiten zu sehen"`. Success is upbeat:
  `"Termin bestätigt!"`

---

## 7. ONE-LINE SUMMARY

Formal **Sie**; guest strings add **du** as `<<Sie-form|du-form>>`. **Termin** (booked meeting) · **Buchung** · **Termintyp** ·
**Zeitfenster** · **Organisator** (organiser) vs **Gastgeber** (host) · **Teilnehmer** ·
**Gast** · **Nutzer** (not Benutzer). Keep **Tymeslot / brand names / env vars / `%{…}`**
verbatim. Use `„…“`, `–`, `…`, decimal comma; no em dashes. Never drop or invent a placeholder.
