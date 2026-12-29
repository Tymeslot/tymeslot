# Dutch (nl) glossary

Scope: guest-facing text only, that is the public booking pages and the email guests receive. The domains are exactly those listed in `TymeslotWeb.Gettext.Audience.guest_domains/0`; the other catalogues stay empty, because the host dashboard and host email are not offered in Dutch. Write standard Dutch that reads naturally in both the Netherlands and Flanders; avoid regionalisms either way (*gelieve*, *ge/gij*, *effe*).

## Register and voice

- **Informal is the usual form: *je/jij/jouw*, never *u/uw* in a msgstr's usual text.** The one place for *u/uw* is the second text of a marker, `<<je|u>>`, see *Second form for guests* below. Unstressed *je* for both subject and possessive (*je afspraak*, *je plek*); *jij/jouw* only for emphasis or contrast. Lowercase mid-sentence, always.
- Warm and plain, as a Dutch service writes to a customer: short sentences, no officialese, no exclamation marks the source does not have.
- Inversion with *je*: *Kun je…*, *Wil je…* (not *Kan je*); the imperative drops the *je*: *Kies een tijd*, *Controleer je inbox*.
- **The guest** is addressed directly as *je*. **The host** is referred to by name (`%{name}`, `%{organizer}`, `%{host}`) or as *de organisator*, in the third person. The host's gender is unknown: do not write *hij/zij*, and never render singular English *they* as *zij*. Repeat the name or restructure (*terwijl %{organizer} een besluit neemt*).
- Emails written in the host's voice (*I've blocked the time on my calendar*) stay first person: *ik* to *je*.
- *We* is the service (Tymeslot sending email, holding a time): *we*, not *wij* unless stressed.
- Salutation and sign-off: *Hoi %{name},* and *Groeten,*. Not *Beste* (cooler), never *Geachte* or *Met vriendelijke groet*. In the second form *Hoi* becomes *Hallo*; *Groeten,* serves both.

### Second form for guests

A host can choose to have guests addressed as *u*. Both forms sit in one msgstr, in a marker around the words that differ, always in the order usual, second: `<<je|u>>`. A guest whose host chose *u* reads the second text, everyone else the first. Write the *je* text first, by the rules above; the second text only changes the form of address.

**Marker rules**

- Whole words, the smallest run that differs; neighbouring words that both change share one marker (`<<kun je|kunt u>>`), and an email address counts as one word (`<<jouw.naam@example.com|uw.naam@example.com>>`). At most two markers in a sentence: beyond that, widen one to cover the words in between.
- Exactly one `|`, no nesting; the same placeholders, tags and spacing on both sides. A plural is marked in every `msgstr[n]` or in none; a form that addresses nobody then gets `<<x|x>>` around any word.
- An entry whose English has *you*, *your* or *please*, but whose Dutch reads the same in both forms, gets the translator comment `# one form` above its `#:` lines instead of a marker. A text only the host reads (*Je gasten zijn op de hoogte gebracht…*) keeps *je* and gets `# host only`. `errors` and `errors_input` are read by guests and hosts alike and are always marked.

**Wording of the second text**

- *u* (subject and object, stressed and unstressed) and *uw* are lowercase inside a sentence. *jezelf* becomes *uzelf*, *je eigen* becomes *uw eigen*.
- One verb form throughout, that of *je* in normal word order: *u hebt*, *u bent*, *u kunt*, *u wilt*, *u zult*; never *u heeft*, *u is*, *u kan*, *u wil*, *u zal*. In that order the verb does not change, so only the pronoun is marked (`<<Je|U>> hebt`).
- After inversion the verb gets its *-t* back and belongs in the marker: *heb je / hebt u*, *kun je / kunt u*, *wil je / wilt u*, *ben je / bent u*, *krijg je / krijgt u*, *vind je / vindt u*, *zie je / ziet u*. *Moet je*, *weet je* and *zou je* already look the same: `Moet <<je|u>>`.
- The bare imperative serves both forms: *Kies een tijd*, *Probeer het opnieuw*. Never *Kiest u* or *Kiest u alstublieft*. It needs a marker only through its *je*: `Controleer <<je|uw>> inbox`.
- With a reflexive verb use *zich* (*u kunt zich afmelden*), which avoids *u … u*; after an imperative it is *u* (*Meld u af*). No guest string has one yet.
- Generic *je* (one, people) never becomes *u*: reword the second text without a pronoun. No guest string has one yet.
- *Hoi* clashes with *u*, so greetings read `<<Hoi|Hallo>>`; not *Beste* or *Geachte*. *Bedankt*, *Groeten,* and *Excuses voor het ongemak* stay as they are, as do all terms, punctuation and length. Never add *alstublieft* or *gelieve*.

| English | msgstr | Point |
|---|---|---|
| You can add up to %{count} guests. | `<<Je\|U>> kunt maximaal %{count} gasten toevoegen.` | Normal order: pronoun only. |
| Can you still make it? | `<<Kun je\|Kunt u>> er nog bij zijn?` | Inversion: verb in the marker. |
| Check your inbox | `Controleer <<je\|uw>> inbox` | Imperative unchanged. |
| Need to reschedule? Check your confirmation email. | `Moet <<je\|u>> de afspraak verplaatsen? Kijk in <<je\|uw>> bevestigingsmail.` | *Moet* has its *-t* already. |
| You don't need to add your own email as a guest. | `<<Je hoeft je\|U hoeft uw>> eigen e-mailadres niet als gast toe te voegen.` | Neighbouring words share a marker. |
| Including you | `Inclusief <<jezelf\|uzelf>>` | *jezelf*. |
| A little about you | `Iets over <<jou\|u>>` | Stressed *jou* is *u* too. |
| You can try again while your place is held. | `<<Je\|U>> kunt het opnieuw proberen zolang <<je plek voor je\|uw plek voor u>> gereserveerd blijft.` | Second marker widened, so the sentence keeps to two. |
| Hi %{name} - your spot has moved to %{to}. | `<<Hoi\|Hallo>> %{name}, <<je\|uw>> plek is verplaatst naar %{to}.` | Greeting. |
| ADD IT TO YOUR CALENDAR: | `ZET DE AFSPRAAK IN <<JE\|UW>> AGENDA:` | Capitals follow the line. |
| Please select a time | `Kies een tijd` with `# one form` | Nothing differs. |

## Names kept as written

Tymeslot, Google, Google Meet, Zoom, Microsoft Teams, Outlook, MiroTalk, Stripe, Stripe Checkout, ALTCHA, reCAPTCHA, Privacy Badger, uBlock Origin. A brand never takes a Dutch article in a way that changes its form (*via Stripe*, *in Zoom*). Calendar apps take their Dutch product names: *Google Agenda*, *Apple Agenda*, *Outlook*. *Stripe dashboard* becomes *Stripe-dashboard* (hyphenated compound with a name).

## Placeholders

- Reproduce every `%{…}` byte for byte; reorder freely for Dutch word order (verb second in main clauses, verb last in subordinate ones): `Schedule with %{name}` → `Plan een afspraak met %{name}`; `…the meeting %{organizer} invited you to…` → `…de afspraak waarvoor %{organizer} je heeft uitgenodigd…`.
- Names never inflect. For a possessive write *van %{name}*, never `%{name}'s` or `%{name}s` (the Dutch genitive spelling depends on how the name ends).
- Date and weekday values are lowercase (*maandag 5 april*), so do not open a sentence with `%{date}`, `%{weekday}` or `%{on_date}`; put a word before it (*Op %{on_date}…*, *Tot %{weekday} %{date}*).
- `%{amount}` arrives fully formatted (*€ 45,00*): never add a currency symbol or *euro* around it.
- `%{time_until}` holds a bare duration (*30 minuten*, *1 uur*) in some strings and an already-prefixed phrase (*over 30 minuten*, *binnenkort*) in others; check the call site before adding *over*. The `emails` msgid `in %{label}` is *over %{label}* (future time is *over*, not *in*).

## Dates, times and money (as implemented in code)

- 24-hour clock with a colon: *14:30*, never *2:30 pm* or *14.30 uur*. `%{date} at %{time}` → `%{date} om %{time}`; `at %{time}` → `om %{time}`.
- Dates: *5 april 2026*, *maandag 5 april 2026*. Month and weekday names lowercase, including the standalone weekday msgids in `datetime` (*Monday* → *maandag*): the code drops them into labels and sentences (*de eerste op maandag 5 april*); no comma between weekday and date, so `%{weekday}, %{date}` → `%{weekday} %{date}`. No ordinal (*1 mei*, not *1e mei*).
- Abbreviated dates (email subjects, `Date: %{date}`) render as *25 nov.* with its own full stop: do not end a sentence directly after such a placeholder with a second full stop. Restructure so the placeholder is not last; leaving the stop off fails for *mei*, which has no abbreviation stop (*5 mei*).
- Prepositions with date placeholders: `on %{on_date}` → *op*, `until %{until_date}` / `until %{date}` (a last day that is included: an all-day range, a series end) → *tot en met*, since *tot 5 april* reads as excluding 5 april; *tot* only before a clock time (`until %{time}`, `until %{datetime}`). `by %{by_deadline}` → *uiterlijk %{by_deadline}* (avoids the *voor/vóór* ambiguity), `from %{from_date}` → *vanaf*.
- Money: *€ 45,00*, *€ 45* for whole amounts (never *€ 45,-*), *1.234,56*. Amounts are formatted by code; just place the placeholder.
- *min* for minutes in compact labels (`%{minutes} min`); *minuten*, *uur* (plural also *uur* after a number: *2 uur*) in running text.

## Core terms

| English | Dutch | Note |
|---|---|---|
| booking (the reservation, the transaction) | boeking | Where the source means the reservation as a record: *boeking bevestigd*, *boekingsaanvraag*, *boekingspagina*, payment and approval flows. |
| meeting, appointment | afspraak | The meeting itself as an event in time: *je afspraak met %{name}*, *Afspraak annuleren*. Default when unsure. Not *meeting*. |
| video meeting, call (when joining) | videogesprek, gesprek | *Deelnemen aan het gesprek*; *Join Meeting* → *Deelnemen*. |
| group session | groepssessie | *sessie* for one date of a series or group event: *Sessie %{position} van %{count}*. |
| registration (group sessions) | inschrijving, inschrijven | *Inschrijving gesloten*, *Inschrijven kan tot %{datetime}*. |
| dates (a list of dates; the dates of a package) | datum, datums | Not *data*. One meeting of a package with its day and time is a *datum*, as a course provider lists its *datums*: *Datum %{position} van %{count}*, *Deze datum is geannuleerd*; *remaining dates* → *resterende datums*. Keep *sessie* for a series. |
| package (fixed dates sold together at one price) | pakket | *Je pakket van %{count} datums is geboekt*, *Nieuwe pakketboeking*, *als één pakket boeken*. The everyday word of studios and course providers for several dates at one price; *arrangement* suggests a hotel stay, *cursus* does not fit every group event, and *reeks* is already the series. Where *pakket* could read as a parcel, avoid *vrijgegeven*: *Your package is no longer reserved* → *Je pakket is niet meer gereserveerd*. |
| event (group, multi-date) | bijeenkomst | Not *event* or *evenement*. |
| host, organiser | organisator | Prefer the name. Never *host*, *gastheer/gastvrouw*. Fallbacks for a missing name: *The host* → *de organisator* (lowercase where it lands mid-sentence), *your host* → *je organisator*. |
| guest (someone added to a booking) | gast | *Gasten toevoegen*. |
| attendee, participant | deelnemer | |
| booker (`%{booker}`) | (name) | Referred to by name only; without a name, in host-facing text, *de deelnemer*. |
| meeting type | soort afspraak | *Kies een soort afspraak*; plural *soorten afspraken*. |
| time slot, time | tijd, tijdstip | *Kies een tijd*. *tijdslot* only where the slot as a reserved unit matters and *tijd* would be unclear. |
| available / unavailable | beschikbaar / niet beschikbaar | *Beschikbare tijden*; *vrij* in *nog 3 plekken vrij*. |
| fully booked | volgeboekt | |
| book | boeken, plannen | *Plan een afspraak* (call to action, as in `embed.js`), *Opnieuw boeken*, *Een andere tijd boeken*. |
| schedule (a meeting) | plannen, inplannen | *%{name} heeft een afspraak met je ingepland.* |
| confirm / confirmation | bevestigen / bevestiging | *bevestigingsmail* for confirmation email. |
| reschedule, move | verplaatsen | *Afspraak verplaatsen*, status label *Verplaatst*. Not *verzetten* (a bare label *Verzet* reads as "resistance"). |
| cancel | annuleren | *Afspraak annuleren*, *geannuleerd*. Also the dialog button *Annuleren*. |
| decline (guest: can't attend) | afzeggen | *Je hebt afgezegd*; *Can't make it* → *Ik kan niet*, also where a page quotes that button; *Decline instead* / *Accept instead* → *Toch afzeggen* / *Toch accepteren*. |
| decline (host: rejects a request) | afwijzen | *%{organizer} heeft je aanvraag afgewezen*. |
| accept (host) / approve | accepteren / goedkeuren | *Needs approval* as a status label → *Wacht op goedkeuring*. |
| request (booking that needs approval) | aanvraag | *Afspraak aanvragen*, *verplaatsingsaanvraag*; *withdraw* → *intrekken*; *lapses*, *expired* → *vervalt*, *vervallen*. |
| request from the host (asking the guest to pick a new time) | verzoek | *Verzoek om te verplaatsen*; it also *vervalt*. |
| expired (a link, a session, an unconfirmed booking, a checkout) | verlopen | *Deze uitnodigingslink is verlopen*. A request (*aanvraag*, *verzoek*) is *vervallen*, never *verlopen*. |
| completed (meeting) | afgerond | |
| series, recurring bookings | reeks, terugkerende afspraken | *Every week* → *Elke week*; *Every %{count} weeks* → *Om de %{count} weken*; *on Monday* → *op maandag*; *on the first Monday* → *op de eerste maandag*; *every occurrence* → *de hele reeks*; *this and following* → *deze en alle volgende keren*. Status labels *Upcoming* / *Past* → *Gepland* / *Voorbij*. |
| poll | peiling | *de peiling*, as WhatsApp and Teams call it in Dutch: *Deze peiling is gesloten*. Not *poll* or *Datumprikker* (a brand). |
| vote / voting link | stemmen / stemlink | *If need be* → *Als het moet*; responses → *antwoorden*; *Voting closes* → *Stemmen kan tot*. |
| seat, spot, place (group events) | plek | *je plek*, *Nog %{count} plek vrij* / *Nog %{count} plekken vrij*. |
| waiting list | wachtlijst | |
| payment / pay | betaling / betalen | *Afrekenen* for checkout as an action. |
| refund | terugbetaling, terugbetalen | *Je krijgt het volledige bedrag terug.* *Refund issued* / *outstanding* → *Terugbetaling uitgevoerd* / *nog open*. |
| deposit | aanbetaling | |
| receipt / reference | betaalbewijs / kenmerk | *Reference: %{ref}* → *Kenmerk: %{ref}*. |
| reminder | herinnering | |
| calendar (the person's schedule, calendar app) | agenda | *Toevoegen aan agenda*. *kalender* only for the month grid on the booking page. A calendar entry is an *agenda-item*; an ordinary calendar event is an *afspraak*. |
| calendar invitation, calendar file | agenda-uitnodiging, agendabestand | |
| tentative hold | voorlopige reservering | *Voorlopige reservering aan agenda toevoegen*. |
| hold (a time reserved pending payment, verification or approval) | gereserveerd houden | *De tijd blijft tot dan voor je gereserveerd.* Released → *vrijgegeven*. Not *vasthouden*. |
| video link / link | videolink / link | |
| note (from the host) / message | opmerking / bericht | *Opmerking van de organisator*, *Bericht van %{name}*, *Bericht van de deelnemer*. |
| integration / provider | koppeling / aanbieder | *agendakoppeling*, *doelagenda*. |
| time zone | tijdzone | *Tijden in %{timezone}*. |
| booking page | boekingspagina | As in `embed.js`. |
| verify / verification code | bevestigen / verificatiecode | *Bevestig je e-mailadres*. For the check against bots, see *security verification* below. |
| security verification, security check | beveiligingscontrole | One term for both *verification* and *check*, whichever bot check the site uses (ALTCHA, reCAPTCHA or another): *De beveiligingscontrole is mislukt. Probeer het opnieuw.* Keep it as neutral as the source; do not add *bot*, *robot* or a brand name. Not *beveiligingsverificatie*. |
| verifying, verified, verification (inside the bot-check widget) | controleren, gecontroleerd, controle | Inside the widget, where *Ik ben geen robot* already gives the context, the bare short form: *Controleren...*, *Gecontroleerd*, *Controle mislukt*, *Controle verlopen*, *Controle vereist!* Not *verifiëren*, *geverifieerd*. |
| bot check / bot protection | botcontrole / bescherming tegen bots | Not used in any guest-facing catalogue yet; use these if a source string names bots explicitly. |
| site owner | beheerder van deze site | Whoever runs the Tymeslot instance or the website the page sits on: *Laat het de beheerder van deze site weten.* Not *eigenaar* (reads as the organiser whose page it is), never *organisator*. |
| email, email address | e-mail, e-mailadres | Hyphenated. *mail* is fine in compounds (*bevestigingsmail*). |
| in person / phone call | op locatie / telefoongesprek | |
| Privacy Policy / Terms of Service | privacybeleid / servicevoorwaarden | Mind the articles: *het privacybeleid*, *de servicevoorwaarden*. |

## UI conventions

- **Buttons and menu actions: infinitive, object first.** *Bevestigen*, *Annuleren*, *Doorgaan*, *Opnieuw proberen*, *Afspraak annuleren*, *Boeking bevestigen*, *Opnieuw versturen*. *Volgende*, *Terug*, *Sluiten*, *Klaar* for navigation.
- **Imperative** for headings, instructions and inviting calls to action: *Kies een datum*, *Vul je gegevens in*, *Plan een afspraak*, *Kies een nieuwe tijd*.
- First-person buttons stay first person: *Ja, ik ben erbij*, *Mijn plek houden*, *Ja, mijn plek opgeven*.
- **Sentence case everywhere**, including headings and email subjects that are Title Case in English: *Kies een datum en tijd*, *Afspraak bevestigd*. All-caps section labels in plain-text emails stay all caps: *AFSPRAAKGEGEVENS:*, *HERINNERING:*.
- Write *en* for `&` in headings and prose.
- Quotes: straight double quotes `"…"`, as in the msgid; nested quotes single. Not `„…"`.
- Ellipsis: keep whichever form the msgid uses (`...` or `…`), with no space before it: *Laden...*, *Versturen…*.
- Separators in subjects (`Appointment Confirmed - %{date} with %{name}`): keep the msgid's separator or use a colon (*Afspraak bevestigd: %{date} met %{name}*). In body copy, a spaced hyphen used as a dash (`Hi %{guest} - …`) becomes a comma or a full stop.
- Compounds are written as one word or with a hyphen, never with a space: *boekingspagina*, *tijdzone*, *e-mailadres*, *Stripe-dashboard*.
- Plurals (`nplurals=2`): `msgstr[0]` for 1, `msgstr[1]` for everything else including 0 (*0 plekken*).

## Avoid

- *u*, *uw* outside the second text of a marker; in either form *Geachte*, *Met vriendelijke groet*, *gelieve*, *Hartelijk dank* (use *Bedankt*).
- Anglicisms: *meeting* (as the general noun), *cancellen*, *reschedulen*, *host*, *slot* on its own, *event*, *checken*, *updaten* (use *bijwerken*), *email* without the hyphen.
- *kalender* for the guest's own calendar; *gastheer/gastvrouw* for the host.
- Calques: *succesvol geannuleerd* (drop *succesvol*: *Je afspraak is geannuleerd*), *in 30 minuten* for future time (*over 30 minuten*), *Ben je zeker?* (*Weet je het zeker?*), *in een moment* (*zo meteen*, *Probeer het zo opnieuw*).
- Possessive `%{name}'s`, singular *zij* for the host, a capitalised *Je* mid-sentence.
- *14.30 uur*, *2:30 PM*, *april 5*, *Maandag* mid-sentence, a comma after the weekday, *€ 45,-*.
