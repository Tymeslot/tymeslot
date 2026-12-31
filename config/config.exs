import Config

# =============================================================================
# TYMESLOT CORE: BASE CONFIGURATION
# =============================================================================
# Core provides the infrastructure and default behaviors for a standalone
# scheduling engine. All advanced features are disabled by default.
config :tymeslot,
  ecto_repos: [Tymeslot.Repo],
  generators: [timestamp_type: :utc_datetime],

  # --- Feature Flags ---
  # Controls whether new user registration is allowed
  registration_enabled: true,
  # Admin settings an operator has fixed through the environment, as
  # `%{setting_key => "ENV_VAR"}`. Filled by config/runtime.exs; such a
  # setting wins over the admin settings page and is shown greyed out there.
  env_pinned_settings: %{},
  # Environment variables set to a value that does not pin their setting,
  # as `%{var:, value:, accepted:}` maps. Filled by config/runtime.exs and
  # logged as warnings at boot.
  env_unrecognised_settings: [],
  # Deprecated environment variables that are in effect, as
  # `%{var:, replacement:}` maps. Filled by config/runtime.exs and logged as
  # warnings at boot.
  env_deprecated_vars: [],
  # Controls whether the self-host admin UI is mounted. SaaS overrides this
  # to false so the /admin scope 404s in the cloud deployment.
  enable_admin_ui: true,
  # Controls whether users must accept T&C/Privacy during registration
  enforce_legal_agreements: false,
  # Extra `{path_pattern, level}` request log rules for routes an overlay adds,
  # appended to the endpoint's own. A pattern is a list of path segments, `:_`
  # matching any one, matched as a prefix; `false` keeps the request out of the
  # log entirely (routes carrying a capability token in the path).
  extra_request_log_suppressed_paths: [],
  # Usernames nobody may choose beyond the built-in ones, for routes an overlay
  # adds: a username is the first segment of its host's booking links.
  extra_reserved_usernames: [],
  # Whether a new username that passes for a well-known brand (`paypal`,
  # `dhl-support`) is refused; see `Tymeslot.Profiles.ReservedPaths.reserved?/1`.
  # On, since anyone can sign up on a public instance; an instance whose users
  # are all known may turn it off.
  reserve_brand_usernames: true,
  # Whether a throwaway email address is refused at sign-up and on an email
  # change; see `Tymeslot.Auth.DisposableEmail`.
  block_disposable_emails: true,
  # Whether the signup form turns away a browser whose user agent declares it
  # headless (`HeadlessChrome`), answering as if it had signed up; see
  # `Tymeslot.Auth.SignupSecurity`.
  refuse_headless_signups: true,
  # Whether meeting payments (booker pays at booking time) is enabled.
  # Self-hosters opt in by setting :meeting_payments_enabled to true.
  # A downstream overlay may override this in its own config.
  meeting_payments_enabled: false,
  # Whether users may send booking emails from their own email server.
  # An admin setting (Tymeslot.AppSettings), pinned by CUSTOM_SENDER_ENABLED.
  custom_sender_enabled: false,
  # Whether those users may also send through a connected Microsoft account.
  # An admin setting, pinned by CUSTOM_SENDER_MICROSOFT_ENABLED. Off by default
  # because a Microsoft app set up for calendars may not have Mail.Send yet.
  custom_sender_microsoft_enabled: false,
  # The same for a connected Google account, pinned by
  # CUSTOM_SENDER_GOOGLE_ENABLED. Off by default because Google has to approve
  # an app before it may offer permission to send to everyone.
  custom_sender_google_enabled: false,
  # How long after signing in, or confirming their identity, a user may change
  # where their mail, bookings or credentials go (custom sender, calendar and
  # video connections) without confirming again. See Tymeslot.Auth.RecentAuth.
  recent_auth_window_minutes: 15,
  # Application fee charged on top of meeting payments, in basis points
  # (1 bp = 0.01%). 0 = no fee. SaaS may override per environment.
  payment_application_fee_bp: 0,
  # Whether the logo links to a marketing site or the login page
  logo_links_to_marketing: false,
  legal_terms_url: nil,
  legal_privacy_url: nil,
  # Per-instance fallbacks for organisers' booking pages, distinct from the
  # instance operator's own policy URLs above.
  booking_legal_notice_url: nil,
  booking_privacy_policy_url: nil,

  # Navigation: Where the logo/home link points to
  site_home_path: "/dashboard",
  # Base URL for documentation articles. Self-hosted instances link to the public SaaS docs.
  docs_article_base_url: "https://tymeslot.app/docs",

  # --- Integration & Routing ---
  # The primary router to use for the application
  router: TymeslotWeb.Router,

  # Default email settings for standalone use
  email_adapter_default: "smtp",
  # Templates `Tymeslot.Workers.SendConfiguredEmail` may send, as
  # `%{config_key => [template_function, ...]}`; none by default. Each key's
  # module is configured under the key itself.
  extra_configured_email_templates: %{},

  # Theme protection plugs - empty by default (external layers can add restrictions)
  extra_theme_protection_plugs: [],

  # Additional Plug.Static sources served after Core's own static files.
  # Each entry is a Plug.Static options keyword list, e.g.
  #   [at: "/", from: {:other_app, "priv/static"}, gzip: true, only: ["images"]]
  # Empty by default - external layers can serve their own static assets
  # without those files living in Core's priv/static.
  extra_static_sources: [],

  # Theme extensions - empty by default (external layers can add overlays/branding)
  theme_extensions: [],

  # Additional CSS files for scheduling pages - empty by default (external layers can inject CSS)
  scheduling_additional_css: [],

  # Analytics configuration - nil by default (no analytics)
  # Can be configured as a list of provider configs
  analytics_providers: nil,

  # Whether to show "Powered by Tymeslot" branding on scheduling pages.
  # This should remain false in the standalone open-source version.
  show_branding: false,

  # Link appended to the description of every .ics Tymeslot sends while
  # branding is shown for the organiser. nil leaves the footer off.
  ics_branding_url: nil,

  # Demo provider - no-op by default (can be provided by external layers)
  demo_provider: Tymeslot.Demo.NoOp,

  # Which users' outgoing material is branded when `show_branding` is on -
  # nobody's by default. An external layer can provide a module implementing
  # Tymeslot.Branding.Policy.
  branding_policy: Tymeslot.Branding.NoBranding,

  # Account-deletion hook - nil by default. An external layer (e.g. SaaS billing)
  # can provide a module implementing Tymeslot.Auth.Behaviours.AccountDeletionHook
  # to perform external cleanup (e.g. cancelling a subscription) that must
  # succeed before a user is deleted. See delete_user/1.
  account_deletion_hook: nil,

  # Days between a self-service deletion request and the deletion itself.
  # With 0 the account is deleted as soon as the deletion job runs.
  account_deletion_grace_days: 0,

  # Whether the deletion dialog asks why the user is leaving. The answer is
  # passed to the account-deletion hook; Core stores nothing.
  collect_deletion_feedback: false,

  # The Oban crontab, one definition for every environment that runs the cron
  # service (dev and production; test does not). The environment's Oban
  # config only switches the service on with `cron: []`, and
  # Tymeslot.Application.ObanCron.extend/1 fills this in at startup.
  oban_crontab: [
    # Run every 30 minutes for Oban maintenance
    {"*/30 * * * *", Tymeslot.Workers.ObanMaintenanceWorker},
    # Run hourly, ten minutes past: refresh calendar OAuth tokens expiring
    # within two hours, ahead of the first API call to need them
    {"10 * * * *", Tymeslot.Integrations.Calendar.TokenRefreshJob},
    # Run every hour for queue health monitoring
    {"0 * * * *", Tymeslot.Workers.ObanQueueMonitorWorker},
    # Run hourly, five minutes past, so the hour it evaluates is complete:
    # aggregate calendar integration health alerting
    {"5 * * * *", Tymeslot.Workers.IntegrationHealthAlertWorker},
    # Run daily at 02:45 UTC for video room recovery scan
    {"45 2 * * *", Tymeslot.Workers.VideoRoomRecoveryScanWorker},
    # Run daily at 03:45 UTC to re-attempt provider deletion for cancelled
    # meetings whose video room was never cleaned up
    {"45 3 * * *", Tymeslot.Workers.OrphanedVideoRoomScanWorker},
    # Run daily at 04:15 UTC to delete video rooms that outlived their meeting
    {"15 4 * * *", Tymeslot.Workers.ExpiredVideoRoomCleanupWorker},
    # Run daily at 03:15 UTC to delete expired sessions
    {"15 3 * * *", Tymeslot.Workers.ExpiredSessionCleanupWorker},
    # Run daily at 02:00 UTC to renew expiring webhook channels
    {"0 2 * * *", Tymeslot.Workers.RenewWebhookChannelsWorker},
    # Run every 15 min; CalDAV tier-aware filtering decides which integrations sync
    {"*/15 * * * *", Tymeslot.Workers.FallbackSyncSweepWorker},
    # Every 5 min (the shortest health-check backoff): enqueue due health checks
    {"*/5 * * * *", Tymeslot.Workers.IntegrationHealthSweepWorker},
    # Run daily at 04:00 UTC for cross-domain data retention pruning
    {"0 4 * * *", Tymeslot.Workers.DataRetentionWorker, args: %{retention_days: 60}},
    # Run every 6 hours to detect silent/dead webhook channels
    {"0 */6 * * *", Tymeslot.Workers.DeadChannelAlertWorker},
    # Run daily at 03:30 UTC to prune old/inactive calendar event cache
    {"30 3 * * *", Tymeslot.Workers.CalendarCachePruneWorker},
    # Archive the one-off events whose sessions are over
    {"20 4 * * *", Tymeslot.Workers.OneOffEventArchiveWorker},
    # Run daily at 05:30 UTC to flag Zoom grants missing a scope Tymeslot needs
    {"30 5 * * *", Tymeslot.Workers.ZoomScopeAuditWorker},
    # Run daily at 05:15 UTC to refresh connected Google and Microsoft sending
    # accounts that have sent nothing for a month, before the provider ends
    # their access
    {"15 5 * * *", Tymeslot.EmailSending.Workers.AccountKeepAliveWorker},
    # Run daily at 05:00 UTC to auto-pause integrations stuck unhealthy past the configured cutoff
    {"0 5 * * *", Tymeslot.Workers.IntegrationAutoPauseWorker},
    # Run every 15 min to reconcile awaiting_payment meetings whose webhook never arrived
    {"*/15 * * * *", Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPayments},
    # Run every 5 min to settle paid seat holds whose payment outcome never arrived
    {"*/5 * * * *", Tymeslot.Meetings.Workers.ExpireSeatHolds},
    # Run every 15 min to give refunds left pending without a job a new one
    {"*/15 * * * *", Tymeslot.MeetingPayments.Workers.SweepPendingRefunds},
    # Run daily at 04:30 UTC to cross-check booking analytics against bookings
    {"30 4 * * *", Tymeslot.Workers.AnalyticsReconciliationWorker},
    # Run every 15 min to release approval requests whose deadline passed
    # and whose per-meeting expiry job never fired
    {"*/15 * * * *", Tymeslot.Meetings.Workers.ApprovalSweepWorker},
    # Run every 15 min to expire reschedule requests the attendee never
    # answered and whose per-meeting expiry job never fired
    {"*/15 * * * *", Tymeslot.Bookings.Workers.RescheduleRequestSweepWorker},
    # Run every 5 min to release unverified bookings whose expiry job never fired
    {"*/5 * * * *", Tymeslot.Meetings.Workers.EmailVerificationSweepWorker},
    # Run daily at 03:05 UTC to resolve quiet errors and prune old ones
    {"5 3 * * *", Tymeslot.Workers.ErrorTrackerMaintenanceWorker},
    # Run daily at 07:00 UTC to email the digest of info-severity admin alerts
    {"0 7 * * *", Tymeslot.Workers.AdminAlertDigestWorker},
    # Run daily at 04:20 UTC to queue any account deletion that is overdue
    # because its own job was lost or gave up
    {"20 4 * * *", Tymeslot.Workers.AccountDeletionSweepWorker},
    # Hourly: delete expired spent ALTCHA challenges (a missed run only
    # lets a small table grow)
    {"17 * * * *", Tymeslot.Workers.AltchaSpentChallengePurgeWorker}
  ],

  # Additional Oban crontab entries - none by default. An external layer adds
  # its periodic workers here; they are appended to the crontab at startup
  # (see Tymeslot.Application.ObanCron.extend/1).
  oban_additional_crontab: [],

  # Handlers for events on the platform's own Stripe account - nil by default,
  # which means there is no platform webhook endpoint (/webhooks/stripe). An
  # external layer can provide a module implementing
  # Tymeslot.Payments.Behaviours.WebhookRegistry. Read at compile time by the
  # router. Booking payments use the separate Connect endpoint.
  platform_webhook_registry: nil,

  # Financial records kept beyond Core's own - none by default. Modules
  # implementing Tymeslot.FinancialRetention.Provider, run in the transaction
  # that anonymises a deleted host's records and the one that purges them.
  financial_retention_providers: [],

  # Registration hook - nil by default. An external layer can provide a module
  # implementing Tymeslot.Auth.Behaviours.UserRegisteredHook, run from a
  # retried Oban job for every completed registration.
  user_registered_hook: nil,

  # Admin alerts — disabled by default. Self-hosters can enable via the
  # ADMIN_ALERTS_ENABLED env var (set true) plus a valid ADMIN_ALERT_EMAIL.
  # A downstream overlay may override admin_alerts_enabled in its own config.
  admin_alerts_impl: Tymeslot.AdminAlertDelivery.EmailNotifier,
  admin_alerts_enabled: false,
  admin_alert_email: nil,
  # Modules implementing Tymeslot.Infrastructure.AdminAlerts.AlertTypeProvider,
  # for a downstream overlay that raises alert types of its own.
  admin_alert_type_providers: [],

  # Abuse reports (`Tymeslot.AbuseReports`): the "Report this page" link on
  # booking and poll pages and in guest emails, and the form behind it. Off
  # by default: on an instance whose only host is its operator, a report
  # would only reach the person reported. Set ABUSE_REPORTS_ENABLED=true to
  # offer it; it stays off until admin alerts are on with a recipient, who
  # receives the reports.
  abuse_reports_enabled: false,

  # Repos whose connection pool `PoolPressureMonitor` watches. A downstream
  # overlay with its own repo adds it here.
  pool_pressure_repos: [Tymeslot.Repo],

  # Processes a downstream overlay's own jobs and pages rely on (its repo,
  # caches, circuit breakers), as child specs - none by default. They start
  # before Oban and the endpoint and stop after them, which the overlay's own
  # supervision tree, started once this application is up, cannot do.
  additional_service_children: [],

  # Dashboard Extensions
  dashboard_sidebar_extensions: [],
  dashboard_action_components: %{},
  # LiveComponents an overlay renders above the dashboard overview, each given
  # `current_user`. Each owns its spacing; one with nothing to say renders an
  # empty element, which leaves no gap.
  dashboard_notice_components: [],
  # LiveComponents an overlay appends to the Profile page's settings, each given
  # `current_user` and rendered below Core's own sections with the same divider.
  profile_section_components: [],
  # Gettext {backend, domain} used to localise extension sidebar labels. An
  # extension owns its labels' translations in its own catalogue, so SaaS
  # overrides this to point at its backend, keeping SaaS-only strings (and SaaS
  # source paths) out of Core's publicly mirrored gettext files.
  dashboard_extension_gettext: {TymeslotWeb.Gettext, "dashboard_common"}

# Feature Announcements - Catalog modules that contribute to the
# what's-new modal shown on dashboard mount. SaaS appends its own catalog.
config :tymeslot, :announcement_catalogs, [Tymeslot.Announcements.Catalog]

# Feature Assigns - Default to allowing all features
# SaaS can override these via on_mount hooks based on subscription status.
# `:meeting_payments` defaults to false because Core treats it as a self-host
# opt-in feature; LiveViews use the assign to hide payment-related UI bits.
config :tymeslot, :feature_assigns,
  automations_allowed: true,
  custom_questions_allowed: true,
  group_bookings_allowed: true,
  recurring_bookings_allowed: true,
  booking_redirect_allowed: true,
  analytics_allowed: true,
  booking_pages_allowed: true,
  meeting_payments: false

# Dashboard Feature Gates - Maps live_action atoms to feature flag assign keys.
# When an action is listed here, the corresponding assign must be true for the
# section to render; otherwise a placeholder is shown. SaaS can extend this map
# without modifying Core by setting :dashboard_feature_gates in its own config.
# Automation is deliberately not gated here: the section reads
# `automations_allowed` itself, so that existing integrations stay visible
# (paused) while the plan doesn't include automations.
config :tymeslot, :dashboard_feature_gates, %{}

# Feature Access Checker - Default to allowing all features
# SaaS can provide a custom implementation that checks subscription status
config :tymeslot, :feature_access_checker, Tymeslot.Features.DefaultAccessChecker

# Oban queues shared across environments
# Queue definitions are specified here but loaded at runtime by application.ex
# This allows SaaS to extend Core queues via :oban_additional_queues config
# Each queue has a concurrency limit that determines how many jobs can run simultaneously.
config :tymeslot, :oban_queues,
  default: 10,
  # Email sending (confirmations, reminders, auth emails)
  # Note: Monitor SMTP provider rate limits. Most providers (Gmail, Postmark, etc.)
  # handle this concurrency well, but adjust if you encounter rate limiting.
  emails: 10,
  # Webhook delivery to external services
  webhooks: 5,
  # Telegram message delivery
  telegram_messages: 10,
  # Slack message delivery
  slack_messages: 10,
  # Payment processing
  payments: 5,
  # Video room creation and management
  video_rooms: 3,
  # Calendar event sync (create, update, delete)
  calendar_events: 10,
  # Integration health checks
  calendar_integrations: 2,
  # Oban maintenance tasks (cleanup, stuck jobs)
  maintenance: 1,
  # Oban queue monitoring (separate queue to detect maintenance queue issues)
  monitoring: 1,
  # Video transcoding (responsive variant generation from uploaded videos)
  media_processing: 1

# Aggregate calendar integration health alerting, evaluated hourly by
# `Tymeslot.Workers.IntegrationHealthAlertWorker` and on each auto-pause run.
# Alerts go through `AdminAlerts`, so they are only emailed when admin alerts
# are enabled. See `Tymeslot.Integrations.HealthCheck.Alerting` for each signal.
config :tymeslot, :integration_health_alerting,
  # Length of the window each hourly evaluation covers
  window_hours: 1,
  # Availability refusals within the window before an organiser counts as
  # affected (their booking page offered nothing because a calendar could not
  # be read)
  refusals_per_user: 5,
  # Affected organisers within the window before alerting
  affected_users_threshold: 1,
  # Calendar integrations newly flagged `needs_reauth` within the window before
  # alerting: a few a day is ordinary OAuth churn, a burst in one hour is not
  reauth_flags_threshold: 10,
  # Integrations paused by one daily auto-pause run before alerting
  auto_pause_threshold: 1,
  # Consecutive windows under the threshold before a signal counts as
  # recovered; a shorter dip belongs to the incident. At least 1
  recover_after: 2

# Webhook configuration
config :tymeslot, :webhook_base_url, nil

# Webhook idempotency cache TTLs
config :tymeslot, :webhook_idempotency,
  # How long to reserve an event while processing (prevents duplicate processing)
  processing_ttl_ms: :timer.minutes(10),
  # How long to remember a processed event (prevents replay attacks)
  processed_ttl_ms: :timer.hours(24)

# =============================================================================
# INTERNATIONALIZATION (I18N) CONFIGURATION
# =============================================================================

config :tymeslot, TymeslotWeb.Gettext, default_locale: "en"

# Locale configuration (single source of truth)
# All supported languages with their metadata for UI rendering.
#
# A locale listed here is a promise: it appears in the language switcher at
# once, so every string a user can reach must already exist in it. Adding one
# takes, in this order:
#
#   1. A catalogue for every domain in priv/gettext/, plus a
#      GLOSSARY.<code>.md settling register and terminology.
#   2. The per-locale formatting code: month and weekday names, date order and
#      number separators in `Tymeslot.Utils.LocaleFormat`, the clock in
#      `Tymeslot.Utils.DateTimeUtils.TimeFormat`, the checkout language in
#      `Tymeslot.MeetingPayments.Providers.Stripe.Checkouts.locale/1`, and the flag
#      in `TymeslotWeb.Components.FlagHelpers`.
#   3. Every application built on this list. It is read at compile time
#      elsewhere too, and anything that keeps its own per-locale content
#      (catalogues, content files, localised URL slugs, images) must cover the
#      new code before it lands here, or that build fails.
#   4. Only then, the entry below.
#
# A booking-only locale is offered on public booking pages and in guest-facing
# email, never as an interface language, so it takes the same list minus what
# no guest reads: catalogues for every gettext domain a guest can see (not the
# dashboard, account, admin or onboarding ones) and its glossary, the
# per-locale formatting code of step 2, and none of the marketing content an
# application keeps per locale. It is listed under `booking_only:`, never under
# `supported:` as well, and cannot be the `default:`.
#
# The code is a bare language subtag ("pt", never "pt_BR"), except for a
# regional variant written as a language of its own, listed as
# `<language>_<REGION>` ("pt_PT"), the form Gettext's directories take. It is
# an independent locale with a complete catalogue: nothing falls back from
# "pt_PT" to "pt", or the other way. `LocalePlug` keeps a request tag's region
# only when that exact pair is registered here (`pt-PT` selects "pt_PT"); any
# other region is dropped (`de-AT` selects "de", `pt-BR` selects "pt"). Where a
# code leaves Elixir (HTML `lang`, JavaScript, embed snippets, ICS) it is
# written as a BCP 47 tag through `Tymeslot.Locales.bcp47/1`, and `embed.js`
# keys its strings by that tag (`'pt-pt'`). Name the variant in `name`, and see
# priv/gettext/TRANSLATING.md for the translator-facing side.
config :tymeslot, :locales,
  supported: [
    # Listed by each language's own name, the order the pickers show them in.
    %{code: "cs", name: "Čeština", country_code: :cze},
    %{code: "de", name: "Deutsch", country_code: :deu},
    %{code: "en", name: "English", country_code: :gbr},
    %{code: "es", name: "Español", country_code: :esp},
    %{code: "fr", name: "Français", country_code: :fra},
    %{code: "it", name: "Italiano", country_code: :ita},
    %{code: "pl", name: "Polski", country_code: :pol},
    %{code: "pt", name: "Português (Brasil)", country_code: :bra},
    %{code: "pt_PT", name: "Português (Portugal)", country_code: :prt},
    %{code: "uk", name: "Українська", country_code: :ukr}
  ],
  # Booking-only locales; see the comment above this block.
  booking_only: [%{code: "nl", name: "Nederlands", country_code: :nld}],
  default: "en"

# The languages with a second form of address, and which form that is: their
# translations write both as `<<usual|other>>` (see `Tymeslot.AddressForm`).
# A language is added here once its second form is complete.
config :tymeslot, :address_forms, %{
  "cs" => :informal,
  "de" => :informal,
  "es" => :formal,
  "fr" => :informal,
  "it" => :formal,
  "nl" => :formal,
  "pl" => :formal,
  "uk" => :informal
}

# Pseudo-localisation ("pseudo" locale) is a dev coverage tool that rewrites
# every translated string into an accented, bracketed look-alike so un-wrapped
# literals stand out. Disabled by default; enabled in config/dev.exs only.
config :tymeslot, :pseudo_locale_enabled, false

# =============================================================================
# SHARED INFRASTRUCTURE CONFIGURATION
# =============================================================================

config :tymeslot, TymeslotWeb.Endpoint,
  url: [host: "localhost", scheme: "http"],
  adapter: Bandit.PhoenixAdapter,
  # Merged into the address and port each environment sets. The endpoint's
  # LiveView sockets take the same number as their `max_frame_size`.
  http: [websocket_options: [max_fragmented_message_size: 1_000_000]],
  render_errors: [
    formats: [html: TymeslotWeb.ErrorHTML, json: TymeslotWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Tymeslot.PubSub

# Configures the mailer
config :tymeslot, Tymeslot.Mailer, adapter: Swoosh.Adapters.Local

# Swoosh's API-based adapters send through the app's Finch pool, like Req.
config :swoosh, api_client: Swoosh.ApiClient.Finch, finch_name: Tymeslot.Finch

# Resolve the deps directory for esbuild's NODE_PATH.
# config/ is at project_root/config/ and deps at project_root/deps/ → ../deps
esbuild_node_path = Path.expand("../deps", __DIR__)

# Configure esbuild
config :esbuild,
  version: "0.17.11",
  tymeslot: [
    args:
      ~w(js/app.js js/stage_prefit.js --bundle --target=es2017 --outdir=../priv/static/assets --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => esbuild_node_path}
  ],
  bundles: [
    args: ~w(js/bundles/auth.js js/bundles/dashboard.js js/bundles/public.js js/bundles/core.js
        --bundle --target=es2017 --outdir=../priv/static/assets/bundles
        --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => esbuild_node_path}
  ],
  embed: [
    args: ~w(js/embed.js --bundle --target=es2017 --outfile=../priv/static/embed.js),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => esbuild_node_path}
  ],
  iframe_embed: [
    args:
      ~w(js/iframe_embed.js --bundle --target=es2017 --outfile=../priv/static/assets/iframe_embed.js),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => esbuild_node_path}
  ],
  # The vendored ALTCHA widget, its stylesheet and its proof-of-work worker,
  # loaded on demand by the Altcha hook (never part of a page bundle). The
  # worker is a file of its own on this origin, which `script-src 'self'`
  # already allows.
  altcha: [
    args:
      ~w(altcha=js/altcha.js altcha=vendor/altcha/altcha.css altcha-argon2id-worker=vendor/altcha/argon2id-worker.js --bundle --target=es2017 --outdir=../priv/static/assets),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => esbuild_node_path}
  ]

# Configure tailwind
config :tailwind,
  version: "4.3.5",
  tymeslot: [
    args: ~w(
      --input=css/app.css
      --output=../priv/static/assets/app.css
    ),
    cd: Path.expand("../assets", __DIR__)
  ]

# One profile per booking-page theme, named by its key, building the
# stylesheet the layout loads for it (see theme_stylesheets.exs).
{theme_stylesheets, _binding} = Code.eval_file("theme_stylesheets.exs", __DIR__)

config :tailwind,
       for(
         key <- theme_stylesheets,
         do:
           {String.to_atom(key),
            [
              args: [
                "--input=css/scheduling/themes/#{key}/theme.css",
                "--output=../priv/static/assets/scheduling-theme-#{key}.css"
              ],
              cd: Path.expand("../assets", __DIR__)
            ]}
       )

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Parameter names whose values are replaced with "[FILTERED]" before Phoenix or
# LiveView writes them to a log line. The match is a case-sensitive substring of
# the parameter key, so "password" also covers "current_password" and
# "new_password", "secret" covers "client_secret", and "token" covers
# "access_token", "refresh_token" and "bot_token".
#
# Setting this replaces Phoenix's own default of ["password", "token"], so both
# have to be repeated here. The additions are the credential names this app
# posts that neither of those words reaches: "api_key" (MiroTalk and the
# other key-authenticated video providers), "webhook_url" (a Slack incoming
# webhook URL is itself the credential), and "custom_meeting_url" (a personal
# meeting link routinely carries its own room key in a "?pwd=" parameter, so
# the webhook reasoning applies to it unchanged).
#
# "value" is here for a different reason. A LiveView `phx-blur` push carries
# the focused element's own value under that fixed key, whatever the field is
# called, so a secret input that validates on blur sends its plaintext under
# "value" rather than under its own name. The key is generic by construction
# and cannot be narrowed, so it is filtered wholesale; nothing this app logs
# needs to read it.
#
# "redirect_to" carries the page a signed-out visitor asked for through
# sign-in (`TymeslotWeb.Plugs.ReturnTo`), query and all, so a host signed out
# when Stripe sends them back would otherwise log the OAuth callback's code and
# state inside it.
#
# "series_uid" is the bearer of a booking series' page
# (`/:username/series/:series_uid`): whoever holds it may cancel every
# session of the series.
#
# This lives in compile-time config rather than runtime.exs so it holds at every
# log level and in every environment. Production pins the level to :info, where
# no "Parameters:" line is emitted: Phoenix logs a controller's at :debug, and a
# socket connect's at the socket's own `log` option, which
# `TymeslotWeb.LiveSocket` sets to :debug. But dev runs at :debug, and a
# deployment lowering the level must not start logging whatever an organiser
# typed into a connect form.
#
# SMTP usernames are credentials too. Filter the entire SMTP form map rather
# than the generic "username" key used by public profile forms.
config :phoenix, :filter_parameters, [
  "password",
  "secret",
  "token",
  "api_key",
  "webhook_url",
  "custom_meeting_url",
  "smtp",
  "invite",
  "value",
  "code",
  "state",
  "redirect_to",
  "series_uid"
]

# Precompressed siblings written by `mix phx.digest`, replacing the stock
# [Phoenix.Digester.Gzip]. Order is irrelevant here; what a client is offered
# is decided by the endpoint's :encodings list. See the module for why both
# variants are worth writing.
config :phoenix, :static_compressors, [
  Tymeslot.Infrastructure.StaticCompressors.Zstd,
  Tymeslot.Infrastructure.StaticCompressors.Gzip
]

# Configure timezone database
config :elixir, :time_zone_database, Tz.TimeZoneDatabase

# Pin the IANA time zone database to a release we vendor ourselves, rather than
# whichever one the `tz` package happens to bundle. `tz` 0.28.2 ships 2026b,
# which predates two transitions that fall inside the default 90-day booking
# window: Morocco moving to permanent UTC on 2026-09-20, and Alberta moving to
# permanent -06 on 2026-11-01. Both would put slots an hour out.
#
# The files live in Core's priv so builds stay hermetic (no fetch from
# data.iana.org at image build). `__DIR__` keeps the path anchored to Core even
# when the SaaS overlay imports this file. Refresh with:
#
#     mix tz.download <version> && mix deps.compile tz --force
#
# then bump :iana_version to match. Running instances never contact IANA, so
# new rules reach users only through a release: the nightly `tz_freshness`
# suite (test/tymeslot/timezones/iana_freshness_test.exs, run by the Excluded
# suites workflow) fails once IANA publishes a release newer than this pin.
config :tz, :data_dir, Path.expand("../priv/tz", __DIR__)
config :tz, :iana_version, "2026f"

# Authentication configuration
config :tymeslot, :auth,
  success_redirect_path: "/dashboard",
  login_path: "/auth/login"

# Social Authentication Configuration moved to runtime.exs (needs runtime env vars)

config :tymeslot, :transcoder, Tymeslot.Media.Transcoder

# The modules `Tymeslot.Infrastructure.Config` hands out; config/test.exs
# replaces them with mocks.
config :tymeslot,
  user_queries_module: Tymeslot.Auth.UserQueries,
  email_service_module: Tymeslot.Emails.EmailService,
  google_calendar_api_module: Tymeslot.Integrations.Calendar.Google.CalendarAPI,
  outlook_calendar_api_module: Tymeslot.Integrations.Calendar.Outlook.CalendarAPI

# Provider enable/disable switches
config :tymeslot, :video_providers, %{
  mirotalk: [enabled: true],
  google_meet: [enabled: true],
  teams: [enabled: true],
  kmeet: [enabled: true],
  jitsi: [enabled: true],
  nextcloud_talk: [enabled: true],
  whereby: [enabled: true],
  custom: [enabled: true]
}

# The timezone of a profile that has none, and of a booking page until the
# visitor's browser has reported its own. Overridden by DEFAULT_TIMEZONE in
# config/runtime.exs.
config :tymeslot, :default_timezone, "Europe/Tallinn"

# Days after a meeting ends before Tymeslot deletes its video room, for
# providers that otherwise keep the room (Nextcloud Talk, Whereby). Overridden
# by VIDEO_ROOM_RETENTION_DAYS in config/runtime.exs.
config :tymeslot, :video_room_retention_days, 7

# Whether this deployment's Zoom Marketplace app is configured for
# `meeting:update:meeting`. On by default; a deployment whose app lacks the
# scope must turn it off, because Zoom silently drops a scope the app lacks and
# Tymeslot would ask users to reconnect for a scope no reconnect can produce.
# See `ZoomProvider.Scopes`.
config :tymeslot, :zoom_update_scope_enabled, true

config :tymeslot, :calendar_providers, %{
  caldav: [enabled: true],
  radicale: [enabled: true],
  nextcloud: [enabled: true],
  zimbra: [enabled: true],
  mailbox_org: [enabled: true],
  apple: [enabled: true],
  baikal: [enabled: true],
  google: [enabled: true],
  outlook: [enabled: true],
  exchange: [enabled: true],
  # Internal providers — never user-connectable. Disabled explicitly because
  # the runtime toggle defaults to enabled for any provider in @providers.
  demo: [enabled: false],
  debug: [enabled: false]
}

# Stripe API integration (`Tymeslot.Integrations.Stripe`), read at runtime.
#
# `api_version` pins the wire contract: every request names it, so Stripe never
# moves the shape of what it returns behind our back. The consumers of the
# fields that moved in 2025-03-31.basil (billing periods on subscription
# items, invoice subscription reference under parent, charges without invoice
# links) accept both the old and new shapes. Webhook payload shape follows the
# endpoint version configured in the Stripe dashboard, not this pin; keep the
# two in step.
#
# `retry_base_ms` is the first retry delay, `req_options` are merged into every
# Req request, and `tag_requests` adds the operation name as a header for test
# stubs.
config :tymeslot, Tymeslot.Integrations.Stripe,
  api_version: "2025-11-17.clover",
  base_url: "https://api.stripe.com",
  retry_base_ms: 250,
  req_options: [],
  tag_requests: false

# Payment rate limiting configuration
config :tymeslot, :payment_rate_limits,
  # Maximum number of payment initiation attempts per user
  max_attempts: 5,
  # Time window in milliseconds (10 minutes)
  window_ms: 600_000

# Invitation links one host may create for invitation-only meeting types.
# Read at compile time: set it in build config, never in config/runtime.exs.
config :tymeslot, :invitation_limits,
  per_host_hour: 60,
  per_host_day: 300

# The most of each kind one account may hold at once (see
# Tymeslot.AccountLimits.AccountTotals). A deployment raises any of them in its own
# config, e.g. `config :tymeslot, :account_totals, meeting_types: 500`, and
# `nil` turns one off. Read at runtime.
config :tymeslot, :account_totals,
  meeting_types: 100,
  # Drafts and polls still open for votes
  open_polls: 200,
  calendar_integrations: 20,
  video_integrations: 20,
  # Invitation links not yet revoked, expired or booked
  invitations: 100

# Poll email rate limits, counted per address emailed (see
# Tymeslot.Polls.EmailLimits). A deployment overrides any key in its own
# config, e.g. `config :tymeslot, :poll_email_limits, per_recipient_day: 20`.
# Read at compile time: set it in build config, never in config/runtime.exs.
config :tymeslot, :poll_email_limits,
  # Addresses one host may invite, across all their polls
  invitations_per_host_hour: 100,
  invitations_per_host_day: 300,
  # Poll emails (invitations and voting links) to one address, across all polls
  per_recipient_hour: 3,
  per_recipient_day: 10,
  # Voting-link requests on one poll, from anyone
  link_requests_per_poll_hour: 30

# How many days an account stays `:new` to Tymeslot.AccountLimits.AccountStanding,
# with the tightest sending budget and per-address limit. 0, so no account is
# new: a deployment open to public signups sets a number of days, such as 7.
# Read at run time.
config :tymeslot, :new_account_days, 0

# Whether a `:new` account (Tymeslot.AccountLimits.AccountStanding) may only point
# a video link or server at a well-known meeting service
# (Tymeslot.Integrations.Video.JoinHostRestriction). Off by default: a
# self-hosted install's own Jitsi or MiroTalk server is its usual video
# service. Read at run time.
config :tymeslot, :restrict_new_account_video_hosts, false

# The invitations an account makes the platform send to addresses it types
# (calendar events, quick-add meetings, guests added to a booking, guests a
# visitor brings to a booking on its pages), counted per address (see
# Tymeslot.AccountLimits.SendingBudget). Each account standing
# (Tymeslot.AccountLimits.AccountStanding) has its own hourly and daily budget
# (`per_hour`, `per_day`), and its own limit on how many such invitations
# one address may have had, whoever sent them, for the account to invite it
# (`per_recipient_hour`, `per_recipient_day`). A deployment overrides any
# key in its own config, e.g.
# `config :tymeslot, :sending_budget, established: [per_day: 2_000]`.
# Read at run time.
config :tymeslot, :sending_budget,
  new: [per_hour: 30, per_day: 100, per_recipient_hour: 5, per_recipient_day: 20],
  established: [per_hour: 200, per_day: 1_000, per_recipient_hour: 20, per_recipient_day: 100],
  trusted: [per_hour: 500, per_day: 3_000, per_recipient_hour: 20, per_recipient_day: 100]

# Data retention windows for the cross-domain pruning worker
# (Tymeslot.Workers.DataRetentionWorker), read via Application.compile_env. Because
# compile_env requires identical compile-time and runtime values, this key must
# have a single owner — keep only retention here.
config :tymeslot, :payments,
  retention: [
    outgoing_webhook_days: 60,
    stripe_event_days: 90,
    analytics_event_days: 90,
    payload_days: 30,
    # How long what invitees gave (names, emails, messages, answers) is kept
    # after their meeting or poll ends, before it is anonymised. The meeting
    # rows themselves stay for statistics. See Tymeslot.InviteeData.
    invitee_data_days: 730,
    # What a booker gave while paying for a seat, kept for a month after the
    # hold converted or lapsed, for payment questions. The participant row
    # keeps a paid booker's details; see Tymeslot.InviteeData.
    seat_hold_days: 30,
    # Which addresses each account was charged to email about each calendar
    # event, kept about 13 months so that a notice about an event that old
    # charges its guests again. See Tymeslot.AccountLimits.SendingBudget.
    sending_budget_record_days: 395,
    # Statutory retention for financial records (booking payments, and any
    # kept by a :financial_retention_providers module), in years counted from
    # the end of the financial year a record belongs to. Ten is the longest
    # period common in EU and Swiss commercial law; set the period your
    # jurisdiction requires. See Tymeslot.MeetingPayments.DataRetention.
    financial_record_years: 10,
    # The month the financial year starts in (1 = the calendar year).
    financial_year_start_month: 1
  ]

# HSTS directives sent by TymeslotWeb.Plugs.SecurityHeadersPlug, read via
# Application.compile_env. `max_age` covers the sending host and is always sent.
# The other two reach past it (`include_subdomains` forces every sibling
# subdomain of the operator's domain to HTTPS for the whole max-age, and
# `preload` declares that domain eligible for the browser preload list), so
# both default off rather than imposing them on a self-hoster's other services.
# A deployment that owns its whole domain opts in. `preload` is only meaningful
# alongside `include_subdomains`; the preload list requires it.
config :tymeslot, :hsts,
  max_age: 31_536_000,
  include_subdomains: false,
  preload: false

# Whether a forwarded address in a loopback or RFC-1918/4193 range names the
# visitor rather than a proxy hop. Off, because for an internet-facing
# deployment such an address is always a proxy talking about itself, and
# accepting one collapses every IP-keyed rate limit into a single bucket shared
# by the whole deployment. An intranet-only self-host, whose visitors really are
# on the LAN, sets TRUST_PRIVATE_CLIENT_IPS=true, which config/runtime.exs turns
# into this key. TymeslotWeb.Helpers.ClientIP reads it for the LiveView socket
# path and hands the endpoint's RemoteIp plug its `clients:` list from it for the
# conn path, so the two cannot be configured apart.
#
# Only fixes a single proxy tier: it works when the reverse proxy directly in
# front of the app is the only hop between it and the visitor. With a further
# private proxy tier upstream of that one, the flag cannot tell the outer hop
# apart from a visitor, and everyone behind it still collapses onto the outer
# proxy's address.
config :tymeslot, :trust_private_client_ips, false

# Public address ranges that are proxy hops rather than visitors, such as a
# CDN's edges. Empty, because no public range can be assumed to be a proxy. Set
# from TRUSTED_PROXIES by config/runtime.exs; TymeslotWeb.Helpers.ClientIP reads
# it for the LiveView socket path and hands the endpoint's RemoteIp plug its
# `proxies:` list from it for the conn path.
config :tymeslot, :trusted_proxies, []

# Whether a connection from a private address may name the visitor it forwards
# for. On, because a reverse proxy on the same host or container network
# connects from one. An operator who publishes the container port straight to
# visitors sets TRUST_PRIVATE_PEERS=false, which config/runtime.exs turns into
# this key: Docker's userland proxy connects from the private bridge gateway as
# well, and relays forwarded headers the visitor made up. Loopback and
# :trusted_proxies peers may forward either way.
config :tymeslot, :trust_private_peers, true

# Slack notifications — credentials supplied via env at runtime
config :tymeslot,
  slack_notifications_allowed: false,
  slack_oauth_available: false,
  slack_client_id: nil,
  slack_client_secret: nil

# Booking analytics — page-view tracking, cookie-less visitor fingerprinting,
# UTM/referrer capture on bookings, and the attribution dashboard. Off by
# default so self-hosters do not collect visitor analytics unless they opt in;
# the managed SaaS overrides this to `true`.
config :tymeslot, :booking_analytics_enabled, false

# The date booking analytics began collecting on this installation. When set,
# the analytics dashboard explains that windows reaching before it are empty
# because no data existed yet — so a freshly launched feature reads as new
# rather than broken. `nil` (the default) shows no such notice; the managed
# SaaS sets its go-live date.
config :tymeslot, :booking_analytics_launch_date, nil

# Migration safety analysis (excellent_migrations, run as its own gate step
# rather than a Credo check: migrations are deliberately outside .credo.exs's
# included paths, so that they do not attract ModuleDoc, Specs and the rest).
# The 178 migrations written before it was adopted are grandfathered: they have
# already shipped and run against real databases, so re-litigating them would
# be noise rather than safety. Anything strictly after this timestamp is checked.
config :excellent_migrations, start_after: "20260716094322"

# ErrorTracker stores every exception in the application database, grouped by
# fingerprint. Occurrence context passes through the Filter (credential and
# email redaction) before it is written; the Ignorer drops client-error noise.
# `enabled` is read on every report, so a test can switch it on locally;
# `ERROR_TRACKING_ENABLED` overrides it at boot (config/runtime.exs).
config :error_tracker,
  repo: Tymeslot.Repo,
  otp_app: :tymeslot,
  enabled: true,
  filter: Tymeslot.Infrastructure.ErrorTracking.Filter,
  ignorer: Tymeslot.Infrastructure.ErrorTracking.Ignorer

# New-error and regression alerts: the first `immediate_per_window` of a
# rolling window are emailed at once; the rest wait for one roll-up email at
# the end of the window, listing the newest `listed` of them
# (`Tymeslot.AdminAlertDelivery.ErrorBurst`). Read on every alert.
config :tymeslot, :error_alert_burst,
  immediate_per_window: 3,
  window_seconds: 3_600,
  listed: 10

# ErrorTracker housekeeping, run daily by
# `Tymeslot.Workers.ErrorTrackerMaintenanceWorker`: an error not seen for
# this many days is marked resolved, deleted a further window later, and an
# unresolved error's occurrences older than the window are trimmed down to
# the newest `occurrences_kept`. Inside the window an error keeps at most its
# newest `occurrences_max`. Read at run time, so runtime.exs may set them.
config :tymeslot, :error_tracking_resolve_after_days, 30
config :tymeslot, :error_tracking_occurrences_kept, 50
config :tymeslot, :error_tracking_occurrences_max, 1_000

# At most this many occurrences of one error are stored per window on each
# node; the rest are dropped and their count logged
# (`Tymeslot.Infrastructure.ErrorTracking.Throttle`). Crash reports are
# recorded by at most `error_tracking_max_concurrent_reports` tasks at once;
# a crash arriving while all are busy is dropped.
config :tymeslot, :error_tracking_throttle, max_per_window: 10, window_seconds: 60
config :tymeslot, :error_tracking_max_concurrent_reports, 10

# WebVTT captions: served from /uploads as text/vtt, which a <track> needs,
# and accepted by LiveView uploads, which refuse an extension MIME does not
# know. MIME compiles its type table from this; Mix recompiles `mime` by
# itself when the setting changes. `config :mime, :types` replaces rather
# than merges, so a later `config :mime, :types` anywhere (including a
# config that imports this file) must list `vtt` again or drops it.
config :mime, :types, %{"text/vtt" => ["vtt"]}

# Import environment specific config
import_config "#{config_env()}.exs"
