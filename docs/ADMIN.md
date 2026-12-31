# Admin access (self-hosted)

Tymeslot ships with a self-hosted admin UI at `/admin`. From it an admin can
toggle a small set of runtime settings (currently registration on/off,
password authentication on/off, video transcoding on/off) without redeploying
or restarting the server.

This guide covers how to **become an admin** in each supported deployment
target, since that step happens outside the UI.

## How admin status works

* The very first user to register on a fresh install is **automatically
  promoted to admin** (in the same database transaction as the insert). This
  only ever fires when the `users` table is empty. While email is discarded
  (`EMAIL_ADAPTER=test`), that account is also created verified, since no
  verification link could reach it.
* Once any user exists, the auto-promotion gate stays closed permanently.
  Subsequent admins must be promoted explicitly.
* Demoting all admins does **not** reopen the gate — you must run the
  promote task (or update the database directly).
* SaaS deployments have the admin UI disabled at the routing layer; the mix
  task and release helper refuse to run there.

## Promoting and demoting

There is one canonical interface, exposed two ways:

| Environment | Command |
|---|---|
| Development / running from source | `mix tymeslot.promote_admin <email>` |
| Packaged production release (Docker, Cloudron, Railway, …) | `bin/tymeslot rpc 'Tymeslot.Release.promote_admin("<email>")'` |

Symmetric commands exist for `demote_admin`. The user must already exist; the
commands do not create accounts.

Use `rpc`, which runs the command on the running server, never `eval`. Under
`eval` these commands (`promote_admin`, `demote_admin`, `delete_account`,
`list_admins`) refuse with "needs the running node", because running them
would start a second copy of the application beside the live one.

The remainder of this document shows the exact shell incantation per
deployment target.

---

## Docker

Find the running container's name (commonly `tymeslot`), then `exec` into it:

```bash
docker exec -it tymeslot bin/tymeslot rpc 'Tymeslot.Release.promote_admin("you@example.com")'
```

To demote:

```bash
docker exec -it tymeslot bin/tymeslot rpc 'Tymeslot.Release.demote_admin("you@example.com")'
```

To list current admins:

```bash
docker exec -it tymeslot bin/tymeslot rpc 'Tymeslot.Release.list_admins()'
```

If you started the container with a different name, replace `tymeslot` with
that name. If Compose is in front of Docker, use
`docker compose exec tymeslot bin/tymeslot rpc '…'`.

---

## Cloudron

Cloudron provides a web terminal for every installed app. From the Cloudron
dashboard:

1. Open the Tymeslot app's tile.
2. Click **Terminal** (or run `cloudron exec --app <yourapp>` from the
   Cloudron CLI on your workstation).
3. Run:

   ```bash
   bin/tymeslot rpc 'Tymeslot.Release.promote_admin("you@example.com")'
   ```

The Cloudron CLI version of the same command:

```bash
cloudron exec --app tymeslot.yourdomain.com -- bin/tymeslot rpc 'Tymeslot.Release.promote_admin("you@example.com")'
```

`demote_admin` and `list_admins` work identically.

---

## Railway

Railway runs the same release artifact as Docker. `rpc` only reaches the
server from inside its container, so open a shell there with `railway ssh`
(not `railway run`, which runs the command on your own machine) and run:

```bash
bin/tymeslot rpc 'Tymeslot.Release.promote_admin("you@example.com")'
```

If you prefer the web shell, paste the same command into it directly.

---

## Source / development install

If you cloned the repo and run via `mix phx.server`, use the mix task:

```bash
mix tymeslot.promote_admin you@example.com
mix tymeslot.demote_admin you@example.com
```

The mix task delegates to `Tymeslot.Release.promote_admin/1`, so behaviour
is identical to the production path.

---

## Direct database access (last-resort recovery)

If you have lost mix-task and release-CLI access (for instance an operator
forgot every admin password and there are no remaining admins), promote
directly via SQL:

```sql
UPDATE users SET is_admin = true WHERE email = 'you@example.com';
```

This is intentionally not the recommended path — use it only when the
release helpers are unreachable. Every other recovery scenario is covered by
the commands above.

---

## What you can change from the admin UI

The settings page at `/admin` controls sign-up, sign-in methods, bot protection, admin alerts, meeting payments, booking analytics, email branding, default languages and how guests are addressed. Fourteen of these settings also have an environment variable, and a variable that is set wins over the admin page:

| Setting | Environment variable | What it controls |
|---|---|---|
| `registration_enabled` | `REGISTRATION_ENABLED` | Whether new user registration is open |
| `password_auth_enabled` | `PASSWORD_AUTH_ENABLED` | Whether the email/password login form is available (SSO still works when disabled). It cannot be switched off here while no admin could sign in without it: at least one admin must sign in with an enabled provider, and signing in with a provider never matches an existing password account by its email. With this off and the generic OpenID Connect provider as the only sign-in method, the login page sends visitors straight to that provider, except after signing out: it then waits for a click until the next sign-in |
| `google_auth_enabled` | `ENABLE_GOOGLE_AUTH` | Sign-in with Google |
| `github_auth_enabled` | `ENABLE_GITHUB_AUTH` | Sign-in with GitHub |
| `oauth_auth_enabled` | `ENABLE_OAUTH_AUTH` | Sign-in with a generic OpenID Connect provider |
| `captcha_provider` | `CAPTCHA_PROVIDER` | Which bot check runs: `none`, `recaptcha` or `altcha`. `none` switches every check off whatever the two toggles below say. Left unset, it is `recaptcha` when both `RECAPTCHA_SITE_KEY` and `RECAPTCHA_SECRET_KEY` are set and `altcha` otherwise, except that a deprecated `RECAPTCHA_*_ENABLED` variable turning a check on without those keys makes it `none`, as before the provider setting existed (a toggle saved on the admin page in that state is saved as `none` on upgrade) |
| `captcha_signup_enabled` | `CAPTCHA_SIGNUP_ENABLED` | Bot protection on the signup form, under whichever provider runs (the old `RECAPTCHA_SIGNUP_ENABLED` name is still read while this one is unset, and logs a deprecation warning at boot) |
| `captcha_booking_enabled` | `CAPTCHA_BOOKING_ENABLED` | Bot protection on the booking form and meeting poll registration, under whichever provider runs (the old `RECAPTCHA_BOOKING_ENABLED` name is still read while this one is unset, and logs a deprecation warning at boot) |
| `altcha_difficulty` | `ALTCHA_DIFFICULTY` | How much proof-of-work ALTCHA asks of a visitor's browser: `low`, `standard` (the default) or `high`. On a budget phone, about a second for `low`, a second or two for `standard`, and a few seconds for `high` |
| `recaptcha_signup_min_score` | `RECAPTCHA_SIGNUP_MIN_SCORE` | Minimum reCAPTCHA score accepted at signup |
| `recaptcha_booking_min_score` | `RECAPTCHA_BOOKING_MIN_SCORE` | Minimum reCAPTCHA score accepted when booking |
| `admin_alerts_enabled` | `ADMIN_ALERTS_ENABLED` | Whether operational alerts are emailed |
| `admin_alert_email` | `ADMIN_ALERT_EMAIL` | Where operational alerts are sent |
| `meeting_payments_enabled` | `MEETING_PAYMENTS_ENABLED` | Whether hosts can take payment for meetings |

The table lists only the settings the admin page can change. The other bot-protection variables (`RECAPTCHA_SITE_KEY`, `RECAPTCHA_SECRET_KEY`, the `RECAPTCHA_*_ACTION` names and `RECAPTCHA_EXPECTED_HOSTNAMES`) are environment-only; [`.env.example`](../.env.example) lists them with their defaults.

Each setting takes its value from the first of these layers that provides one:

1. **Environment variable**: the setting's variable from the table above, when it is set to a value it recognises (`true` or `false`; also `1`, `yes`, `0` and `no` for `ADMIN_ALERTS_ENABLED` and `MEETING_PAYMENTS_ENABLED`; a number from 0.0 to 1.0 for the two scores; one of the listed values for `CAPTCHA_PROVIDER` and `ALTCHA_DIFFICULTY`; any non-blank value for `ADMIN_ALERT_EMAIL`). An unrecognised value, such as `REGISTRATION_ENABLED=1`, logs a warning at boot and does not take precedence, so the admin page keeps managing the setting. The admin page shows the setting greyed out and names the variable, and refuses to change it.
2. **Admin page**: the value saved on `/admin`, stored in the database.
3. **Application config**: what `config.exs` or `runtime.exs` sets on boot, other than from the variable.
4. **Built-in default**: the value Core falls back to if none of the above is set.

Settings without a variable in the table only have the last three layers. The admin page shows the current source for each setting and lets you reset a saved value, so the setting falls back to the config layer or the default.

A value saved on the admin page before its variable was set is kept, not deleted. To manage that setting from the admin page again, remove the variable and restart: the stored value applies again. If a variable fixing a sign-in setting leaves no admin a way to sign in, Tymeslot logs an error at boot naming the variable; unset or correct it, then restart.

## Metrics dashboard

Admins also get a live metrics dashboard at `/admin/metrics`, linked beside the tabs on the admin page. Its menu has these pages:

- **Home**: the Elixir and Phoenix versions, uptime, and the server's memory use and system limits.
- **OS Data**: listed but greyed out, since Tymeslot does not run Erlang's `os_mon` application.
- **Memory Allocators**: how the VM's memory is spread across its allocators.
- **Metrics**: the application's charts, one tab per area: Accounts, BookingPages, Bookings, Integrations, Jobs, Notifications, Payments, Platform (requests, LiveViews, caches, database query times and the VM's memory and process counts) and Security.
- **Applications**, **Processes**, **Ports**, **Sockets** and **ETS**: the running system. Sockets lists each open network connection with its remote address, which is a visitor's IP address when no reverse proxy sits in front of Tymeslot.

There is no Request Logger page and no Ecto Stats page.

Only signed-in admins can open it, and an admin who loses admin rights while it is open is sent away from it within a few seconds. When the admin UI is switched off (`config :tymeslot, enable_admin_ui: false`) it is not found, like the rest of `/admin`. Nothing on it can change the running server: killing processes is switched off and no environment variables are shown.

The charts keep no history. Each starts empty when the page opens and shows only what arrives while it stays open; closing the tab or losing the connection clears it. For something that has already happened, look in the logs.

## Errors dashboard

Admins can look through the errors Tymeslot has recorded at `/admin/errors`, also linked beside the tabs on the admin page. Errors of the same kind from the same place in the code are grouped into one entry, which shows when it last happened, its stack trace and the context of each occurrence. Email addresses, credentials and visitors' IP addresses are removed from that context before it is stored. With `ERROR_TRACKING_ENABLED=false` nothing is recorded, so the page shows no new errors.

- **Resolve** marks an error as dealt with. If it happens again it returns to unresolved and, with admin alerts on, you are alerted again. An error not seen for 30 days is resolved automatically, and deleted 30 days later.
- **Mute** keeps recording an error but stops its alerts, for a known error you have accepted. Deleting a muted error deletes its mute with it, so if it returns after that you are alerted as for a new one.

Access works as for the metrics dashboard: signed-in admins only, and not found when the admin UI is switched off.
