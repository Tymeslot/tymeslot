# Tymeslot: Brazilian Portuguese (`pt`) Translation Style Guide & Termbase

Authoritative. Written **before** the catalogues, not mined from them, so that every one
of the 3,438 msgstrs could be translated against a fixed termbase instead of drifting
across 28 domains. Where this guide and a msgstr disagree, **this guide wins**.

Brazilian Portuguese only. See §8 for why the directory is `pt` even so: the
reason is in `LocalePlug`, not in the language.

---

## 1. REGISTER

**"você" everywhere.** Booking flow, dashboard, admin, marketing, transactional email.
No exceptions.

Portuguese has three ways to address a reader and only one of them fits a product:

- **"você"**: the Brazilian default. Neither familiar nor distant. This is what every
  Brazilian software product uses, and it is what we use.
- **"tu"**: regional (South, parts of the North) and almost always conjugated
  informally. Wrong register and wrong reach. Never.
- **"o senhor" / "a senhora"**: genuinely deferential, and it *genders the reader*.
  A booking page cannot know. Never.

Unlike German, pt-BR needs no Sie/du decision: "você" carries no coldness, so the warmth
of the English comes through without softening anything.

### Grammatical gender: the rule that matters most here

Portuguese inflects adjectives and participles for gender, and **Tymeslot never knows
the reader's**. Three rules, in order of preference:

1. **Rewrite around it.** This is almost always possible and always better.
   - `"You're invited"` → **"Você foi convidado"** ❌ → **"Convite para você"** ✓
   - `"Welcome!"` → **"Bem-vindo!"** ❌ → **"Boas-vindas!"** ✓ (gender-free, and now
     standard in Brazilian products)
   - `"Are you sure?"` → **"Tem certeza?"** ✓ (already gender-free; prefer these)
2. **Prefer gender-free nouns** when naming a person. `participante`, `cliente`,
   `pessoa`, `responsável` inflect only in the article, which can often be dropped.
3. **Only where 1 and 2 fail**, use the masculine as the grammatical default
   (`convidado`, `anfitrião`). This is standard Brazilian usage.

**Never use `@`, `x`, or `e` as an inclusive ending** (`convidad@`, `convidadx`,
`convidade`). They are not standard orthography, screen readers mangle them, and they
would be the single most conspicuous thing about the translation.

---

## 2. GLOSSARY

The core distinctions. English overloads these words; Portuguese must not follow it
into the overload, because the same English word is a different thing in the booking
flow and in the dashboard.

| English | pt-BR | Note |
|---|---|---|
| **meeting** (the booked thing, the product noun) | **reunião** | The default. 313 occurrences. |
| **meeting type** | **tipo de reunião** | Never "tipo de evento". |
| **booking** (the record / the act) | **agendamento** | The thing in the list. |
| **to book** | **agendar** | |
| **booker** (the one who books) | **quem agenda** | No good noun exists; the relative clause is natural Portuguese and avoids gender. |
| **booking flow** | **fluxo de agendamento** | |
| **appointment** | **compromisso** | Public booking flow only, and kept distinct from *reunião* on purpose: "Crie tipos de reunião para oferecer diferentes opções de compromisso" needs both words to say anything. |
| **event** (entry in an external calendar) | **evento** | Google Calendar's own pt-BR word. |
| **event** (webhook / subscription sense) | **evento** | Same word, different domain; no collision in practice. |
| **host** | **anfitrião** | §1 rule 3 applies. |
| **attendee** | **participante** | Gender-free in both forms; prefer it wherever the English allows. |
| **guest** | **convidado** | |
| **invitee** | **convidado** | Same word as *guest*. English distinguishes them in 2 strings out of 3,438; Portuguese gains nothing by inventing a second term. |
| **slot** / **time slot** | **horário** | "the slot is released" → "o horário é liberado". Never "espaço" or "vaga". |
| **buffer** (between meetings) | **folga** | **[DECIDED]** Not "intervalo", which is already needed for *interval* ("Booking slot interval" → "Intervalo entre horários"). "Folga entre reuniões" / "Sem folga" is natural Brazilian and keeps the two apart. |
| **group booking** | **agendamento em grupo** | "Group · up to %{count}" → "Grupo · até %{count}". |
| **seat** / **spot** (in a group booking) | **vaga** | A place in a group slot, not the slot itself: "3/10 seats taken" → "3/10 vagas ocupadas". The *slot* stays **horário**. |
| **participant limit** | **limite de participantes** | |
| **saved location** | **local salvo** | |
| **availability** | **disponibilidade** | |
| **available times** | **horários disponíveis** | |
| **reschedule** | **remarcar** | Not "reagendar". Both exist; "remarcar" is the one Brazilians say. |
| **cancel** | **cancelar** | |
| **decline** (a request) | **recusar** | |
| **minimum notice** | **antecedência mínima** | **[DECIDED]** Always with *mínima*. Bare *antecedência* is fine on its own in prose (*"pede mais antecedência"*), but wherever the booking horizon appears in the same sentence, spell out both: *"antecedência mínima e limite de antecedência"*. |
| **booking horizon** · how far ahead (Bookable ahead, Advance Booking Window) | **limite de antecedência** | **[DECIDED]** Masculine: *um limite de antecedência de seis semanas*, *antecedência mínima e limite de antecedência são definidos*. Never *janela de agendamento* (a *janela* on the website is the pop-up embed), *prazo máximo (de agendamento)* or *antecedência máxima*. The dashboard's availability catalogue still says *janela de antecedência*; align it when that domain is next revised. |
| **bot check** (the check an admin chooses: Bot check, the bot check chosen above, choose another bot check, the optional bot check) | **verificação contra bots** | **[DECIDED]** Feminine, plural *bots*: *a verificação contra bots escolhida acima*, *escolha outra verificação contra bots*, *a verificação opcional contra bots*. A bare *check* in the same settings is just **verificação** (*Qual verificação protege…*, *nenhuma verificação*), and the *Off* option agrees with it: **Desligada**. Never *captcha*, *anti-bot* or *verificação humana*. A *bot* on its own (Telegram, Slack) stays **bot**. |
| **bot protection** (the feature: Bot protection, Bot protection on signup / on booking forms) | **proteção contra bots** | **[DECIDED]** Feminine, so the state flashes read *Proteção contra bots no cadastro ativada / desativada*. Keep it apart from **verificação contra bots**: the protection is the switch, the verification is the mechanism behind it. |
| **security verification** · **security check** (the neutral wording visitors see in errors) | **verificação de segurança** | **[DECIDED]** One term for both English words: *A verificação de segurança falhou*, *Não foi possível concluir a verificação de segurança*. Never name bots, ALTCHA or reCAPTCHA to the visitor here. The widget's own lines follow the same verb: *Verificando…*, *Verificando… aguarde.*, *Verificado*, *A verificação falhou*, *Verificação obrigatória!*; *I'm not a robot* is **Não sou um robô** (Google's and ALTCHA's pt-BR label). |
| **spam** (marketing: forms protected against spam, a spam check) | **spam** · *protegido contra spam* · **verificação antispam** | **[DECIDED]** Use *spam* or *antispam* only where the English says *spam*; it is never a synonym for the bot check, and *bot* never becomes *spam*. *Spam folder* is *pasta de spam*. |
| **proof of work** · proof-of-work check | **prova de trabalho** · **verificação de prova de trabalho** | **[DECIDED]** *O ALTCHA executa uma breve prova de trabalho no navegador do visitante.* |
| **site owner** (whoever runs the Tymeslot instance or the website the page is on) | **quem administra o site** | **[DECIDED]** *Avise quem administra o site.* Gender-free by construction. Never **anfitrião**, which is the host of a meeting, and never *dono* or *proprietário do site*. |
| **ALTCHA** · **reCAPTCHA** | **ALTCHA** · **reCAPTCHA** | **[DECIDED]** Verbatim (§3), with the masculine article in running text: *o ALTCHA*, *pelo reCAPTCHA*, *do Google reCAPTCHA*. As the name of an option to pick it goes bare: *escolha ALTCHA*. |

### Extended termbase

| English | pt-BR |
|---|---|
| account | conta |
| dashboard | painel |
| settings | configurações |
| profile | perfil |
| user | usuário |
| username | nome de usuário |
| password | senha |
| app password / app-specific password | senha de app / senha específica do app (see §3) |
| sign in · log in | entrar |
| sign up | criar conta |
| sign out · log out | sair |
| email (noun) | e-mail |
| link | link |
| team | equipe |
| workspace (Slack) | espaço de trabalho (Slack's own pt-BR term) |
| member | membro |
| calendar | calendário |
| timezone | fuso horário |
| duration | duração |
| reminder | lembrete |
| notification | notificação |
| payment | pagamento |
| refund | reembolso |
| card network (Visa, Mastercard: who holds a disputed payment's money) | bandeira do cartão |
| invoice | fatura |
| integration | integração |
| webhook | webhook |
| embed (verb / noun) | incorporar / incorporação |
| upload (verb) | enviar |
| delete | excluir |
| remove | remover |
| save | salvar |
| custom | personalizado |
| recurring | recorrente |
| required (field) | obrigatório |
| enabled / disabled | ativado / desativado |
| confirmed | confirmado |
| pending | pendente |
| overview | visão geral |
| analytics | análises |
| plan (Pro, Free) | plano |
| time off (days away, v1.22) | ausência, never *folga*, which is the buffer |
| location / venue (where a meeting happens) | local · plural **locais** |
| in person | presencial |
| phone call | ligação telefônica |
| lobby (Nextcloud Talk) | sala de espera |
| login name (Nextcloud) | nome de login |
| reschedule request | pedido de remarcação |
| outstanding (refund) | em aberto |
| registration / sign-up (the record or process) | cadastro · never *registro* |
| withdraw (a request) | cancelar (*retirar* is not product Portuguese) |
| attend · make it (to a meeting) | participar · comparecer; never bare *ir* (*"Você vai?"*) |
| acknowledge (a notice) | estar ciente · *"Li e estou ciente"*, *"✓ Ciente"*; not *concordar*, which adds consent |
| payout schedule (Stripe) | cronograma de repasses (Stripe's pt-BR term) |
| Action required | Ação necessária |
| If need be (poll answer) | Se necessário |
| Early Morning · Late Night (slot groups, 0–5h · 21–24h) | Madrugada · Fim da noite |
| fallback language | idioma padrão |
| busy time(s) | horários ocupados |
| stored credentials | credenciais armazenadas |
| decrypt | descriptografar |
| reset (a link, a password) | redefinido |
| linked (account) | vinculada |
| upcoming | **Próximas** as a label; *futuro(s)* in an empty state |
| deployment (a self-hosted install) | instalação |
| reCAPTCHA score | pontuação |
| preset (background image or video) | opção da coleção |
| custom webhook | webhook personalizado |
| guest status Going · Declined | Confirmou · Recusou |
| Wk (week, abbreviated) | Sem. |
| Demote yourself | Remover seu acesso de administrador |
| books into (a calendar) | registra os agendamentos em |
| self-hosted (adj.) · self-hosting (noun) | auto-hospedado · auto-hospedagem; *to self-host* is **hospedar no seu próprio servidor**. Never *hospedagem própria* or *hospedar por conta própria*. |
| two-way sync | sincronização bidirecional |
| free/busy | livre/ocupado |
| payout | repasse |
| custom domain | domínio próprio |
| bookable times · bookable (the calendar layer) | horários agendáveis · Agendável; never *horários disponíveis* or *livres* here |
| Layers (calendar rail heading) | Camadas |
| hatched (times on the calendar) | hachurados |
| Open for booking (add bookable time) · Open for %{name} | Abrir para agendamento · Aberto para %{name} |
| Just this once · Every week | Só desta vez · Toda semana |
| Treat as · Treat as Busy / Free (read-only all-day event) | Considerar como · Considerado ocupado / livre para agendamentos |
| Block this time · Blocked (event title) · Unblocked | Bloquear este horário · Bloqueado · Desbloqueado |
| Copy free times | Copiar horários livres |
| Request · Expired (calendar pill for a booking request) | Pedido · Expirado (masculine, agreeing with *pedido*) |
| put back (bookable times restored by undo) | restaurados |
| tell guests (send guests an update about a changed event) | **avisar os convidados**; the button is **Avisar convidados**, and after another verb it keeps the article, *Excluir e avisar os convidados*, parallel to *Excluir e cancelar o agendamento*. Never *notificar*, which is the notifications feature. Failure: *Não foi possível avisar os convidados.* |
| update (what guests receive about a changed event) | **atualização** · *Os convidados receberão uma atualização.*; the held update that can still be called off *está aguardando envio* (*não está mais aguardando envio* once it is not) |
| Tymeslot meeting (a booking sent from the calendar) | **reunião Tymeslot**, never *reunião do Tymeslot* or *evento Tymeslot* · *Enviar como reunião Tymeslot*, *enviar uma reunião Tymeslot*. It stays apart from **evento**, the plain calendar entry: *Conecte um calendário para adicionar eventos ou … enviar uma reunião Tymeslot*. |
| Syncing (a calendar write the provider has not yet confirmed) | **Sincronizando** (gender-free gerund; also *Sincronizando com seu calendário.*) |
| Preview · Live Preview | **Prévia** · **Prévia ao vivo**; the noun is always *prévia*, never *visualização* (which is *view*) or *pré-visualização*; the verb in running text is *ver a prévia* or *pré-visualizar* |
| translation (noun; booking-page languages) | tradução (pl. traduções); *"%{language} translations"* → *"Traduções: %{language}"*, *"Your %{language} translations"* → *"Suas traduções (%{language})"*: `%{language}` is filled with the language's own name, so it goes after a colon or in brackets, never after *em* or *para* |
| translate | traduzir; the participle agrees with *textos* (*"%{translated}/%{total} traduzidos"*) |
| original language (the language the host writes their texts in) | idioma original; *"in %{language}"* → *"no idioma original (%{language})"*; the original text is *o original*, and the badge beside that language reads *original* |
| translation language (a language the host translates into) | idioma de tradução (pl. idiomas de tradução) |
| language switcher (the visitor-facing control on the booking page) | seletor de idioma |
| outdated (a translation whose original changed) | desatualizado (pl. desatualizados) |
| missing (a text not translated yet) | **Sem tradução** as the status pill and in the filter (*"Só sem tradução ou desatualizados"*); in running text *faltando* (*"alguns textos estão faltando"*) |
| translated (status) | traduzido |
| review (the link to a language's review page) | Revisar |

**Settings flash messages** put the name after a colon, *"Configuração ativada: %{name}."*
(also *desativada*, *atualizada*), so the participle agrees with *configuração* and never
with whatever `%{name}` turns out to be.

**Known issue, not yet settled:** *schedule* is **agenda** in `availability` and
`meeting_form`, which collides with the calendar's **Agenda** view. Leave both as they
are until the two are decided together.

### Setup wizard (`onboarding_wizard`)

| English | pt-BR | Note |
|---|---|---|
| booking link | **link de agendamento** | Never *link de reserva(s)*; *reserva* is not our noun anywhere. |
| link (the username field, the host's `/<username>`) | **link** | Masculine: *Seu link*, *Este link já está em uso*. |
| keep (your link: save it somewhere you'll find it) | **guardar** | *Ou guarde para depois*, *Primeiro envie ou guarde seu link*, *Seu link já está guardado*. Not *salvar*, which is the Save button. |
| Live (step name and badge) · go live · You're live · Almost live | **No ar** · entrar no ar · Você está no ar · Quase no ar | Broadcast idiom, gender-free. |
| Look (step name) | **Visual** | *Seu visual*, *Comparar os visuais*. |
| Calendar (step name) | **Calendário** | Same word as everywhere else; never *Agenda* (the calendar's view name). |
| intro call (the seeded meeting type) | **Conversa inicial** | Matches *discovery call* above. |
| pick / book a time with me (the host's own casual message) | **marcar um horário comigo** | *Oi, %{name}! Você pode marcar um horário comigo aqui: %{url}*. The signature line keeps *Agende um horário comigo*. |

### Booking series

A **series** is several sessions of one meeting type that a booker books with a host in one go; each **session** is one meeting of that series. The terms below are the ones `emails_booking_series` uses; keep them in every series string.

| English | pt |
|---|---|
| session (one meeting within a booking series) | **sessão** (`Sessão %{position} de %{count}`, `Gerenciar todas as sessões`); feminine, so eyebrows agree: `Confirmadas`, `Canceladas` |
| series (a booking series) | **série** (`Nova série`) |
| recurring bookings (the Pro feature that lets a booker book a series) | **agendamentos recorrentes** (`Agendamentos recorrentes`, `Agendamentos em grupo e recorrentes`); masculine plural, like **agendamento em grupo**. A recurring calendar event (`dashboard_calendar_*`, `emails`) stays **evento recorrente**, with its **ocorrências**; never call the feature *eventos recorrentes* |

### Fixed-date packages

A **package** is a group meeting type on fixed dates whose dates are all booked together, at one price. Its meetings are **dates**, never sessions.

| English | pt |
|---|---|
| package (all the fixed dates of a meeting type, sold together) | **pacote** (`Pacote de %{count} datas`, `Gerenciar seu pacote`, `em um só pacote`). The everyday Brazilian word for classes sold together (*pacote de aulas*), and with *de N datas* or the course's name beside it nobody reads a parcel or a holiday package |
| date (one meeting of a package, with its day and time) | **data** (`Data %{position} de %{count}`), the word the fixed-dates catalogue already uses; feminine: `cancelada`, `lotada`. Never **sessão**, which belongs to a series |
| remaining dates · dates still to come · upcoming dates | **datas restantes** (`Cancelar todas as datas restantes`); as a condition on the dates themselves, *ainda por acontecer* |
| people have booked (the package, these dates) | **já há pessoas inscritas** (`no pacote`, `nestas datas`), matching *inscrições* for registration to a date |

### Booking pages (a host's extra pages)

A host has one **main page** at `/<username>` and may add extra **booking pages**, each at `/<username>/<page>` with its own theme and meeting types. An extra page is still a booking page, so it uses the same noun as the generic entry; the main page is told apart by its name, never by a different noun.

| English | pt |
|---|---|
| booking page (any public page guests book through, extra or main) | **página de agendamento** (plural **páginas de agendamento**) |
| main page (the host's own page at `/<username>`, as opposed to their extra booking pages) | **página principal** (always with the qualifier; never the bare word for *home page*) |
| draft (a booking page not public yet because it lists no meeting type) | **rascunho** (same word as the poll draft) |
| address (the URL path of a page, `/<username>/<page>`) | **endereço** Nunca `URL` nem `caminho`; o endereço de e-mail e o endereço de um local são outras coisas, com tradução própria |

### Third-party UI labels: never guess

When a setup instruction tells the reader to click something inside another company's
product, the label must be what that product actually shows **to a Brazilian user**.
Invent one and they hunt for a menu that does not exist.

| Vendor | English | pt-BR | Source |
|---|---|---|---|
| Apple, **web** (`account.apple.com`) | Sign-In and Security | **Início de sessão e segurança** | `support.apple.com/pt-br/102654` |
| Apple, menu label | App-Specific Passwords | **Senhas específicas de apps** | *ibid.* |
| Apple, running prose | app-specific password | **senha específica do app** | *ibid.*; note the singular shifts to `do app` |
| Apple | *Generate* a password | **gerar** | Apple's own verb; not "criar" |
| mailbox.org | Settings → Security | **keep English: `Settings → Security`** | see below |
| Nextcloud | Personal settings → Security | **Configurações pessoais → Segurança** | Nextcloud ships a pt-BR interface; re-check against a pt-BR install |

**mailbox.org stays in English, and that is the careful answer, not the lazy one.**
mailbox.org's interface is offered in German, English, Spanish, French, Italian and
Dutch, **not Portuguese**. A Brazilian user is looking at an English (or German) menu.
Translating the label to "Configurações → Segurança" would send them looking for words
that are not on their screen. Write the surrounding sentence in Portuguese and leave the
label alone: *"…gere uma senha específica de aplicativo em Settings → Security…"*

Re-check this if mailbox.org ever ships a Portuguese UI.

### Sample and placeholder values

- **Localise prose-shaped samples**: `yourname` → `seunome`, `your-username` →
  `seu-usuario`, `e.g. Jane Smith` → a Brazilian name (`ex.: Ana Souza`).
- **Keep format-shaped samples verbatim**: e-mail addresses
  (`your.email@example.com`, `guest@example.com`), URLs and hosts
  (`https://caldav.example.com`, `https://radicale.example.com:5232`), API keys
  (`your-api-key-here`), and anything at `example.com`. These are formats, not words.

**Common UI labels:** Save→Salvar · Continue→Continuar · Back→Voltar · Next→Avançar ·
Submit→Enviar · Done/Finish→Concluir · Add→Adicionar · Close→Fechar · Skip→Pular ·
Got it→Entendi · Required fields→Campos obrigatórios · Select→Selecionar ·
Learn more→Saiba mais · Try again→Tentar novamente · Copy→Copiar · Copied→Copiado ·
Privacy Policy→Política de Privacidade · Terms of Service→Termos de Serviço ·
Search→Buscar · Loading…→Carregando… · Optional→Opcional. Done as a status
(a finished checklist item) → Concluído. Email call-to-action buttons use the
infinitive, like the dashboard: Escolher outro horário · Votar · Definir nova senha.

### Marketing and subscription terms

The SaaS dashboard, its emails and the marketing site.

| English | pt-BR |
|---|---|
| subscription · subscribe | assinatura · assinar |
| trial | período de teste (never *teste grátis*) |
| billing period · monthly / annual billing | período de cobrança · cobrança mensal / anual |
| payment method | forma de pagamento |
| upgrade (to Pro) | fazer upgrade (*"Fazer upgrade para o Pro"*) |
| Pro plan · Pro feature | Plano Pro · Recurso Pro |
| no contracts | sem fidelidade |
| branding mark | marca |
| Contact support | Fale com o suporte |
| VAT | IVA (kept literal: the English is an EU VAT statement, and Brazil has no VAT) |
| feature (marketing) · Features (nav) | recurso · Recursos |
| Resources (nav) · changelog (nav) · Legal (footer) | Conteúdos · Novidades · Jurídico |
| FAQ | Perguntas frequentes |
| open source | código aberto (keep *open source* only inside a product or licence name) |
| managed service · managed cloud | **serviço gerenciado** is the settled default for the managed offering; *nuvem gerenciada* only where the English contrasts *cloud* with *self-hosted* in the same breath |
| advertising trackers · ad pixels | **rastreadores de publicidade** (never *rastreadores de anúncio(s)*) · pixels de anúncio |
| first-class CalDAV (support) | **CalDAV de primeira linha** · *trata o CalDAV como provedor de primeira linha* |
| per-seat | por usuário |
| white-label | marca própria (no Tymeslot logo) |
| deposit (payment) | sinal |
| no-show · no-show fee | falta · taxa de não comparecimento |
| discovery call | conversa inicial (never *chamada de descoberta*) |
| intake form · intake questions | formulário de pré-atendimento · perguntas de pré-atendimento (health pages may use *anamnese* where it is the natural clinical term) |
| platform fee · Stripe balance · receipt | taxa de plataforma · saldo do Stripe · recibo |
| popup modal · inline embed · floating button | janela pop-up · incorporação na página · botão flutuante |
| deploy · deployment (cloud) | implantar · implantação |
| staging · go-live | homologação · entrada em produção |
| lock-in | aprisionamento |
| single sign-on · dedicated instance | login único (SSO) · instância dedicada |
| DPA | *Contrato de Processamento de Dados (DPA)* on first use |
| EU data residency | armazenamento de dados na UE |
| procurement · purchase order | setor de compras · pedido de compra |
| ROI Calculator | Calculadora de ROI |
| Breaking changes | Mudanças incompatíveis |
| routing forms | formulários de roteamento |

- **Plan names stay in English**: Cloud Free, Cloud Pro, Pro, Enterprise, Self-Hosted,
  Free. The price word *Free* on a pricing card is **Grátis**.
- Loanwords kept: **round-robin**, **workflows**, **fork**, **stack**, **copyleft**.
- **Competitors in their own words.** Competitor plan and feature names keep the
  competitor's wording; Calendly's *"tipos de evento"* appears only when naming
  Calendly's feature. Ours is always *tipo de reunião*.

### Data protection: LGPD (firm rule)

**Never claim LGPD compliance.** The English says *GDPR* or *GDPR-compliant*; LGPD is a
different law, and the product makes no claim under it. Never write *"em conformidade
com a LGPD"*, *"conformidade total com a LGPD"*, *"LGPD-compliant"*, or a bare *"Sim"*
to *"is it LGPD-compliant?"*. Write **"pensado para a LGPD"**, **"ajuda no cumprimento
da LGPD"** or **"controle total dos dados"**, or state the facts the English gives (data
minimisation, self-hosting keeps the data on your own server, see the privacy policy).
A FAQ question may ask about LGPD; its answer must not say yes.

**GDPR** stays *GDPR* where it refers to the EU law.

**LGPD next to GDPR** (health, legal and the /for FAQs) is a statement about the law,
never a compliance claim. A question may read *"O Tymeslot atende à LGPD e ao GDPR em
consultórios odontológicos?"*; the answer describes what the product does (data
location, no advertising trackers, the DPA on Enterprise, self-hosting) and leaves the
legal judgement to the reader. It never opens with *Sim*.

### The /for profession pages

| English | pt-BR |
|---|---|
| drop-in class | aula avulsa |
| class pass · lesson pack | pacote de aulas |
| recurring membership | mensalidade recorrente |
| trial lesson · makeup lesson | aula experimental · aula de reposição |
| weekly check-in | alinhamento semanal |
| follow-up (health) | retorno |
| initial assessment | avaliação inicial |
| telehealth | teleconsulta |
| peak season | alta temporada |
| walk-in · regulars | cliente sem hora marcada · clientes fiéis |
| retainer clients | clientes fixos / contrato mensal |
| retainer fee (legal, financial) | adiantamento de honorários |
| prepayment | pagamento antecipado |
| site visit · property viewing | visita técnica · visita |
| vendor (events) · wedding planner | fornecedor · cerimonialista |
| pet owner | tutor |
| tutor (private teacher) | professor particular |
| hiring manager · screening call | gestor da vaga · triagem |
| informal payment request (*"PayPal link"*) | Pix |
| DST | horário de verão |

- **`profession_in_text`** is the bare lowercase plural, with no article, so it drops
  into *"Tudo de que %{profession_in_text} precisam."* (followed by *"Nada além disso."*),
  *"Situações que %{profession_in_text} enfrentam toda semana…"*, *"Uma configuração
  inicial para %{profession_in_text}"* and *"Privacidade e conformidade para
  %{profession_in_text}"*. Acronyms keep their capitals (*consultores de TI*); *pilates*
  and *yoga* stay lowercase, as in the rest of the copy and the keywords.
- **Appointment or service type** in profession prose is *tipo de consulta*, *de
  atendimento* or *de sessão*, as the profession calls it; the product setting is
  always **tipo de reunião**.
- **Money is in reais**, converted so that the English arithmetic still holds.
- Brazil has **no daylight saving time**: avoid examples that assume a Brazilian
  clock change.

---

## 3. DO NOT TRANSLATE: keep verbatim

**Tymeslot** (no hyphenated compounds; Portuguese uses "conta do Tymeslot", "painel do
Tymeslot"), Stripe, Stripe Checkout, Stripe Connect, reCAPTCHA, ALTCHA, Google, Google Calendar,
Google Meet, GitHub, Outlook, Microsoft Teams, Zoom, CalDAV, Nextcloud, iCloud, Fastmail,
Zimbra, Radicale, mailbox.org, MiroTalk, Keycloak, Authentik, Lemonldap, JavaScript,
OAuth, OIDC, SSO, Oban, UTM, Cloudron, and, since v1.22, Jitsi, Jitsi Meet, kMeet,
Infomaniak and Nextcloud Talk (*o Talk*). Jitsi's token fields **App ID** and
**App secret** stay verbatim: they are the names the server's own configuration uses.

Loanwords kept as-is: **link**, **webhook**, **slug**, **e-mail**, **upgrade**, **plugin**,
**check-in**, **app**. All are current Brazilian technical usage; translating them
("hiperligação", "correio eletrónico") reads as European Portuguese or as 1998.

**Environment-variable and config names verbatim**, always: `REGISTRATION_ENABLED`,
`PASSWORD_AUTH_ENABLED`, `STRIPE_SECRET_KEY`, `RECAPTCHA_SITE_KEY`, `GITHUB_CLIENT_ID`,
`OAUTH_*`, and friends.

### One open question: Google Calendar is called "Google Agenda" in Brazil

Google's own Brazilian branding for the product is **Google Agenda**, not Google
Calendar. That puts two rules of this guide against each other: the do-not-translate
list above says keep it verbatim, and §2's *"Third-party UI labels: never guess"*
says match what the product shows the reader.

Everywhere it is a bare product reference, this translation **keeps "Google
Calendar"**, following the explicit list. But one string quotes Google's consent
screen back to the reader, and there the argument is the other way: the reader is
being told to find a checkbox, and the checkbox is in Portuguese:

    dashboard_integrations:
    "…tick the box for \"See, edit, share, and permanently delete all the
     calendars you can access using Google Calendar\"…"

**Settled:** that consent-screen string is the one place that says **Google Agenda**,
because it is the product name the reader sees in Google's pt-BR interface. It
paraphrases the checkbox rather than quoting it. Every other reference keeps **Google
Calendar**.

---

## 4. PLACEHOLDERS, MARKUP, TYPOGRAPHY

**Placeholders `%{name}` (the hard rule):**
- Reproduce **byte-for-byte**. Never translate, rename, add, or drop one.
- If the msgid has three placeholders, the msgstr has exactly those three.
- You **may and should reorder** them to fit Portuguese syntax:
  - `"%{month} %{day}, %{year}"` → `"%{day} de %{month} de %{year}"`
  - `"You're booking %{duration} with %{name}"` →
    `"Você está agendando uma reunião de %{duration} com %{name}"`
- A dropped or invented placeholder is a runtime crash, not a typo.

**Fragments filled into other strings:** read the call site and translate for the
assembled sentence. Examples settled so far: the booking page's
`"Bookings available up to %{advance}"` is `"Agendamentos disponíveis %{advance}"`, so
each `"… in advance"` fragment carries its own preposition (`"com até 90 dias de
antecedência"`, `"só para o mesmo dia"`); the Rhythm summary's `"meeting"` after a
duration is `"de reunião"`; `"%{hour_text} %{minute_text}"` is
`"%{hour_text} e %{minute_text}"`; the rate-limit window's plural form keeps
`%{count}` and the sentence reads `"… a cada %{window}"`.

**`{{meeting_id}}` is a second kind of placeholder, and nothing checks it.**
`dashboard_integrations` has twenty strings that teach the reader to type a URL
template. Those braces are literal text the reader must copy exactly, not a gettext
binding, so the `%{…}` gate does not see them. Reproduce every `{{meeting_id}}`
byte-for-byte, including the deliberately wrong forms (`{{MEETING_ID}}`,
`{{meeting-id}}`, `((meeting_id))`) that the error messages quote in order to
correct them. Translating or "fixing" one of those turns the message into nonsense.

**Markup / entities:** verbatim inside the msgstr.
- `"<strong>removed from your external calendar</strong>"` →
  `"<strong>removido do seu calendário externo</strong>"`
- `&` stays literal (not `&amp;`). Bullets `•`, checkmarks `✓`, emoji preserved.

**Typography (use these characters):**
- Ellipsis **`…`** (U+2026), never `...`, and **no space before it**: `Carregando…`,
  `Selecionar…`. Project convention across every domain.
- En dash **`–`** for ranges (`14h–15h`).
- **No em dash `—`.** The English source has almost none, and an introduced one reads
  as machine-made. Use commas, colons, parentheses or full stops instead. Where the
  msgid itself has a dash, keep the msgid's character in the same position: the
  subject-line separator `"Booking request: %{name} - %{date}"` is
  `"Pedido de agendamento: %{name} - %{date}"`. The one exception is a greeting run into
  a sentence with a hyphen (`"Hi %{name} - our appointment…"`): Portuguese sets the
  vocative off with a comma and starts a new sentence, `"Olá, %{name}. Nosso
  compromisso…"`.
- Lowercase after a colon inside a sentence or subject: `"Lembrete: nossa reunião…"`.
- Brazilian quotes are the **curly double** `“…”` (U+201C / U+201D). **Not** the
  guillemets `«…»`, which are European Portuguese and would mark the translation as
  foreign on sight.
- **Decimal comma**: `"0.0 and 1.0"` → `"0,0 e 1,0"`. Thousands separator is `.`
  (`1.500`), and currency is `R$ 1.234,56`, with a space after the sign: `R$ 1.500`,
  `US$ 10`, `€ 12,95`. Percentages take no space: `0,5%`.
- `ex.:` for "e.g."; `p. ex.` is European. `etc.` keeps its period.
- **24-hour clock.** Brazil does not use AM/PM. `"3:00 PM"` → `"15:00"`, and in running
  prose `15h`.
- Dates are **day-first**: `15/09/2026`, and in prose `15 de setembro de 2026`.
  Month names are **lowercase** in Portuguese: `setembro`, never `Setembro`.
- Weekday names are lowercase too: `segunda-feira`, `terça-feira`, `sábado`, `domingo`.

---

## 5. PLURALS

`pt` is `nplurals=2; plural=(n != 1);`, the same split as German and French.

```
msgstr[0]  →  n == 1 only
msgstr[1]  →  everything else, INCLUDING zero
```

Zero taking the plural is what Brazilians actually write: *0 reuniões*, *0 itens*,
not *0 reunião*. So the natural singular and the natural plural go straight in, with
nothing to work around:

```po
msgid "%{count} booking"
msgid_plural "%{count} bookings"
msgstr[0] "%{count} agendamento"
msgstr[1] "%{count} agendamentos"
```

> **Worth knowing if this locale is ever renamed `pt_BR`.** Expo's table gives the
> two tags different rules: `pt` is `n != 1`, but `pt_BR` is `n > 1`, which puts
> zero in `msgstr[0]` and would render *0 reunião*. Renaming the directory would
> silently change what 63 entries print at zero. See §8.

Both forms must be filled. Placeholders present in a form must appear in that form.

## 6. TONE BY REGISTER

- **Marketing**: warm, direct, confident. Brazilian marketing Portuguese is *less*
  formal than the English, not more; resist the pull toward bureaucratic Portuguese
  ("realizar", "efetuar", "possuir"; say "fazer", "ter"). Rephrase idioms instead of
  calquing: `"stop the back-and-forth and start booking"` → **"Chega de e-mail vai,
  e-mail vem. Agende de uma vez."** Headlines must land as headlines.
- **Dashboard / admin UI**: terse, functional. Buttons are imperative verbs (Salvar,
  Excluir, Remarcar) or bare nouns. Toggle states are adjectives (Ativado/Desativado).
  System feedback is clean declarative: **"Não foi possível atualizar a configuração."**
  This impersonal construction is the Brazilian product idiom for failure and avoids
  both blame and gender. No filler, no exclamation marks except genuine success.
  For a refusal, *"Cannot cancel…"* is **"Não é possível cancelar…"**, never the
  colloquial *"Não dá para…"*. *"Too many X attempts"* is **"Muitas tentativas de X."**,
  not the calque *"Tentativas de X demais"*.
- **People of unknown gender after a name.** Put the name in object position rather
  than give it a participle: *"%{name} was told"* → **"avisamos %{name}"**, *"%{name}
  is told"* → **"%{name} recebe um aviso"**, *"you're refunded"* → **"você recebe o
  reembolso"**. The same goes for the reader: **"Tudo certo para entrar?"**, not
  *"Pronto para entrar?"*.
- **Amounts take singular agreement**: *"%{amount} devolvido"*, *"%{amount} do seu
  pagamento foi reembolsado"*, as with *"%{amount} pago"*.
- **Transactional email**: polite, clear, human. Greeting **"Olá %{name},"**.
  **Unlike German, Portuguese capitalises the sentence after the comma**: `"Olá Ana,"`
  then `"Sua reunião foi confirmada."` Keep the capital; the msgid's capital is right.
  Sign-off `"Best,"` → **"Abraço,"** for warm mail, **"Atenciosamente,"** where the
  English is neutral-formal. Apologies plain: **"Desculpe pelo transtorno."**
- **Booking flow (public)**: friendly and guiding; this reader has never heard of
  Tymeslot. `"Please pick a date to see available times"` → **"Escolha uma data para
  ver os horários disponíveis"**. Success is upbeat: **"Reunião confirmada!"**

---

## 7. FALSE FRIENDS AND EUROPEAN PORTUGUESE

Every word in the left column is correct Portuguese and wrong here. These are the
markers a Brazilian reader notices in the first three seconds.

| European / wrong | Brazilian |
|---|---|
| utilizador | **usuário** |
| ficheiro | **arquivo** |
| guardar (a file) | **salvar** |
| apagar (as a UI **button label** on a record) | **Excluir**; in running prose, *apagar este e-mail* is fine Brazilian |
| palavra-passe | **senha** |
| ecrã | **tela** |
| equipa | **equipe** |
| telemóvel | **celular** |
| caducar (a request lapses) | **expirar** (*caducar* is legal register, and European in an interface) |
| peço desculpa | **peço desculpas** |
| correio eletrónico | **e-mail** |
| hiperligação | **link** |
| autenticação de dois fatores | fine, but prefer **verificação em duas etapas** (Google's pt-BR) |
| registar | **cadastrar** / **registrar** |
| definições | **configurações** |
| separador (tab) | **aba** |
| carregar (a button) | **clicar** |
| a gestão | **o gerenciamento** |
| endereço eletrónico | **endereço de e-mail** |

### The markers a Brazilian notices first are grammatical, not lexical

A word list catches *ficheiro*. It does not catch the thing that actually makes a
Brazilian reader say *"isto é português de Portugal"*. These do:

**No article before a possessive.** This is the big one.

| European / formal | Brazilian product copy |
|---|---|
| Confira **o seu** e-mail | Confira **seu** e-mail |
| Digite **a sua** senha | Digite **sua** senha |
| **A sua** reunião foi cancelada. | **Sua** reunião foi cancelada. |

Brazilian formal grammar allows both, which is exactly why a catalogue drifts into
mixing them, and the mix is what reads as foreign. So the rule is absolute: **drop
the bare article.** Three places it stays, because Brazilian keeps it too:

- **contracted with a preposition**: *na sua página*, *do seu calendário*,
  *pela sua conta*. These are Brazilian.
- **after a quantifier**: *todos **os** seus eventos*, *todas **as** suas
  integrações*. Dropping it here is colloquial, not correct.
- when the possessive is **pronominal**, standing alone: *a sua* in *"a minha e a
  sua"*. Rare in UI.

**Gerund, never *estar a*.** *Está carregando*, never *está a carregar*. The single
strongest European marker. (This catalogue has none.)

**Você, never *tu*.** Already §1; listed here because it is the second-strongest.

A first draft of this catalogue had **279** article-plus-possessive constructions
against 455 without: a 38% mix, inside one product. That is the defect, and it is
the kind a generic machine translation produces: grammatical, and wrong for the
reader. All 279 were removed before submission.

Spelling: post-1990 orthographic agreement, Brazilian variant: `ação`, `direção`,
`econômico` (circumflex, not `económico`), `fato` (not `facto`), `registro` (not
`registo`).

---

## 8. WHY `pt` AND NOT `pt_BR`, THOUGH THE TEXT IS BRAZILIAN

The vocabulary in §7 is Brazilian and the guide makes no apology for it. So the
obvious directory name is `pt_BR`. It is not, and the reason is in the code rather
than in the language.

**`LocalePlug` cannot reach a region tag.** Every locale source (the `?locale=`
param, the session, and the `Accept-Language` header) funnels through
`normalize_locale/1`, which ends with:

```elixir
|> String.replace(~r/[^a-z0-9\-]/, "")   # the underscore in "pt_BR" is deleted
|> String.split("-")                     # "pt-BR" becomes ["pt", "BR"]
|> List.first()                          # ... and only "pt" survives
```

So a Brazilian visitor whose browser asks for `pt-BR` is matched against `"pt"`, and
`?locale=pt_BR` is mangled to `"ptbr"`. Registering the locale as `pt_BR` would put
Portuguese in the language switcher and then **never apply it**: the exact failure
`TRANSLATING.md` calls out: *"the alternative is shipping a language switcher that
quietly serves English."*

This is also why all five existing locales are bare two-letter tags. Nothing else
can currently work.

Two consequences, both deliberate:

- The catalogue is named for the language and labelled for the readership:
  `config :tymeslot, :locales` carries `%{code: "pt", name: "Português (Brasil)"}`,
  so a European Portuguese reader sees what they are getting before they pick it.
- The plural rule is `n != 1` rather than `n > 1` (§5). For Brazilian Portuguese this
  is the better of the two anyway: zero belongs in the plural.

**If you would rather have proper region tags**, the change is in `normalize_locale/1`,
not here: keep the full tag when it is supported and fall back to the language subtag
otherwise. That is a behaviour change to locale resolution for every existing locale,
which is why it is not bundled with a translation. Renaming this directory without
that fix produces a language nobody can select.

## 9. ONE-LINE SUMMARY

Informal **você**, never *tu* or *o senhor*; rewrite around grammatical gender rather
than picking one. **No article before a possessive** (*seu e-mail*, not *o seu e-mail*). **reunião** (the booked meeting) · **agendamento** (booking) ·
**tipo de reunião** · **horário** (slot) · **folga** (buffer) · **anfitrião** (host) ·
**participante** (attendee) · **convidado** (guest/invitee) · **compromisso**
(appointment). Keep **Tymeslot / brand names / env vars / `%{…}`** verbatim. Use `“…”`,
`–` for ranges, no `—` (keep the msgid's ` - ` where it has one), `…`, decimal comma, 24-hour clock, day-first dates, lowercase month names.
`msgstr[0]` is one only; zero takes `msgstr[1]`. Never drop or invent a placeholder.
