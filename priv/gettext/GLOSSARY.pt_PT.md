# Tymeslot: European Portuguese (`pt_PT`) Translation Style Guide & Termbase

Authoritative for the `pt_PT` catalogues. It is a delta over `GLOSSARY.pt.md` (Brazilian
Portuguese): the placeholder, markup, typography, plural and do-not-translate rules in
§3-§5 of that guide apply here unchanged. Where this guide and a msgstr disagree, **this
guide wins**.

Why a second Portuguese catalogue at all: the `pt` catalogue is written for Brazil
(`usuário`, `arquivo`, `celular`). A reader in Portugal, Angola, Mozambique or Cape Verde
meets those words in the first three seconds. This catalogue is the European norm.

---

## 1. REGISTER

**No "você" as a grammatical subject, and no "tu".** European Portuguese treats "você" as
distant or even curt, and "tu" as too familiar for a product. Product copy addresses the
reader by:

- the **infinitive or imperative in the third person**: *Introduza o seu e-mail*,
  *Confirme a marcação*, *Escolha uma data*;
- the **possessive with its article**: *o seu calendário*, *a sua conta* (the article is
  required in European Portuguese; Brazilian drops it);
- an **impersonal construction**: *Não foi possível guardar as alterações.*

Never write *você*, *te*, *teu*, *tua*. Never write *tu* verb forms.

**Gender.** Tymeslot never knows the reader's gender. Rewrite around inflected adjectives
and participles (*Bem-vindo* becomes *Boas-vindas*; *Convite para si*, not *Foi convidado*).
Prefer gender-free nouns for people: *participante*, *cliente*, *pessoa*, *responsável*.
After a preposition use **"si"**: *para si*, *consigo*.

**Progressive.** Use **"a" + infinitive**: *A carregar…*, *A guardar…*, *Está a ligar*.
Never the gerund (*carregando*, *guardando*): that is the strongest Brazilian marker.

**Pronoun placement.** Enclisis after the verb in affirmative main clauses
(*Envia-se*, *Guarde-o*); proclisis after negation, "que", "já", "também" (*Não se ligou*,
*que lhe enviámos*). First person plural past carries the accent: **enviámos**, **ligámos**,
**criámos** (not *enviamos* in the past).

## 2. SPELLING

Post-1990 orthographic agreement (AO90), as official in Portugal:
use the forms Portugal's AO90 keeps: **facto**, **contacto**, **receção**, **objetivo**,
**ativo**, **ação**, **atual**, **exato**, **afetar**, **eletrónico**, **económico**, **registo**,
**projeto**, **direção**, **setor**. Not the Brazilian *fato*, *registro*, *econômico*.
Months and weekdays are lowercase inside a sentence. Sentence case for buttons and titles,
as in the source.

## 3. TERMBASE: BRAZILIAN `pt` → EUROPEAN `pt-PT`

| English | `pt` (do not use) | `pt-PT` |
|---|---|---|
| user | usuário | **utilizador** |
| file | arquivo | **ficheiro** |
| save | salvar | **guardar** |
| delete (button) | Excluir | **Eliminar** (prose: apagar) |
| password | senha | **palavra-passe** |
| screen | tela | **ecrã** |
| team | equipe | **equipa** |
| mobile phone | celular | **telemóvel** |
| expire | expirar | **expirar** (a request lapsing: **caducar**) |
| link | link | **ligação** (a clickable URL: **ligação**; the word "link" only in code-like context) |
| email (address) | e-mail / endereço de e-mail | **e-mail** / **endereço de e-mail** (keep) |
| settings | configurações | **definições** |
| tab | aba | **separador** |
| click | clicar | **clicar** / **carregar** for a physical button; use **clicar** |
| register / sign up | cadastrar | **registar** |
| sign in / log in | entrar / fazer login | **iniciar sessão** |
| sign out | sair / fazer logout | **terminar sessão** |
| management | gerenciamento | **gestão** |
| manage | gerenciar | **gerir** |
| booking (an appointment) | agendamento | **marcação** (plural **marcações**) |
| to book / schedule | agendar | **marcar** |
| appointment / meeting | reunião / compromisso | **reunião** (keep) |
| meeting type | tipo de reunião | **tipo de reunião** |
| availability | disponibilidade | **disponibilidade** |
| time zone | fuso horário | **fuso horário** |
| calendar | calendário | **calendário** |
| two-factor authentication | verificação em duas etapas | **autenticação de dois fatores** |
| template | modelo | **modelo** |
| dashboard | painel | **painel** |
| notification | notificação | **notificação** |
| invoice | fatura | **fatura** |
| payment | pagamento | **pagamento** |
| refund | reembolso | **reembolso** |
| attendee / guest | participante / convidado | **participante** / **convidado** (gender-free first) |
| host | anfitrião | **anfitrião** (gender-free: **organizador** only if the msgid says so) |
| waiting room | sala de espera | **sala de espera** |
| device | dispositivo | **dispositivo** |
| webhook | webhook | **webhook** |
| upload / download | enviar / baixar | **carregar** (upload) / **transferir** (download) |
| attachment | anexo | **anexo** |
| subscribe | assinar | **subscrever** |
| subscription | assinatura | **subscrição** |
| time (hour:minute) | horário | **horário** (keep); "local time" **hora local** |
| image | imagem | **imagem** |
| reminder | lembrete | **lembrete** |
| cancel (a booking) | cancelar | **cancelar** |
| reschedule | reagendar | **remarcar** |
| form field | campo | **campo** |

If a term is not listed, use the standard European Portuguese form a software product in
Portugal would use (Microsoft pt-PT, Google pt-PT and the Portuguese government's
`gov.pt` are the references), not the `pt` catalogue's Brazilian form.

## 4. DATES, TIME, NUMBERS, CURRENCY

- 24-hour clock: **14:30**. Date text: **5 de fevereiro de 2026**; short **5 fev**;
  weekday names lowercase: **quinta-feira**.
- Decimal separator is a comma; thousands use a **non-breaking space** (U+00A0), not a
  full stop: **1 234,50**.
- Currency symbol follows the figure with a space: **10,00 €**. Dollar: **US$** only if the
  code already uses it; the euro is the home currency.
- Placeholders such as `%{on_date}` hold a bare date: translate the preposition around it
  (*em %{on_date}*, *até %{until_date}*), exactly as the Italian/German guidance says.

## 5. WHAT DOES NOT CHANGE

Brand, provider and product names stay verbatim (Tymeslot, Google Meet, Zoom, Stripe,
Outlook, Teams, MiroTalk, Nextcloud Talk, Jitsi, kMeet, reCAPTCHA, …). `%{placeholders}`
byte-exact. Markup (`<strong>`, `&`, `•`, `✓`, emoji) verbatim. No `#{}` interpolation.
Plurals: `nplurals=2; plural=(n != 1);` (as European Portuguese: **0 takes the plural**:
*0 horas*; one form per `msgstr[n]`). No `#, fuzzy` entry may remain.

## 6. REGIONAL SCOPE

This is the Portuguese of Portugal. It is also broadly acceptable in Angola, Mozambique
and Cape Verde; no regional vocabulary of those countries is used.

## 7. ONE-LINE SUMMARY

European Portuguese, AO90 spelling, third-person imperative or infinitive (never "você" or
"tu"), possessive with its article, "a + infinitive" not the gerund, *utilizador / ficheiro /
guardar / palavra-passe / ecrã / equipa / telemóvel / marcação / definições / separador*.
