import Config

# Configure environment
config :tymeslot, environment: :test, video_room_backoff_base_ms: 0

# The verify-email resend countdown is driven by tests sending its tick
# message; a real one-second tick firing alongside makes counts flaky.
config :tymeslot, :verification_resend_tick_ms, :timer.hours(1)

# Scopes app env overrides, rate-limit buckets and the frozen clock to the
# test that owns a process, so tests touching them can run concurrently (see
# Tymeslot.ProcessScope).
config :tymeslot, :process_scoped_test_state, true

# A booking page refreshes on the first seat update in a quiet period and
# coalesces the rest of the window into one trailing refresh. The window is
# measured from before the first refresh's refetch, which a loaded machine
# can stretch past the production half second, so a burst a test sends
# straight after would be taken for a new quiet period. No test waits for
# the trailing refresh itself.
config :tymeslot, :seat_update_debounce_ms, :timer.minutes(1)

# How long a booking page gathers a calendar sync's messages before its one
# refresh. Tests run the refresh themselves
# (`Tymeslot.BookingTestHelpers.run_calendar_refresh/1`) rather than wait.
config :tymeslot, :calendar_refresh_delay_ms, :timer.minutes(1)

# Cheapest password hashing for tests: the production costs add ~300ms per
# password check, which compounds across the suite. Argon2 at its smallest
# memory and one pass, bcrypt (for older hashes) at its fewest rounds.
config :tymeslot, Tymeslot.Security.Password, m_cost: 3, t_cost: 1
config :bcrypt_elixir, log_rounds: 4

# Core tests must not enforce legal agreements.
config :tymeslot, enforce_legal_agreements: false

# Poll tests in async modules share a handful of addresses and request links
# on one poll repeatedly, so the per-address and per-poll budgets are raised
# beyond their reach. Tests of the limits fill the buckets explicitly.
config :tymeslot, :poll_email_limits,
  per_recipient_hour: 1_000,
  per_recipient_day: 1_000,
  link_requests_per_poll_hour: 1_000

# Accounts younger than this are `:new` (Tymeslot.AccountLimits.AccountStanding),
# so the suite exercises the tightest sending budget a deployment can set.
# AccountStandingTest covers the default of none.
config :tymeslot, :new_account_days, 7

# Force core router for tests
config :tymeslot, :router, TymeslotWeb.Router

# Test-only booking themes, which prove a new theme attaches without editing
# shared code. The fixture (test/support/fixture_theme/) is shaped unlike
# Quill and Rhythm; the showcase theme (test/support/showcase_theme/) offers
# the shared option groups no shipped theme offers yet, so their dashboard
# panels are reachable, and borrows the fixture's booking pages.
# Tymeslot.Themes.Catalog and TymeslotWeb.Themes.Core.Registry read this at
# compile time; no other environment sets it.
config :tymeslot, :extra_themes, [
  %{
    id: "97",
    key: :showcase,
    name: "Showcase",
    heading_style: :generic,
    customization_spec: Tymeslot.Test.ShowcaseThemeSpec,
    status: :beta,
    module: TymeslotWeb.Test.ShowcaseTheme.Theme
  },
  %{
    id: "96",
    key: :fixture_scroll,
    name: "Fixture Scroll",
    heading_style: :generic,
    customization_spec: Tymeslot.Test.JourneyFixtureSpec,
    status: :beta,
    module: TymeslotWeb.Test.JourneyFixtures.Scroll.Theme
  },
  %{
    id: "95",
    key: :fixture_talk,
    name: "Fixture Talk",
    heading_style: :generic,
    customization_spec: Tymeslot.Test.JourneyFixtureSpec,
    status: :beta,
    module: TymeslotWeb.Test.JourneyFixtures.Talk.Theme
  },
  %{
    id: "94",
    key: :fixture_express,
    name: "Fixture Express",
    heading_style: :generic,
    customization_spec: Tymeslot.Test.JourneyFixtureSpec,
    status: :beta,
    module: TymeslotWeb.Test.JourneyFixtures.Express.Theme
  },
  %{
    id: "93",
    key: :fixture_two,
    name: "Fixture Two",
    heading_style: :generic,
    customization_spec: Tymeslot.Test.JourneyFixtureSpec,
    status: :beta,
    module: TymeslotWeb.Test.JourneyFixtures.Two.Theme
  },
  %{
    id: "99",
    key: :fixture,
    name: "Fixture",
    heading_style: :generic,
    shows_intro: true,
    customization_spec: Tymeslot.Test.FixtureThemeSpec,
    status: :beta,
    module: TymeslotWeb.Test.FixtureTheme.Theme
  }
]

# What keeps one test run's database and upload directory apart from
# another's. A worktree sets MIX_TEST_PARTITION to its own suffix; a
# partitioned run (`mix precommit`, via Tymeslot.Precommit.Runner) needs that
# variable to be the bare partition number, so it hands the worktree suffix on
# as MIX_TEST_PARTITION_BASE and the two are joined here.
test_run_suffix =
  "#{System.get_env("MIX_TEST_PARTITION_BASE")}#{System.get_env("MIX_TEST_PARTITION")}"

# Upload directory for tests: a per-partition temp dir, cleaned up after the
# suite (see test_helper.exs). Keeps generated avatars/attachments out of the
# repo tree entirely.
config :tymeslot,
       :upload_directory,
       Path.join(System.tmp_dir!(), "tymeslot_test_uploads#{test_run_suffix}")

# Where ExUnit records failed tests for `mix test --failed`. Partitions running
# side by side would overwrite one shared manifest, so a partitioned run names
# one per partition in MIX_TEST_FAILURES_MANIFEST and gathers them into this
# default afterwards (Tymeslot.Precommit.FailedTests, which holds the same
# default path). Relative to the project being tested, which in the SaaS
# build, importing this file, is the SaaS repository.
config :ex_unit,
  failures_manifest_path:
    System.get_env("MIX_TEST_FAILURES_MANIFEST") ||
      Path.expand("_build/test/.mix_test_failures")

config :tymeslot, TymeslotWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("TEST_PORT") || "4002")],
  url: [
    host: "localhost",
    port: String.to_integer(System.get_env("TEST_PORT") || "4002"),
    scheme: "http"
  ],
  secret_key_base:
    System.get_env("SECRET_KEY_BASE") ||
      "j47WN/+e1mzK5Volysi74F0YKzItGcdYUBq3T5QjmnZDcAnsAJE28y5XCysI66kP",
  live_view: [signing_salt: "test_liveview_signing_salt"],
  session_signing_salt: "test_session_signing_salt",
  server: false

# Cheap proof-of-work so tests solve challenges instantly: Argon2's smallest
# memory, and one pass (two for "high", so the presets stay distinguishable).
# Enough verification slots that async tests verifying at once never find
# them all taken.
config :tymeslot, Tymeslot.Captcha.Altcha,
  costs: %{"low" => 1, "standard" => 1, "high" => 2},
  memory_cost: 8,
  max_concurrent_verifications: 64

# Data-at-rest encryption key, decoupled from SECRET_KEY_BASE. A fixed default is
# used in test; production supplies DATA_ENCRYPTION_KEY via runtime.exs.
config :tymeslot, Tymeslot.Security.Encryption,
  data_encryption_key:
    System.get_env("DATA_ENCRYPTION_KEY") ||
      "RsxoYoIVSu/K+QDV2yukDwTFD3wDyDSFxuGmoauNAX0FcXJF58dAz5LhEyiNqhFP"

# Configure the database.
# An async test holds exactly one sandbox connection for its whole lifetime
# (see Tymeslot.DataCase.setup_sandbox/1), so the pool is the hard ceiling on
# suite parallelism: Tymeslot.Test.SuiteConfig derives `max_cases` as
# `min(2 * schedulers, pool_size - 2)`, keeping two connections spare for
# checkouts made outside a case's own. The pool is therefore sized from the
# cases a run is meant to have: two per scheduler on a small host, and one per
# scheduler plus two (at least eight) on a larger one, where Postgres rather
# than the schedulers is what binds. Every pool connection is opened at boot,
# so a larger pool would only hold idle connections, once per test partition.
#
# The floor is for the synchronous race tests (Tymeslot.Test.RaceConductor):
# each contender commits on a connection of its own while the test holds its
# sandbox one, and the conductor checks out one more to count the contenders
# waiting on a lock. The largest race has five contenders, so seven at once,
# and a race left queueing for the pool can never reach the point it is
# staged at; the floor leaves headroom above that.
#
# TEST_DB_POOL_SIZE overrides it; `max_cases` then follows the override.
schedulers = System.schedulers_online()
async_cases = min(2 * schedulers, max(schedulers + 2, 8))
default_pool_size = max(async_cases + 2, 10)

test_pool_size =
  case System.get_env("TEST_DB_POOL_SIZE") do
    nil ->
      default_pool_size

    value ->
      case Integer.parse(value) do
        {int, _rest} -> int
        :error -> default_pool_size
      end
  end

config :tymeslot, Tymeslot.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "tymeslot_test#{test_run_suffix}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: test_pool_size,
  queue_target: 10_000,
  queue_interval: 10_000,
  # The queue budget above lets a checkout wait up to ten seconds before its
  # statement even starts, which leaves almost no margin under Ecto's default
  # 15_000 ms statement timeout: a saturated pool then fails a random test with
  # Postgrex 57014 (query_canceled) on an otherwise trivial INSERT. Nothing here
  # is a slow query, so raise the statement budget well clear of the queue
  # budget rather than cutting parallelism. The ownership window is raised for
  # the same reason: a case that queues repeatedly can exhaust the 60_000 ms
  # default and surface it as a confusing "owner exited" error instead.
  timeout: 30_000,
  ownership_timeout: 120_000,
  # Test data is thrown away, so a commit need not wait for its WAL flush. The
  # commits that remain (race-test contenders, unboxed runs, migrations) then
  # release their locks without a disk round trip. Per connection, so the dev
  # databases in the same cluster keep full durability.
  parameters: [synchronous_commit: "off"]

# Configure Oban for testing
# Queues are loaded at runtime in application.ex from :oban_queues config
config :tymeslot, Oban,
  repo: Tymeslot.Repo,
  pruner: [max_age: {1, :hour}],
  testing: :manual

# ErrorTracker stays off in tests: a test that exercises it switches it on
# for itself (and must then be async: false).
config :error_tracker, enabled: false

# The per-fingerprint throttle's counters are global, so they would carry a
# count from one test into the next; tests that exercise it switch it on.
config :tymeslot, :error_tracking_throttle, max_per_window: nil

# In test we don't send emails
config :tymeslot, Tymeslot.Mailer, adapter: Swoosh.Adapters.Test

# Disable swoosh api client
config :swoosh, :api_client, false

# Print only warnings and errors during test, but show structured metadata
# so test failures and capture_log/1 output retain correlation_id / user_id.
config :logger, level: :warning

config :logger, :default_formatter,
  format: "[$level] $message $metadata\n",
  metadata: [:request_id, :user_id, :correlation_id, :event, :domain, :reason]

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Mock configuration
config :tymeslot, :calendar_module, Tymeslot.CalendarMock
config :tymeslot, :email_service_module, Tymeslot.EmailServiceMock
config :tymeslot, :google_calendar_api_module, GoogleCalendarAPIMock
config :tymeslot, :outlook_calendar_api_module, OutlookCalendarAPIMock
config :tymeslot, :google_calendar_oauth_helper, Tymeslot.GoogleOAuthHelperMock
config :tymeslot, :outlook_calendar_oauth_helper, Tymeslot.OutlookOAuthHelperMock
config :tymeslot, :teams_oauth_helper, Tymeslot.TeamsOAuthHelperMock
config :tymeslot, :zoom_oauth_helper, Tymeslot.ZoomOAuthHelperMock
config :tymeslot, :http_client_module, Tymeslot.HTTPClientMock
config :tymeslot, :req_test_plug, {Req.Test, :tymeslot_http}
config :tymeslot, :transcoder, Tymeslot.Media.TranscoderMock
config :tymeslot, :health_check_module, Tymeslot.Integrations.HealthCheckMock

# Further stubs `TestMocks.setup_subscription_mocks/1` runs, as
# `{module, function}` pairs called with its opts. None for Core alone.
config :tymeslot, :test_subscription_mock_hooks, []

# Flag a CalDAV integration on the first rejected sync, so tests about what
# flagging does need not first fail the sync three times. The threshold itself
# is tested with its own value.
config :tymeslot, :caldav_reauth_after_failed_cycles, 1

# Configure email settings for test
from_email = System.get_env("EMAIL_FROM_ADDRESS") || "hello@tymeslot.app"

config :tymeslot, :email,
  from_name: System.get_env("EMAIL_FROM_NAME") || "Tymeslot",
  from_email: from_email,
  contact_recipient: System.get_env("EMAIL_CONTACT_RECIPIENT") || from_email,
  domain: System.get_env("PHX_HOST") || "tymeslot.app"

# Every SSO provider off, whatever the shell exports: config/runtime.exs
# does not read ENABLE_*_AUTH in test. Tests that need a provider on set
# `:social_auth` themselves (see `Tymeslot.AppSettingsEnvHelpers`).
config :tymeslot, :social_auth,
  google_enabled: false,
  github_enabled: false,
  oauth_enabled: false

# OAuth state secrets for test (signs/validates the `state` parameter).
# Tests typically mock State.validate/2, but OAuthStateGuard still reads
# these configs to pass them through, so they must be present.
config :tymeslot, :google_oauth, state_secret: "test-google-state-secret"
config :tymeslot, :outlook_oauth, state_secret: "test-outlook-state-secret"

# Booking analytics is enabled by default in the test suite so the analytics
# tests exercise the live path. Tests covering the disabled path override this
# per-test with `Application.put_env/3`.
config :tymeslot, :booking_analytics_enabled, true

# Write page views inline rather than in a fire-and-forget Task, so the write is
# owned by the test process. A supervised Task outlives the test that mounted the
# LiveView, and hits a torn-down sandbox connection with a
# `DBConnection.OwnershipError` that ExUnit reports but does not fail on.
config :tymeslot, :async_page_view_logging, false

# Resolve month availability inline rather than in a linked Task, so the result
# is owned by the test process. Both modes deliver the same `{ref, result}`
# message to the same handler at the same point in the LiveView lifecycle; what
# the inline mode removes is a task still in flight when a test ends, which is
# killed mid-query and takes the checked-out sandbox connection with it.
# `TymeslotWeb.Live.Scheduling.AvailabilityAsyncFetchTest` flips this back on to
# cover the task path itself.
config :tymeslot, :async_availability_fetch, false

# Enable all providers for testing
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
  demo: [enabled: false],
  debug: [enabled: false]
}

# Bot protection is off in tests unless a test turns it on
# Tests that exercise a provider set it themselves.
config :tymeslot, :captcha, signup_enabled: false, booking_enabled: false, provider: "none"

# The time-to-submit check is off in tests, which submit forms the moment they
# render; tests of the check turn it on themselves.
config :tymeslot, Tymeslot.Security.SubmitTiming, min_ms: 0

# The browser suite signs up in headless Chromium, so headless browsers are let
# through in tests; tests of the check turn it on themselves.
config :tymeslot, refuse_headless_signups: false

config :tymeslot, :stripe_connect_client_id, "ca_test"

# Stripe calls go to their own Req.Test stub, never retry with a delay, and
# name their operation in a header the test stubs match on.
config :tymeslot, Tymeslot.Integrations.Stripe,
  retry_base_ms: 0,
  req_options: [plug: {Req.Test, Tymeslot.Integrations.Stripe}],
  tag_requests: true

config :tymeslot, show_branding: true, branding_policy: Tymeslot.Branding.PolicyMock

# Browser suite (PhoenixTest.Playwright). otp_app names the app whose
# ecto_repos the case checks out; it passes the sandbox metadata to the
# browser in the user agent, so Phoenix.Ecto.SQL.Sandbox in the endpoint can
# route the browser's requests to the test's connection. base_url is set in
# test_helper.exs from TymeslotWeb.Endpoint.url/0, so it follows TEST_PORT.
#
# The Playwright driver and the Chromium build it drives come from
# assets/node_modules (`npm ci` in assets/, then `npx playwright install
# chromium`); `mix test.e2e` does both when they are missing. Screenshots and
# traces, which a test asks for with `@tag screenshot: true` or
# `@tag trace: true`, go to the system temp directory rather than into the
# checkout, where they would be left behind as untracked files. On CI every
# test records a trace, which is what the workflow's failure artefacts upload
# (there is no screenshot-on-failure mode); local runs record none unless a
# test asks. The timeout applies to every action and every waiting assertion.
config :phoenix_test,
  otp_app: :tymeslot,
  endpoint: TymeslotWeb.Endpoint,
  playwright: [
    assets_dir: Path.expand("../assets", __DIR__),
    timeout: 5_000,
    js_logger: TymeslotWeb.E2E.ConsoleLog,
    trace: System.get_env("CI") == "true",
    screenshot_dir: Path.join(System.tmp_dir!(), "tymeslot-screenshots"),
    trace_dir: Path.join(System.tmp_dir!(), "tymeslot-traces")
  ]

# A calendar grid write guardian left driving after its test's LiveView has
# gone gives up on writes that never answer within seconds, not minutes.
# `LeftoverProcesses` kills a test's guardians when it ends, so this only
# has to outlast the longest stretch a test holds a write unanswered, on a
# loaded machine too: a guardian that gives up early releases the events it
# lends, and the lending tests then see a kept edit start too soon.
config :tymeslot, Tymeslot.CalendarGrid.WriteGuardian, drain_timeout: 30_000
