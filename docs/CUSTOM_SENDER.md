# Custom email senders

Users can send their scheduling emails from their own email server (an SMTP account they already have) instead of the platform mailer, so that guests see mail from the organiser's own address. Each user sets this up under dashboard **Profile > Email sending**. This guide is for the people who run the instance.

## Switching it on

The feature is off by default. An instance admin turns it on with **Let users send booking emails from their own email server** on the admin panel's Email tab. The change takes effect immediately, without a restart. While it is off, users cannot set it up or send through it. A user who already saved settings sees only those, with the options to switch them off or delete them; everyone else sees nothing of it. The same holds for a user the feature checker below does not grant it to.

The `CUSTOM_SENDER_ENABLED` environment variable pins the setting instead: `true`, `1` or `yes` turns it on and `false`, `0` or `no` turns it off, in any case. The admin panel then shows the setting greyed out and names the variable. Any other value is logged at boot and leaves the admin panel in charge. The Docker and Railway images do not set it.

An application that embeds Tymeslot can narrow the feature further for individual users through `Tymeslot.Features` (the `:custom_sender` feature). The default checker grants it to everyone while the instance setting is on.

## Network requirement

The instance must be able to open outbound connections to ports 465 and 587. Many hosting providers block outbound SMTP by default, and a blocked port shows up as every user's connection test failing. Check this before you enable the feature.

Users can only choose port 465 (implicit TLS) or port 587 (required STARTTLS). Tymeslot verifies the server's certificate, requires authentication, and refuses private or local addresses and any other port.

## What goes through the user's server

| Mail | Sender |
| --- | --- |
| Booking confirmations, reminders, cancellations, rescheduling, approvals, email verification links, booking series, guest invitations, group seats and other booking notices | The booking's organiser, for every recipient copy including the organiser's own |
| Poll invitations, voting links, reminders, results and nudges | The poll's host |
| Dashboard calendar invitations, updates and cancellations | The event's owner |
| Refund notices for a customer's booking payment | The host who took the payment |
| Account, security, onboarding and administration mail | Platform mailer |
| Calendar and integration alerts | Platform mailer |
| Payment-provider account, payout and dispute notices, and platform subscription mail | Platform mailer |

A recipient's own settings never choose the sender. Reply-To still reaches the other party, and calendar attachments keep their organiser, UID and sequence. A user without a working custom sender uses the platform mailer for everything.

## What users see

- **Acknowledgement.** The first time a user switches custom sending on, they must read and confirm a short notice: a message rejected by their provider is not resent from the platform address, a successful test proves acceptance rather than inbox delivery, and their provider's sending limits apply. Setup appears only after they continue.
- **Test and save.** A user enters their host, username, password (or app password), and From address and name, then chooses **Test and save**. The test sends a message to their own verified account email. A pass saves and activates the identity; a failure keeps whatever was saved before. A test is limited to five attempts per owner every ten minutes.
- **No fallback.** If an enabled sender fails (wrong password, a provider block, a timeout), their mail is not silently rerouted through the platform mailer. Delivery retries, and the dashboard shows the identity as needing attention.
- **Failing notice.** The first time a working sender starts failing, the owner is emailed from the platform mailer, at most once every 24 hours.
- **Confirming identity.** Setting a sender up, changing its server, login or From address, and switching it on need a sign-in or identity confirmation within the last 15 minutes. Otherwise the user is asked to confirm it's them first. Editing the From name, switching off and deleting need none.
- **Change notice.** The owner is emailed from the platform mailer whenever their sender is changed, switched off or deleted, naming the kind of change and when but never the credentials. That is how an owner learns of a change made from a session that was not theirs. Setting a sender up, or saving a switched-off one, holds its notice for a minute, so that switching it on as part of the same setup sends one email rather than two.
- **Switching it off.** Turning the instance setting off sends all scheduling mail through the platform mailer from the next send. Saved settings and encrypted credentials are kept, so turning it back on restores each user's enabled identity as it was. A send already in progress may finish with the identity it chose.

## Provider notes

- **Gmail** does not accept the account password. The user needs two-step verification switched on and an app password created for Tymeslot.
- **Outlook.com, Hotmail and Live** addresses cannot be used: Microsoft stopped accepting password sign-in for their SMTP in September 2024, and they accept only OAuth, which this method does not support.
- **Microsoft 365** tenants can disable SMTP authentication, and Microsoft has been retiring password-based SMTP authentication for Exchange Online. Many Microsoft 365 users therefore cannot use this method. Connecting such accounts directly is on the roadmap, with no date promised. SMTP OAuth is not supported.

A successful test means the relay accepted the message. It does not prove inbox delivery or correct SPF, DKIM and DMARC records on the user's domain.

## Credentials

The SMTP username and password are encrypted at rest with the same keyring as other stored credentials (AES-256-GCM, see `DATA_ENCRYPTION_KEY` and `DATA_ENCRYPTION_KEYS` in `.env.example`), and are bound to their owner and to the server's host and port, so a copied value does not decrypt under another account, and a server address changed directly in the database cannot reuse them. Credentials never appear in job arguments, page markup or logs, and are deleted with the account or when the user deletes their identity.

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

For each identity that still holds credentials, the purge disables it, deletes the encrypted username and password and the record of its last successful test, and invalidates the old identity, so no send that starts after the purge can load the credentials. A send that had already loaded them keeps them in memory until its send deadline (20 seconds by default), so it can still authenticate once; changing the password on the mail server is what closes that window. It emails the owner that the operator removed their credentials and asks them to change their email password or app password before setting up again. The host, port and From values stay filled in, so the owner only enters new credentials and runs **Test and save**.

Identities are processed in batches of 500, each committed together with its owners' emails, so nobody is purged without being told. The command prints the counts, for example `custom sender identities purged: 42, owners notified: 42`, and logs them. It is safe to run again: identities already purged are skipped and not emailed twice, and if a run stops partway the earlier batches stay purged. To rehearse on a copy of the database without emailing anyone, pass `notify: false`:

```sh
bin/tymeslot rpc 'Tymeslot.Release.purge_custom_sender_credentials(notify: false)'
```

Purging cannot revoke credentials at the owners' mail providers, which is why the email asks them to change their password.

## Limits

Each owner has ten connection slots shared by their sending and their connection tests, and each owner's sender has its own circuit breaker, so one broken account does not hold back another even on the same relay. Both are node-local: with several nodes each keeps its own slots and breakers, and a restart forgets them. Test-attempt counters are node-local too. A deployment that needs strict limits across nodes needs coordination of its own.
