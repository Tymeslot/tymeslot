# Tymeslot: European Portuguese (`pt_PT`) Translation Style Guide & Termbase

Authoritative for every `pt_PT` catalogue: Core's interface (dashboard, account emails, booking pages) and the SaaS `saas_*` domains (subscription, billing, the managed service's own emails). This guide is complete on its own; no other locale's guide or catalogue is needed to translate into `pt_PT`. Where this guide and a msgstr disagree, **this guide wins**.

`pt_PT` is the Portuguese of Portugal, written as software made for a reader in Portugal is written: *utilizador*, *ficheiro*, *telemóvel*, *A carregar…*. It is a language in its own right in Tymeslot, with its own catalogue; no other catalogue stands in for it.

---

## 1. REGISTER

**No "você" as a grammatical subject, and no "tu".** European Portuguese treats "você" as distant or even curt, and "tu" as too familiar for a product. Product copy addresses the reader by:

- the **infinitive or imperative in the third person**: *Introduza o seu e-mail*, *Confirme a marcação*, *Escolha uma data*;
- the **possessive with its article**: *o seu calendário*, *a sua conta* (the article is required in European Portuguese);
- an **impersonal construction**: *Não foi possível guardar as alterações.*

Never write *você*, *te*, *teu*, *tua*. Never write *tu* verb forms.

**Gender.** Tymeslot never knows the reader's gender. Rewrite around inflected adjectives and participles (*Bem-vindo* becomes *Boas-vindas*; *Convite para si*, not *Foi convidado*). Prefer gender-free nouns for people: *participante*, *cliente*, *pessoa*, *responsável*. After a preposition use **"si"**: *para si*, *consigo*.

**"si" only after a preposition.** *Enviados a si e ao participante*, never *tanto si como*.

**Possessives that could point to the wrong person.** In an email to the host about a guest's action, write *o lugar*, *a marcação*, not *o seu lugar*: *seu* would read as the host's own.

**Progressive.** Use **"a" + infinitive**: *A carregar…*, *A guardar…*, *Está a ligar*. Never the gerund (*carregando*, *guardando*).

**Pronoun placement.** Enclisis after the verb in affirmative main clauses (*Envia-se*, *Guarde-o*); proclisis after negation, "que", "já", "também" (*Não se ligou*, *que lhe enviámos*). First person plural past carries the accent: **enviámos**, **ligámos**, **criámos** (not *enviamos* in the past).

## 2. SPELLING

Post-1990 orthographic agreement (AO90), as official in Portugal. Use the forms Portugal's AO90 keeps: **facto**, **contacto**, **receção**, **objetivo**, **ativo**, **ação**, **atual**, **exato**, **afetar**, **eletrónico**, **económico**, **registo**, **projeto**, **direção**, **setor**, **caráter** / **carateres**. Never *fato*, *registro*, *econômico*, *contato*, *carácter*, *caracteres*.

Months and weekdays are lowercase inside a sentence. Sentence case for buttons and titles, as in the source.

## 3. GRAMMAR

- **No subject pronouns for things.** Drop *ele / ela* where the subject is a thing: *Pode estar incompleta*, not *Ele pode estar incompleto*. Agree the participle with the noun it stands for (*a ligação* → *revogada*).
- **"precisar de" / "ter de" + infinitive**, never a bare *precisa terminar*. Prefer *tem de* for a rule.
- **Contractions:** *numa*, *num*, *dum* are fine; never *em uma*.
- **Adverb after the verb:** *usa sempre*, not *sempre usa*.
- **Prepositions:** *comparecer a*, *ligação à internet*, *ligação ao %{provider}*.
- **Participles:** *aceites*, *entregue*, *pago*, not *aceitas*.
- **Greeting:** *Olá, %{name},* with a comma before the name.

## 4. TERMBASE

The "Never" column lists forms that must not appear in `pt_PT`, most of them Brazilian.

| English | `pt-PT` | Never |
|---|---|---|
| user | **utilizador** | usuário |
| file | **ficheiro** | arquivo |
| save | **guardar** | salvar |
| delete (button) | **Eliminar** (prose: apagar) | Excluir |
| password | **palavra-passe** | senha |
| screen | **ecrã** | tela |
| team | **equipa** | equipe |
| mobile phone | **telemóvel** | celular |
| expire | **expirar** (a link, session, invitation, meeting or booking); a request lapsing unanswered (booking, series or reschedule request): **caducar** | |
| link | **ligação** (the word "link" only in code-like context) | link in running text |
| email (address) | **e-mail** / **endereço de e-mail** | email |
| settings | **definições** | configurações |
| tab | **separador** | aba |
| click | **clicar** (*carregar* only for a physical key or button) | |
| register / sign up | **registar** | cadastrar, registrar |
| sign in / log in | **iniciar sessão** | entrar, fazer login |
| sign out | **terminar sessão** | sair, fazer logout |
| management | **gestão** | gerenciamento |
| manage | **gerir** | gerenciar |
| booking (an appointment) | **marcação** (plural **marcações**) | agendamento |
| to book / schedule | **marcar** | agendar |
| appointment / meeting | **reunião** | compromisso |
| meeting type | **tipo de reunião** | tipo de evento |
| availability | **disponibilidade** | |
| time zone | **fuso horário** | |
| calendar | **calendário** | |
| two-factor authentication | **autenticação de dois fatores** | verificação em duas etapas |
| template | **modelo** | |
| dashboard | **painel** | |
| notification | **notificação** | |
| invoice | **fatura** | |
| payment | **pagamento** | |
| refund | **reembolso** | |
| attendee / guest | **participante** / **convidado** (gender-free first) | |
| host | **anfitrião** (**organizador** only if the msgid says organiser) | |
| waiting room | **sala de espera** | |
| device | **dispositivo** | |
| webhook | **webhook** | |
| upload / download | **carregar** (upload) / **transferir** (download) | baixar |
| attachment | **anexo** | |
| subscribe | **subscrever** | assinar |
| subscription | **subscrição** | assinatura |
| time (hour:minute), time slot | **hora** (*Escolha uma hora*); "local time" **hora local**. **horário** is reserved for a named availability schedule (see below) | horário for a single time |
| image | **imagem** | |
| reminder | **lembrete** | |
| cancel (a booking) | **cancelar** | |
| reschedule | **remarcar** | reagendar |
| form field | **campo** | |

If a term is not listed, use the standard European Portuguese form a software product in Portugal would use (Microsoft pt-PT, Google pt-PT and the Portuguese government's `gov.pt` are the references), and never a Brazilian form.

### Settled terms

These settle terms that earlier drafts translated more than one way. Use exactly these forms in every domain.

| English | `pt-PT` | Never |
|---|---|---|
| reconnect | **voltar a ligar** (status: **ligado novamente**; in progress: **a restabelecer a ligação**) | religar, religado, religação |
| dispute (payments) | **contestação**, verb **contestar** | disputa |
| character(s) | **caráter** / **carateres** | carácter, caracteres |
| seat / spot (in a group event) | **lugar** | vaga |
| app | **aplicação** (feminine **a app** only where space is short) | o app, do app |
| app password | **palavra-passe de aplicação** (Apple's own feature keeps Apple's wording, see *Third-party UI labels*) | palavra-passe de app, da app |
| Apple ID | **ID Apple** (Apple's current pt-PT name is *Conta Apple*; see *Third-party UI labels*) | Apple ID |
| URL | masculine: **o URL**, **os URLs** | a URL |
| cache | feminine: **a cache** | o cache |
| view (calendar layout) | **vista** | visualização |
| display (verb) / display name | **apresentar** / **nome de apresentação** | exibir, exibição, nome de exibição |
| default (setting) | **predefinido / predefinida** | padrão |
| tracking | **rastreio** | rastreamento |
| buffer (before/after a meeting) | **margem** (antes / depois) | intervalo (reserved for the slot interval) |
| availability schedule (the named set of weekly hours a meeting type is booked against) | **horário** (pl. **horários**): *Horário predefinido*, *Eliminar horário*; "weekly schedule" **horário semanal**. "Your schedule" meaning the calendar of commitments: **a sua agenda** | plano de disponibilidade; agenda for the named entity |
| time slot | **hora** (*Escolha uma hora*), or **horário disponível** where *hora* could be read as a duration | vaga |
| group booking | **marcação de grupo** | marcação em grupo |
| recurring bookings (the Pro feature: a booker books a series of sessions of one meeting type in one go) | **marcações recorrentes** (sing. **marcação recorrente**); combined with group bookings, **marcações de grupo e recorrentes**. What is booked is a **série** (*série de sessões*, *Série marcada*, *pedido de série*), each meeting in it a **sessão** | marcações periódicas, marcações repetidas |
| package (all the fixed dates of a group event, booked and paid for together) | **pacote** (pl. **pacotes**): *o seu pacote de 4 datas*, *marcar o pacote*. The word studios and course providers in Portugal use for several classes sold at one price (*pacote de aulas*) | conjunto as the noun for it, série (reserved for a booked series), curso |
| date (one meeting of a package or of a fixed-date type, with its day and time) | **data** (pl. **datas**), as in *datas fixas*. Upcoming **futuras**, remaining **restantes**, still to come **que ainda faltam**; to move one is **mudar** in the dashboard, **remarcar** for the guest | sessão (reserved for a booked series) |
| recurring event (a calendar event with a repeat rule, not the booking feature) | **evento recorrente**; its instances are **ocorrências** | sessões (reserved for a booked series) |
| video call | **videochamada** | chamada de vídeo |
| street address / web address | **morada** / **endereço** | endereço (for a street address) |
| photo | **fotografia** | foto |
| upgrade (plan) | **mudar para um plano superior** | fazer upgrade |
| paused | **em pausa** | pausado |
| booking window (how many days ahead a meeting type can be booked) | **limite de antecedência**, the label of its field | janela de marcação |
| dismiss (a notice, a toast) | **Dispensar** (*Fechar* is only for "Close") | |
| end (time) | **fim**, **hora de fim** | término |
| Stripe account | **conta Stripe** | conta do Stripe |
| too many | **demasiados / demasiadas**; "too large" **demasiado grande** | muitas tentativas, demais |
| in (a duration from now) | **daqui a** %{duration} | em %{duration} |
| just now | **há instantes** | agora mesmo |
| Welcome back | **Olá de novo** | Bom regresso, Bem-vindo de volta |
| Google Calendar | **Google Calendar** | Google Agenda |
| single sign-on | **início de sessão único** | login único |
| scan (a QR code) | **ler** | digitalizar |
| every %{count} (repetition) | **a cada** %{count} …; "repeats" **repete-se** | cada %{count}, repete |
| busy time(s) | **período(s) ocupado(s)** | horários ocupados |
| a calendar time range (blocked or opened) | **período** | horário |
| extra available times | **períodos extra disponíveis** | horas extra (means overtime) |
| bookable times · available times (booking-page heading) | **horas disponíveis** in running text; the booking page's heading **Horários disponíveis**, where *horas* could read as a number of hours | |
| working hours | **horas de trabalho**; the legend *Fora do horário de trabalho* stays | |
| booking slot interval | **intervalo entre horas de marcação** | |
| scheduling rules | **regras de calendarização** | regras de agendamento |
| group meeting | **reunião de grupo** | reunião em grupo |
| blocks time (in a calendar) | **bloqueia a agenda** | |
| schedule (a deletion, a job) | **programar** (*programar a eliminação*) | agendar |
| mark as done | **assinalar como concluído** | marcar como concluído (*marcar* is to book) |
| hostname | **nome de servidor** | |
| modal (window) | **janela modal** / **janela sobreposta** | |
| randomise (button) | **gerar aleatoriamente** | |
| unsubscribe (marketing email) | **cancelar a inscrição** | cancelar a subscrição (*subscrição* is billing) |
| endpoint · feed · issue (GitHub) | kept in English | |

**"ligação" carries two senses**, a clickable link and a connection to a provider (*ligação ao %{provider}*, *voltar a ligar*). The context settles which; do not reach for *link* or *conexão* to disambiguate.

### Common UI labels

Save→Guardar · Continue→Continuar · Back→Voltar · Next→Avançar · Submit→Enviar · Done/Finish→Concluir · Add→Adicionar · Close→Fechar · Skip→Saltar · Got it→Percebi · Required fields→Campos obrigatórios · Select→Selecionar · Learn more→Saiba mais · Try again→Tentar novamente · Copy→Copiar · Copied→Copiado · Search→Pesquisar · Loading…→A carregar… · Optional→Opcional · Privacy Policy→Política de Privacidade · Terms of Service→Termos de Serviço. Done as a status (a finished checklist item) → Concluído. Email call-to-action buttons use the infinitive, like the dashboard: *Escolher outra hora* · *Votar* · *Definir nova palavra-passe*.

### Subscription and billing

The SaaS `saas_*` domains: the subscription page, checkout, the billing emails.

| English | `pt-PT` | Never |
|---|---|---|
| subscription · subscribe | **subscrição** · **subscrever** | assinatura, assinar |
| plan · Pro plan · Free plan | **plano** · **plano Pro** · **plano Free** | |
| trial · free trial | **período experimental** · **período experimental gratuito** (*Inicie o seu período experimental gratuito de %{days} dias*) | teste grátis, trial |
| billing · billing period · billing interval | **faturação** · **período de faturação** · **periodicidade de faturação** | cobrança (for billing) |
| monthly / annual billing | **faturação mensal / anual** | |
| invoice · receipt | **fatura** · **recibo** | |
| payment method | **método de pagamento** | |
| billing portal | **portal de faturação** | |
| checkout (the payment step) | **pagamento** / **página de pagamento** (*Stripe Checkout* as a product name stays) | checkout in running text |
| charge (verb) | **cobrar** | |
| renew · renews on %{on_date} | **renovar** · *Renova-se em %{on_date}* | |
| upgrade · downgrade | **mudar para um plano superior** · **mudar para um plano inferior**; a short button naming the target plan: *Mudar para o Pro* | fazer upgrade, fazer downgrade |
| cancel the subscription | **cancelar a subscrição** | |
| withdraw (the EU 14-day right) · right of withdrawal | **resolver** (*pode resolver esta subscrição até %{until_date}*) · **direito de livre resolução** | direito de arrependimento, desistência |
| refund · partial refund | **reembolso** · **reembolso parcial**; verb **reembolsar** | |
| VAT · VAT number · reclaim VAT | **IVA** · **número de IVA** · **deduzir o IVA** | |
| Pro feature | **funcionalidade Pro** | recurso Pro |
| Contact support | **Contactar o suporte** | Fale com o suporte, contatar |
| per seat | **por utilizador** | |
| no contracts | **sem fidelização** | |
| unlock X with an upgrade | **Desbloqueie X com um plano superior** | |
| withdrawal statement · record (of it) | **declaração de resolução** · **comprovativo** | |

- **Plan names stay in English**: Cloud Free, Cloud Pro, Pro, Enterprise, Self-Hosted, Free. They take the article of *plano*: *o plano Pro*, *volta ao plano Free*. The price word *Free* on a pricing card is **Grátis**.
- **Amounts** follow §8: *10,00 €*, *1 234,50 €*.

### Data protection: RGPD

The GDPR is the regulation that applies in Portugal, and its Portuguese name is **RGPD** (*Regulamento Geral sobre a Proteção de Dados*). Write **RGPD** wherever the English says *GDPR*; never *GDPR* in running text, never *LGPD* (a Brazilian law the product makes no claim under).

- **Claim exactly what the English claims.** *GDPR-compliant* is *em conformidade com o RGPD*; where the English describes privacy by design without claiming compliance, add no compliance claim.
- **The supervisory authority** is *autoridade de controlo*; Portugal's is the **CNPD** (*Comissão Nacional de Proteção de Dados*). Name the CNPD only where the English names Portugal's authority; a generic "your supervisory authority" stays generic.
- **RGPD vocabulary** (use the regulation's own Portuguese terms): personal data **dados pessoais** · processing **tratamento** (never *processamento* for data) · controller **responsável pelo tratamento** (always in full, so it is not read as the gender-free *responsável* of §1) · processor **subcontratante** · data subject **titular dos dados** · data processing agreement **acordo de tratamento de dados (DPA)** on first use · EU data residency **alojamento de dados na UE**.

### Third-party UI labels: never guess

When a setup instruction tells the reader to click something inside another company's product, the label must be what that product actually shows **to a reader in Portugal**. Invent one and they hunt for a menu that does not exist. Keep the provider's actual pt-PT label, verify it against the source named below, and where the provider has no Portuguese interface keep its English label.

| Vendor | English | `pt-PT` | Source |
|---|---|---|---|
| Apple, **web** (`account.apple.com`) | Sign-In and Security | **Início de sessão e segurança** | `support.apple.com/pt-pt/102654` |
| Apple, menu label | App-Specific Passwords | **Palavras-passe específicas de app** | *ibid.* |
| Apple, running prose | app-specific password | **palavra-passe específica da app** | *ibid.*; the singular shifts to `da app` |
| Apple | *Generate* a password | **gerar** | Apple's own verb; not "criar" |
| Apple | Apple ID | Apple's pt-PT pages now say **Conta Apple**; this guide keeps *ID Apple* where the msgid says *Apple ID* | *ibid.* |
| mailbox.org | Settings → Security | **keep English: `Settings → Security`** | see below |
| Nextcloud | Personal settings → Security | **Definições pessoais → Segurança** | Nextcloud ships a pt-PT interface; re-check against a pt-PT install |

Apple's wording is used only where the sentence sends the reader to Apple's feature; everywhere else "app password" is *palavra-passe de aplicação*, as settled above.

**mailbox.org stays in English.** Its interface is offered in German, English, Spanish, French, Italian and Dutch, not Portuguese, so the reader is looking at an English (or German) menu. Write the surrounding sentence in Portuguese and leave the label alone: *"…gere uma palavra-passe específica de aplicação em Settings → Security…"*. Re-check this if mailbox.org ever ships a Portuguese interface.

**Google's consent screen.** One `dashboard_integrations` string tells the reader which checkbox to tick on Google's consent screen. Paraphrase the checkbox rather than quoting it, and keep the product name **Google Calendar**.

### Sample and placeholder values

- **Localise prose-shaped samples**: `yourname` → `oseunome`, `your-username` → `o-seu-utilizador`, `e.g. Jane Smith` → a Portuguese name (`p. ex.: Ana Sousa`).
- **Keep format-shaped samples verbatim**: e-mail addresses (`your.email@example.com`, `guest@example.com`), URLs and hosts (`https://caldav.example.com`, `https://radicale.example.com:5232`), API keys (`your-api-key-here`), and anything at `example.com`. These are formats, not words.

## 5. DO NOT TRANSLATE: keep verbatim

**Tymeslot** (no hyphenated compounds; write *conta do Tymeslot*, *painel do Tymeslot*), Stripe, Stripe Checkout, Stripe Connect, reCAPTCHA, ALTCHA, Google, Google Calendar, Google Meet, GitHub, Outlook, Microsoft Teams, Zoom, CalDAV, Nextcloud, iCloud, Fastmail, Zimbra, Radicale, mailbox.org, MiroTalk, Keycloak, Authentik, Lemonldap, JavaScript, OAuth, OIDC, SSO, Oban, UTM, Cloudron, Jitsi, Jitsi Meet, kMeet, Infomaniak and Nextcloud Talk (*o Talk*). Jitsi's token fields **App ID** and **App secret** stay verbatim: they are the names the server's own configuration uses.

**Google Calendar is always "Google Calendar"**, the name the product carries in Portugal.

Loanwords kept as they are: **webhook**, **slug**, **e-mail**, **plugin**, **check-in**. *Link*, *app* and *upgrade* are not on this list: they are **ligação**, **aplicação** and **mudar para um plano superior** (§4).

**Environment-variable and config names verbatim**, always: `REGISTRATION_ENABLED`, `PASSWORD_AUTH_ENABLED`, `STRIPE_SECRET_KEY`, `RECAPTCHA_SITE_KEY`, `GITHUB_CLIENT_ID`, `OAUTH_*`, and the like.

## 6. PLACEHOLDERS, MARKUP, TYPOGRAPHY

**Placeholders `%{name}` (the hard rule):**
- Reproduce **byte-for-byte**. Never translate, rename, add, or drop one.
- If the msgid has three placeholders, the msgstr has exactly those three.
- You **may and should reorder** them to fit Portuguese syntax:
  - `"%{month} %{day}, %{year}"` → `"%{day} de %{month} de %{year}"`
  - `"You're booking %{duration} with %{name}"` → `"Está a marcar uma reunião de %{duration} com %{name}"`
- A dropped or invented placeholder is a runtime crash, not a typo.

**Fragments filled into other strings:** read the call site and translate for the assembled sentence. Settled so far: the booking page's `"Bookings available up to %{advance}"` is `"Marcações disponíveis %{advance}"`, so each `%{advance}` fragment carries its own preposition (`"só para o mesmo dia"`); `"%{hour_text} %{minute_text}"` is `"%{hour_text} e %{minute_text}"`.

**`{{meeting_id}}` is a second kind of placeholder, and nothing checks it.** `dashboard_integrations` has some twenty strings that teach the reader to type a URL template. Those braces are literal text the reader must copy exactly, not a gettext binding, so the `%{…}` gate does not see them. Reproduce every `{{meeting_id}}` byte-for-byte, including the deliberately wrong forms (`{{MEETING_ID}}`, `{{meeting-id}}`, `((meeting_id))`) that the error messages quote in order to correct them. Translating or "fixing" one of those turns the message into nonsense.

**Markup / entities:** verbatim inside the msgstr.
- `"<strong>removed from your external calendar</strong>"` → `"<strong>removida do seu calendário externo</strong>"` (the participle agrees with *reunião*)
- `&` stays literal (not `&amp;`). Bullets `•`, checkmarks `✓`, emoji preserved.
- No `#{}` interpolation, ever.

**Typography (use these characters):**
- Ellipsis **`…`** (U+2026), never `...`, and **no space before it**: `A carregar…`, `Selecionar…`.
- En dash **`–`** for ranges (`14:00–15:00`).
- **No em dash `—`.** The English source has almost none, and an introduced one reads as machine-made. Use commas, colons, parentheses or full stops instead. Where the msgid itself has a dash, keep the msgid's character in the same position: the subject-line separator `"Booking request: %{name} - %{date}"` is `"Pedido de marcação: %{name} - %{date}"`. The one exception is a greeting run into a sentence with a hyphen (`"Hi %{name} - our appointment…"`): Portuguese sets the vocative off with a comma and starts a new sentence, `"Olá, %{name}. A nossa reunião…"`.
- Lowercase after a colon inside a sentence or subject: `"Lembrete: a nossa reunião…"`.
- **Quotation marks are the guillemets `« »`** in running text, including where the msgid has straight `\"…\"`: `«Guardar»`. A quotation inside a quotation takes the curly double `“…”`.
- `p. ex.` for "e.g."; `etc.` keeps its full stop.

## 7. PLURALS

`pt_PT` is `nplurals=2; plural=(n != 1);`.

```
msgstr[0]  →  n == 1 only
msgstr[1]  →  everything else, INCLUDING zero
```

Zero takes the plural, as a reader in Portugal writes it: *0 marcações*, *0 horas*, not *0 marcação*. So the natural singular and the natural plural go straight in:

```po
msgid "%{count} booking"
msgid_plural "%{count} bookings"
msgstr[0] "%{count} marcação"
msgstr[1] "%{count} marcações"
```

Both forms must be filled, one per `msgstr[n]`. Placeholders present in a form must appear in that form. No `#, fuzzy` entry may remain.

## 8. DATES, TIME, NUMBERS, CURRENCY

- 24-hour clock: **14:30**, never AM/PM. Date text: **5 de fevereiro de 2026**; short **5 fev**; numeric, day first: **05/02/2026**. Weekday names lowercase: **quinta-feira**.
- Decimal separator is a comma; thousands use a **non-breaking space** (U+00A0), never a full stop: **1 234,50**, **5 000**.
- Currency symbol follows the figure with a space: **10,00 €**. Dollar: **US$** only if the code already uses it; the euro is the home currency.
- Placeholders such as `%{on_date}` hold a bare date: translate the preposition around it (*em %{on_date}*, *até %{until_date}*, *de %{from_date} a %{to_date}*).

## 9. REGIONAL SCOPE

This is the Portuguese of Portugal. It is also broadly acceptable in Angola, Mozambique and Cape Verde; no regional vocabulary of those countries is used.

## 10. ONE-LINE SUMMARY

European Portuguese, AO90 spelling, third-person imperative or infinitive (never "você" or "tu"), possessive with its article, "a + infinitive" not the gerund, « » quotes, RGPD, *utilizador / ficheiro / guardar / palavra-passe / ecrã / equipa / telemóvel / marcação / definições / separador / subscrição*.
