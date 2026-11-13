# Per user SMTP

Each user can configure one secure SMTP identity for scheduling notifications
under dashboard **Profile > Email sending**.

## Deployment opt in

An instance admin switches the feature on or off for every user with **Let users send booking emails from their own email server** under Admin > Email. It is off by default, and a change takes effect immediately, without a restart.

The `CUSTOM_SENDER_ENABLED` environment variable fixes the setting instead: `true`, `1` or `yes` turns it on and `false`, `0` or `no` turns it off, in any case. The admin page then shows the setting greyed out and names the variable. Any other value is logged at boot and leaves the admin page in charge. The Docker and Railway images do not set it.

On top of the instance setting, each user must be granted the `:custom_sender` feature by the configured feature access checker. The default checker grants it to everyone while the instance setting is on; an embedding application may restrict it to some users.

The setting guards testing, activation, scheduling routing and the transport boundary. Off means invisible: the dashboard controls are hidden, scheduling email uses the platform sender, and no user SMTP connection is opened. Saved identities are kept, so switching the setting back on restores each user's enabled identity as it was. The platform mailer and account recovery mail retain their deployment settings.

## Message coverage

Booking confirmations, reminders, cancellations, rescheduling, approvals and
outcomes, guest invitations, group seats, registration-close notices and booking
end-change notices use the organizer's enabled identity. Every recipient copy,
including the organizer's own copy, uses that organizer's account. A recipient's
SMTP settings never select the sender. Reply-To continues to reach the other
booking party when appropriate; calendar attachments retain their UID, sequence,
actual organizer address and existing RSVP behavior.

Poll invitations, personal voting links, vote receipts, deadline reminders,
new-time and cancellation notices, host nudges and vote digests use the poll
host's identity. Dashboard calendar invitations, updates and cancellations
use the event owner's identity, including recurring-event snapshots. Their
calendar attachments retain the actual organizer, UID, sequence and iTIP method.
Booking refund notices use the payment's saved host ID, even if the meeting
has been deleted. Receipts and payment-related booking outcomes included in
booking confirmations and cancellations use the same booking policy.

Without an enabled custom identity, scheduling email uses the platform sender.
Account, security, administration, integration-health and external calendar
alerts remain platform messages. Stripe account restrictions, payout and dispute
notices, deployment-configured subscription billing and refund notices also
retain the platform sender. A customer's booking refund is distinct from a
platform subscription refund.

The delivery entry points are classified explicitly:

| Entry point | Sender source |
| --- | --- |
| `AppointmentEmails`, booking notices in `CalendarEmails` | Booking organizer ID |
| `PollEmails` (all eight message families) | Poll host ID, including cancellation snapshots |
| `CalendarEmails.send_calendar_invitation/2` and `send_event_update_notification/2` | Calendar event owner ID from trusted job details |
| `SendBookingPaymentRefunded` | Retained booking-payment host ID |
| Calendar sync errors and external-booking change alerts | Platform |
| Integration, account, authentication and onboarding email services | Platform |
| `SendChargeDisputeOpened`, `SendConnectAccountRestricted`, `SendConfiguredEmail` | Platform |
| Administration and operator alerts | Platform |

Jobs keep their existing required arguments and load current settings when they
run. Approval outcomes can also record that guest cancellations remain owed,
so those copies retry even after the deployment feature is disabled. Jobs carry
no SMTP credentials. Each execution snapshots a nonsecret sender
and configuration version for all its recipient copies. If the settings change
during execution, the remaining sends fail safely rather than switching
accounts. A retry resolves the new settings and preserves completed recipient
claims, so recipients already reached are not sent another copy.
Poll cancellation snapshots, calendar snapshots and retained booking payments
preserve the owning user ID after their original resource is removed. Jobs
whose required organizer no longer exists follow their domain's discard
contract; they never infer an owner from the recipient's address or retain
SMTP credentials after account deletion.

## Settings and credentials

Each user has at most one settings record. The domain derives ownership from
the acting user and scopes database queries by that owner. Ordinary settings
reads return a redacted view. SMTP username and password are encrypted with
the existing application keyring and included in the credential rotation
sweep. Follow the [Docker encryption procedure](../README-Docker.md#data-at-rest-encryption)
when rotating encryption keys; losing a key prevents use of credentials
encrypted under it.

The configuration accepts a public SMTP hostname, port 465 with implicit TLS
or port 587 with required STARTTLS, credentials, a From address, and a From
display name. Users need an SMTP account that authorizes their chosen From
address. Password and app-password authentication are supported; SMTP OAuth
is not supported.

A blank password during an edit preserves the existing secret. Removing the
settings deletes the stored credentials. Account deletion cascades to the
settings record. Credentials must never appear in job arguments, browser
responses, email metadata, or application logs.

## Testing and activation

Open **Profile > Email sending** and switch on **Use custom sending email** to
reveal the SMTP setup. The switch starts off when no identity is enabled,
including when a disabled identity is saved. Turning it on opens setup without
activating an identity. An enabled identity starts with the switch on and its
details visible.

For a new identity, **From display name** starts with your profile's display
name. **From address** follows the SMTP username when it is a valid email
address, until you edit the From address yourself. Both defaults are editable;
saved identities keep their existing From values. A non-email SMTP username
leaves the From address blank for you to enter.

Enter the relay hostname, SMTP username, password or app password, and review
the From address and display name. Choose **Connection security**: **Required STARTTLS (port
587)** or **Implicit TLS (port 465)**. The matching SMTP port is set automatically.
Select **Test and save** to test the connection, save the settings and
automatically activate the tested identity for scheduling mail. A success toast
confirms that the SMTP connection is healthy and the settings are saved and
active. The inline notice explains that success means relay acceptance and does
not guarantee inbox delivery. Failures show a sanitized error toast.

Testing runs asynchronously; the page remains responsive, and switching off
**Use custom sending email** cancels a pending test. Reopening setup restores
saved public values, with blank username and password fields. Stored credentials
are never shown in these inputs or returned in page markup; an email address
used as the public From address is displayed in that field. Leave either
credential field blank when editing to preserve it.

Activation requires the switch to remain on and applies only to the exact
settings revision from the current successful test. Editing an enabled identity
tests its replacement before updating the active settings. Failed tests preserve
the previously saved identity and its activation state. Untested edits cannot
activate the previously saved identity. Cancelled or stale test results cannot
reactivate sending. Another tab's edit, activation or deletion invalidates an
older form; reload and review the current settings before trying again.

Switching off **Use custom sending email** disables an active identity, hides
the SMTP details and discards unsaved form input while retaining saved settings
and encrypted credentials. Scheduling emails then use the platform sender.
**Delete saved identity** requires confirmation, deletes the credentials and
resets the switch to off. Disabling or deleting one user's identity never
changes another user's sender or the deployment's platform mailer.

Test messages go only to the acting user's verified account email. A test
must succeed before its settings revision can be enabled. Relay acceptance
does not prove inbox delivery, SPF/DKIM/DMARC configuration, or mailbox
ownership beyond the user's existing account verification.

Failed replacement tests preserve the active stored configuration. A
concurrent edit, disable, or deletion invalidates a stale save. Configuration
IDs and revisions bind test results and lifecycle actions to the exact saved
identity, including when an identity is deleted and recreated.

The internal context is `Tymeslot.EmailSending`. Creation uses
`test_and_save_settings(current_user, attrs, :new)`, which still saves a new
identity disabled. After accepting the matching test task's result while the
switch remains on, the dashboard calls `enable_settings/2` with the saved
identity's version to activate that tested revision automatically. Subsequent
edits, activation, disablement, and deletion use
`Tymeslot.EmailSending.Settings.version(settings)` as their expected version.
This token contains both the configuration ID and revision; a revision alone
cannot distinguish a recreated identity from an old form.

The existing rate limiter bounds test sends to five attempts per owner per
ten minutes, including rejected relay attempts. Its counters are node-local
and reset on restart, consistent with the application's other interactive
connection limits. Invalid settings and disabled features do not open a
connection or spend this budget.

## Connection policy

User SMTP requires certificate verification, encrypted authentication, and an
SMTP server that offers AUTH. It does not inherit the platform adapter's
optional unauthenticated relay behavior. Private/local destinations and
nonstandard ports are rejected. All returned IPv4/IPv6 addresses are checked,
and connections use an approved address while retaining the original
hostname for TLS certificate validation. Each connection resolves and checks
the destination again.

Application-owned resolver and CA test fixtures allow isolated loopback relay
tests. They are not user settings or environment variable escape hatches.

Scheduling sends and settings tests share ten monitored connection slots per
owner, independent of configuration revision. This matches the default email
worker pool, allowing healthy group notifications to proceed concurrently.
When all slots are occupied, contention uses the worker's
bounded rate-limit snooze without counting as an account-breaker failure. The
reservation releases when the caller finishes or dies. This cap is node-local:
multiple nodes have independent reservations, and restarting the shared lock
manager forgets active reservations. Deployments needing a strict limit across
nodes or lock-manager restarts require additional coordination.

## Disablement and recovery

Switch the admin setting off (or set `CUSTOM_SENDER_ENABLED=false` and restart) to disable all user SMTP connection and activation operations. New scheduling executions use the platform sender, and an execution that resolved a user's identity before the switch fails safely and resolves to the platform on retry. An SMTP transaction already in progress may finish with its selected identity. Saved identities and their encrypted values are kept. The additive table can remain in place across a code rollback. Existing platform SMTP/API-provider delivery continues to follow its deployment configuration.

Repair credentials with **Test and save** while **Use custom sending email** is
on; a successful test automatically activates the tested revision. Retain
encryption keys until the existing re-encryption sweep
confirms that no stored credentials require them. Test and connection errors
must expose sanitized categories rather than raw provider replies.

An enabled identity's authentication, TLS, DNS or delivery failures never trigger
silent platform fallback. Existing Oban retries and bounded ambiguous-timeout
handling apply. Each owner's configuration/revision has an independent circuit
breaker, even when several owners share a relay hostname. Repairing and testing
a new revision gives it a fresh breaker; the existing worker recovery/snooze
policy applies to an open circuit. Idle account breakers expire automatically.

The dashboard shows platform, saved-but-disabled, testing, enabled and
attention-required states. An account failure records a fixed, safe category
against that exact settings version. Repeated identical failures update at
most once per five minutes; successful relay acceptance or a successful retest
clears the recorded failure. This is the last observed outcome, rather than a
guarantee of inbox delivery or a strict ordering of concurrent SMTP sessions.
The saved configuration and last recorded delivery outcome appear when you open
**Profile > Email sending**. Reopen the page to see a newer recorded result.
Loading this information reads saved data without contacting the SMTP server
or sending email. Raw relay responses and credentials never enter the status
message, and request logging filters the SMTP form including usernames.
Status writes have a short deadline and skip a saturated database pool. They
use a small, bounded budget and never reclassify an SMTP result.
Email-worker budgets include this status-write allowance for every recipient.
Calendar update jobs use their actual attendee count when it exceeds the
default booking/poll allowance; an explicit operator timeout override still applies.

## Incident response

If the stored SMTP credentials may have been exposed (a leaked database backup, a compromised encryption key, a suspected breach of the server), purge them all on the running server:

```sh
bin/tymeslot rpc 'Tymeslot.Release.purge_custom_sender_credentials()'
```

Use `rpc`, never `eval`: the purge needs the live node's database connection and job queue, and under `eval` it refuses with "needs the running node".

For every saved identity that still holds credentials, the purge:

- disables it, so its owner's booking emails go out through the platform sender from the next execution;
- deletes both the encrypted username and password, together with the record of a successful test;
- moves it to a new revision, so a send already holding the old identity fails to load its credentials instead of sending with them;
- emails the owner that the operator removed the credentials, and asks them to change that email password or app password before setting up custom sending again.

The settings record itself is kept: the owner's host, port and From values stay filled in, and they only enter fresh credentials and run **Test and save** to come back. Identities are processed in batches of 500, each committed together with its owners' emails, so nobody is purged without being told. The command prints one line with the number of identities purged and owners notified, for example `custom sender identities purged: 42, owners notified: 42`, and writes the same counts to the server log.

It is safe to run again: identities already purged are skipped and are not emailed twice, so a second run only touches credentials saved since the first. If a run stops partway, the batches before the failure stay purged, and running it again finishes the rest.

To rehearse on a copy of the database without emailing anyone, pass `notify: false`:

```sh
bin/tymeslot rpc 'Tymeslot.Release.purge_custom_sender_credentials(notify: false)'
```

Purging removes the credentials Tymeslot stores; it cannot revoke them at the owners' mail providers, which is why the email asks each owner to change their password. If the encryption key itself is suspected, rotate it as well, following the [Docker encryption procedure](../README-Docker.md#data-at-rest-encryption). To stop all custom sending while you investigate, switch the feature off as described under *Disablement and recovery*.

## Deployment verification

Before deploying, use an operator-owned SMTP account and approved test recipients
to verify provider delivery; local acceptance tests use a scripted TLS relay.
Rehearse a queued poll notice, calendar update and booking refund with custom
SMTP enabled, then disabled, then enabled again. Each execution reads current
settings; completed recipient claims suppress another copy when the same job
retries. Confirm platform password recovery and financial alerts still work
while the custom account is broken.
