# Custom email senders

Users can send their scheduling emails from their own email server (an SMTP account they already have), or through a Google or Microsoft account they connect, instead of the platform mailer, so that guests see mail from the organiser's own address. Each user sets this up under dashboard **Profile > Email sending**. This guide is for the people who run the instance.

## Switching it on

The feature is off by default. An instance admin turns it on with **Let users send booking emails from their own email server** on the admin panel's Email tab. The change takes effect immediately, without a restart. While it is off, users cannot set it up or send through it. A user who already saved settings sees only those, with the options to switch them off or delete them; everyone else sees nothing of it. The same holds for a user the feature checker below does not grant it to.

The `CUSTOM_SENDER_ENABLED` environment variable pins the setting instead: `true`, `1` or `yes` turns it on and `false`, `0` or `no` turns it off, in any case. The admin panel then shows the setting greyed out and names the variable. Any other value is logged at boot and leaves the admin panel in charge. The Docker and Railway images do not set it.

An application that embeds Tymeslot can narrow the feature further for individual users through `Tymeslot.Features` (the `:custom_sender` feature). The default checker grants it to everyone while the instance setting is on.

### Google accounts

Sending through Google is a setting of its own, also off by default: **Let users send through their Google account**, below the first one, or `CUSTOM_SENDER_GOOGLE_ENABLED` with the same values and the same pinning. It needs custom sending switched on and the Google app that Google Calendar, Google Meet and Google sign-in use (`GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`, `GOOGLE_STATE_SECRET`); without those, users are not offered it. Before you switch it on, prepare that app, as described in [Google OAuth Setup](../README-Docker.md#google-oauth-setup):

- enable the Gmail API
- add the redirect URI `https://your-domain.com/auth/google/sending/callback`
- add the scope `https://www.googleapis.com/auth/gmail.send` to the consent screen

Google treats that scope as sensitive. If everyone who connects belongs to your own Google Workspace organisation, set the app's audience to **Internal** and nothing more is needed. An **External** app has to pass Google's verification for the scope: until then users see a warning that Google has not verified the app, and at most 100 people can ever connect. Google asks for a reason for the scope, a privacy policy covering how you use the access, and a video of a user connecting and sending; the review takes a couple of weeks and is not guaranteed to succeed. While an app is in **Testing**, only its listed test users can connect, and each connection ends after seven days.

A Google Workspace administrator can block apps for their organisation, whose users then cannot connect.

### Microsoft accounts

Sending through Microsoft is a separate setting, also off by default: **Let users send through their Microsoft account**, below the first one, or `CUSTOM_SENDER_MICROSOFT_ENABLED` with the same values and the same pinning. It needs custom sending switched on and the Microsoft app that Outlook Calendar and Teams use (`OUTLOOK_CLIENT_ID`, `OUTLOOK_CLIENT_SECRET`, `OUTLOOK_STATE_SECRET`); without those, users are not offered it. Before you switch it on, add two things to that app, as described in [Microsoft OAuth Setup](../README-Docker.md#microsoft-oauth-setup-outlook-calendar--teams):

- the redirect URI `https://your-domain.com/auth/outlook/sending/callback`
- the delegated Microsoft Graph permission `Mail.Send`

An organisation can require an administrator to approve the app before its users can connect. Microsoft labels an app without publisher verification as unverified on the consent page, and some organisations refuse such apps altogether; verifying the publisher is free but needs a Microsoft partner account.

### What users are offered

With either of these on, users choose between **SMTP server** and the accounts you offer in their settings. While an account's setting is off, connected accounts of that kind are kept and their owners' mail goes through the platform mailer.

## Network requirement

Sending through a connected account needs only outbound HTTPS: to `oauth2.googleapis.com` and `gmail.googleapis.com` for Google, and to `login.microsoftonline.com` and `graph.microsoft.com` for Microsoft. The rest of this section is about SMTP.

The instance must be able to open outbound connections to ports 465 and 587. Many hosting providers block outbound SMTP by default, and a blocked port shows up as every user's connection test failing. Check this before you enable the feature.

Users can only choose port 465 (implicit TLS) or port 587 (required STARTTLS). Tymeslot verifies the server's certificate, requires authentication, and refuses private or local addresses and any other port.

## What goes through the user's own sender

| Mail | Sender |
| --- | --- |
| Booking confirmations, reminders, cancellations, rescheduling, approvals, email verification links, booking series, guest invitations, group seats and other booking notices | The booking's organiser, for every recipient copy including the organiser's own |
| Poll invitations, voting links, reminders, results and nudges | The poll's host |
| Dashboard calendar invitations, updates and cancellations | The event's owner |
| Refund notices for a customer's booking payment | The host who took the payment |
| Account, security, onboarding and administration mail | Platform mailer |
| Calendar and integration alerts | Platform mailer |
| Payment-provider account, payout and dispute notices | Platform mailer |

A recipient's own settings never choose the sender. Reply-To still reaches the other party, and calendar attachments keep their organiser, UID and sequence. A user without a working custom sender uses the platform mailer for everything.

## What users see

- **Acknowledgement.** The first time a user switches custom sending on, they must read and confirm a short notice: a message rejected by their provider is not resent from the platform address, a successful test proves acceptance rather than inbox delivery, and their provider's sending limits apply. Setup appears only after they continue.
- **Test and save.** A user enters their host, username, password (or app password), and From address and name, then chooses **Test and save**. The test sends a message to their own verified account email. A pass saves and activates the identity; a failure keeps whatever was saved before. A test is limited to five attempts per owner every ten minutes.
- **Connecting an account.** The user chooses **Connect Google account** or **Connect Microsoft account**, picks an account on the provider's page and allows Tymeslot to send email as it. Tymeslot asks for nothing else but the account's name and address, and cannot read its mail. It then sends the same test message, and a pass saves the account, switched on, in place of any saved SMTP settings. Email is sent from the account's primary address under its own name, and appears among its sent messages. The connection is separate from a calendar connection to the same account: disconnecting one leaves the other working.
- **No fallback.** If an enabled sender fails (wrong password, a provider block, a timeout), their mail is not silently rerouted through the platform mailer. Delivery retries, and the dashboard shows the identity as needing attention. While Google or Microsoft is down, email from connected accounts waits for about an hour. When they refuse your OAuth app, because its client secret has expired for instance, it waits for up to a day and a half and goes out by itself once you have replaced the secret; the admin error report names the refusal. An email that no longer holds by then is not sent: a confirmation of a booking that was cancelled, sent back for approval or is over by then, a cancellation of a meeting that is over, or a reminder, request or poll invitation whose time has passed. A cancellation of a meeting still ahead does go out.
- **Failing notice.** The first time a working sender starts failing, the owner is emailed from the platform mailer, at most once every 24 hours.
- **Confirming identity.** Setting a sender up, changing its server, login or From address, connecting an account, and switching a sender on need a sign-in or identity confirmation within the last 15 minutes. Otherwise the user is asked to confirm it's them first. Editing the From name, switching off and deleting need none.
- **Change notice.** The owner is emailed from the platform mailer whenever their sender is changed, switched off or deleted, naming the kind of change and when but never the credentials. That is how an owner learns of a change made from a session that was not theirs. Setting a sender up, or saving a switched-off one, holds its notice for a minute, so that switching it on as part of the same setup sends one email rather than two.
- **Switching it off.** Turning the instance setting off sends all scheduling mail through the platform mailer from the next send. Saved settings and encrypted credentials are kept, so turning it back on restores each user's enabled identity as it was. A send already in progress may finish with the identity it chose.

## Provider notes

- **Gmail** does not accept the account password over SMTP. The user needs two-step verification switched on and an app password created for Tymeslot. Connecting the account, where the instance offers it, needs neither.
- **Outlook.com, Hotmail and Live** addresses cannot be used over SMTP: Microsoft stopped accepting password sign-in for it in September 2024. Their users connect the account instead, where the instance offers it.
- **Microsoft 365** tenants can disable SMTP authentication, and Microsoft has been retiring password-based SMTP authentication for Exchange Online. Connecting the account works without it.
- **A connected Google account** stops sending when its owner removes Tymeslot from the account's connections or changes their password, or an administrator ends the access. The owner is then emailed and asked to connect the account again. Google also ends an access left unused for six months, which the daily job described below prevents.
- **Google keeps one permission per account and app**, whatever it was given for. When a user disconnects a Google account from sending, Tymeslot withdraws the permission at Google unless a calendar, Google Meet or another user's sending still relies on it. A user who removes Tymeslot on Google's side ends all of them at once.
- **A connected Microsoft account** stops sending when its owner withdraws Tymeslot's access, or an administrator or a password change ends it. The owner is then emailed and asked to connect the account again. Microsoft also ends an access left unused for 90 days, so a daily job renews that of every connected account that has sent nothing for 30 days, switched on or off.

A successful test means the relay or the provider accepted the message. It does not prove inbox delivery or correct SPF, DKIM and DMARC records on the user's domain.

## Credentials

The SMTP username and password are encrypted at rest with the same keyring as other stored credentials (AES-256-GCM, see `DATA_ENCRYPTION_KEY` and `DATA_ENCRYPTION_KEYS` in `.env.example`), and are bound to their owner and to the server's host and port, so a copied value does not decrypt under another account, and a server address changed directly in the database cannot reuse them. A connected account's access and refresh tokens are encrypted the same way, bound to their owner and to that account. Credentials never appear in job arguments, page markup or logs, and are deleted with the account or when the user deletes their identity.

To rotate the encryption key, follow [Rotating the data key](../README-Docker.md#rotating-the-data-key). Keep the old key until the re-encryption sweep confirms that nothing still depends on it: a credential encrypted under a lost key cannot be recovered, and its owner has to enter it again.

## Incident response

If stored credentials may have been exposed (a leaked backup, a compromised key, a suspected breach):

1. Switch the setting off on the admin panel (or set `CUSTOM_SENDER_ENABLED=false` and restart), so that no custom connection is opened while you work.
2. Purge every stored credential on the running server:

   ```sh
   bin/tymeslot rpc 'Tymeslot.Release.purge_custom_sender_credentials()'
   ```

   Use `rpc`, never `eval`: the purge needs the live node's database connection and job queue, and under `eval` it refuses with "needs the running node".
3. If the encryption key itself is suspected, rotate it as described above.

For each identity that still holds credentials, the purge disables it, deletes the encrypted username and password and the record of its last successful test, and invalidates the old identity, so no send that starts after the purge can load the credentials. A send that had already loaded them keeps them in memory until its send deadline (20 seconds by default), so it can still authenticate once; changing the password on the mail server is what closes that window. It emails the owner that the operator removed their credentials and asks them to change their email password or app password before setting up again. The host, port and From values stay filled in, so the owner only enters new credentials and runs **Test and save**. For a connected Microsoft account it deletes the stored tokens, and the email asks the owner to remove Tymeslot from the apps that can access the account before connecting it again.

For a connected Google account it first asks Google to withdraw the access, so that a leaked token stops working, and then deletes the tokens. Google withdraws everything Tymeslot was given for that Google account, so calendars and Google Meet connected through it stop working as well, including those of any other user on the same Google account. The email tells the owner to reconnect them. Tymeslot notices the lost calendar and Google Meet connections itself and asks their owners to reconnect.

Identities are processed in batches of 500, each committed together with its owners' emails, so nobody is purged without being told. The command prints the counts, for example `custom sender identities purged: 42, owners notified: 42, Google access withdrawn: 7, not withdrawn: 0`, and logs them. An access that could not be withdrawn, because Google could not be reached or the token could no longer be read, is logged as an error with its owner's id; its tokens are deleted all the same, so only the owner can still withdraw it, under the connections of their Google account. It is safe to run again: identities already purged are skipped and not emailed twice, and if a run stops partway the earlier batches stay purged. To rehearse on a copy of the database, pass `notify: false`, which emails nobody and withdraws nothing at Google. A copy holds the same tokens as the original, so never rehearse without it:

```sh
bin/tymeslot rpc 'Tymeslot.Release.purge_custom_sender_credentials(notify: false)'
```

Purging cannot revoke SMTP credentials at the owners' mail providers, nor withdraw the access a user gave at Microsoft, which is why the email asks them to do it. If the Microsoft app's own client secret may have been exposed, replace it in the Microsoft Entra admin centre too, then set `OUTLOOK_CLIENT_SECRET` to the new value and restart Tymeslot: until then no connected account can renew its access, nor can Outlook calendars. The same goes for the Google app's client secret: replace it in the Google Cloud console and set `GOOGLE_CLIENT_SECRET`.

## Limits

Each owner has ten connection slots over SMTP, four through Microsoft (which serves no more at once for one mailbox) or two through Google (which limits how fast one account may send), shared by their sending and their connection tests, and each owner's sender has its own circuit breaker, so one broken account does not hold back another even on the same relay. An email that finds no slot free waits for one, up to several hours, so a very large group meeting takes a while: a thousand seats need about 40 minutes through Google at the usual few seconds an email. Both are node-local: with several nodes each keeps its own slots and breakers, and a restart forgets them. Test-attempt counters are node-local too. A deployment that needs strict limits across nodes needs coordination of its own.
