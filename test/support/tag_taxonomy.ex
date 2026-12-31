defmodule Tymeslot.Test.TagTaxonomy do
  @moduledoc """
  Canonical taxonomy of allowed `@moduletag` values for test modules.

  This is the **single source of truth** for test tags across the entire project.
  `CredoChecks.TestModuleTagRequired` fetches the allowed list from here at runtime,
  so adding or renaming a tag only requires a change in this file.

  ## Tag Categories

  | Category          | Purpose                                                        |
  |-------------------|----------------------------------------------------------------|
  | Domain / area     | Which business domain or feature the tests cover               |
  | Web layer         | Which web-layer concern the tests exercise                     |
  | Test type / layer | What kind of tests these are (unit, integration, schema, etc.) |
  | Special / env     | Tags used for selective exclusion or CI environment control    |

  One tag in the last category runs the other way round: `:cross_tenant` is never
  excluded, and exists so the authorization tests scattered across several
  feature areas can be run as one slice.

  ## Every Test Module Needs a Domain Tag

  `CredoChecks.TestModuleTagRequired` requires at least one tag from the
  **domain** category, not merely one from the taxonomy. The other categories
  are orthogonal to subject matter: `:unit`, `:live` and `:components` say how a
  test is written or which layer it exercises, and they are spread across every
  feature, so they cannot answer "which tests cover payments?". Targeted runs
  (`mix test --only payments`, `mix test.affected`) select on the domain
  category alone, so a module with no domain tag is unreachable by any of them.

  ## Adding a New Tag

  1. Append the atom to the relevant section in `@taxonomy` below.
  2. Add a brief description in the table above.
  3. Commit the change — the Credo check will accept it automatically on the next run.

  ## Keeping in Sync with `test_helper.exs`

  Tags listed under `:special` that are excluded by default in `ExUnit.configure`
  (e.g. `:calendar_integration`, `:stripe_live`, `:e2e`) must remain present here
  so they are still validated by the Credo check.
  """

  @taxonomy %{
    domain: [
      # Core scheduling & user features
      :analytics,
      :auth,
      :automation,
      :availability,
      :bookings,
      :calendar,
      :dashboard,
      :database,
      :demo,
      :docs,
      :emails,
      :i18n,
      :infrastructure,
      :integrations,
      :legal,
      :mailer,
      :marketing,
      :meetings,
      :meeting_types,
      :notifications,
      :onboarding,
      :payments,
      :polls,
      :profiles,
      :scheduling,
      :security,
      :themes,
      :ui,
      :utils,
      :video,
      :workers,
      :seo,
      :slack,
      :telegram,
      :custom_fields,
      :webhooks,
      # The project's own tooling: mix tasks, the precommit runner, the custom
      # Credo checks. A domain rather than a test type, because it names what
      # the tests are about, not how they are written.
      :dev_support
    ],
    web_layer: [
      :components,
      :controllers,
      :live,
      :plugs,
      :hooks
    ],
    test_type: [
      :unit,
      :integration,
      :schema,
      :queries,
      :migrations
    ],
    special: [
      # Excluded by default in ExUnit.configure — keep in sync with test_helper.exs
      :calendar_integration,
      :stripe_live,
      # Social sign-in (Google, GitHub), and reCAPTCHA on sign-up and booking.
      # Run by default like any other test; the tags name the two slices, which
      # the nightly `excluded-suites.yml` workflow also runs by name.
      :oauth_integration,
      :backup_tests,
      # General-purpose exclusion / environment markers
      :external,
      :integration_test,
      # Tests that push a forged event or a foreign object id at an authenticated
      # surface and assert it is refused. Not excluded from any run — the point of
      # the tag is the opposite, `mix test --only cross_tenant` as a slice worth
      # running before a release. A path-based selection cannot find these: the
      # regression they guard against arrives as a *new caller* in an unrelated
      # file, which is exactly what `mix test.affected` will not select.
      :cross_tenant,
      # Guards that span both repositories, and so can only run from the SaaS
      # checkout (see tymeslot-saas/test/cross_repo/)
      :cross_repo,
      # Browser-based E2E tests — run with E2E=true mix test --only e2e
      :e2e,
      # Destructive migration tests — run with mix test --include migrations
      :migrations,
      # Needs the git-cliff binary — excluded only where it isn't installed
      # (see Tymeslot.Test.SuiteConfig)
      :git_cliff,
      # Needs a real outbound HTTP proxy plus internet access — run with
      # HTTPS_PROXY=... mix test --only proxy_integration
      :proxy_integration,
      # Compares .pot catalogues against source by running gettext extraction in
      # a subprocess, which force-recompiles the app it extracts from. That is
      # ~100s, and was the largest single cost in the suite that owns these
      # tests, so they are excluded by default and run on a schedule instead —
      # run with mix test --only catalogue_freshness
      :catalogue_freshness,
      # Fetches IANA's TLD list over the network to check priv/tlds.json has
      # not gone stale — run with mix test --only tld_freshness
      :tld_freshness,
      # Fetches IANA's latest time zone release to check the vendored tz data
      # has not gone stale — run with mix test --only tz_freshness
      :tz_freshness,
      # Fetches the upstream list of throwaway email domains to check
      # priv/disposable_email/domains.txt has not fallen far behind — run with
      # mix test --only disposable_freshness
      :disposable_freshness,
      # Fetches the Cloudron App Store package's Dockerfile to check it has not
      # drifted from Dockerfile.docker — run with
      # mix test --only cloudron_package_freshness
      :cloudron_package_freshness
    ]
  }

  @doc """
  Returns a flat list of every allowed tag atom across all categories.

  Called by `CredoChecks.TestModuleTagRequired` at runtime.
  """
  @spec all() :: [atom()]
  def all do
    @taxonomy
    |> Map.values()
    |> List.flatten()
  end

  # Why a module runs `async: false`, given as `@moduletag sync: <reason>` (or a
  # list of them) and required by `CredoChecks.TestSyncReasonRequired`. Each but
  # `:timing` is node-wide state a concurrent test would see or disturb.
  @sync_reasons [
    # Writes application env that a scoped override cannot reach: a key a
    # library reads, or one read outside the test's process tree
    :app_env,
    # Sets OS environment variables (`System.put_env/2`) that a scoped override
    # cannot reach: read by `config/runtime.exs`, a migration or a library
    :system_env,
    # Trips or resets a VM-wide circuit breaker
    :breaker,
    # Patches a module with :meck, which replaces it for every process
    :meck,
    # Puts Mox into global mode
    :mox_global,
    # Collects every process's mail (Swoosh's `:shared_test_process`)
    :mailbox,
    # Changes the Logger level or handlers, or asserts on logs captured from
    # every process rather than with `LogCapture`'s `scope: :test`
    :logger,
    # Attaches a node-wide `:telemetry` handler other than `TelemetryCapture`'s
    :telemetry,
    # Uses a named process, ETS table, cache or `:persistent_term` entry that
    # other tests use too, or code loaded node-wide
    :global_state,
    # Writes files at a path other tests use
    :file_system,
    # Deletes or changes rows the migrations seed, holding up every concurrent
    # test that touches them until its transaction ends
    :seeded_rows,
    # Puts the SQL sandbox into shared mode
    :sandbox,
    # Changes the database schema
    :migrations,
    # Drives a browser against the running endpoint
    :browser,
    # Heavy enough, or close enough to a timeout, that sharing the CPU with
    # the parallel suite makes it fail under load
    :timing
  ]

  @doc """
  The reasons a test module may give for running `async: false`; see
  `CredoChecks.TestSyncReasonRequired`.
  """
  @spec sync_reasons() :: [atom()]
  def sync_reasons, do: @sync_reasons

  @doc """
  Returns the taxonomy map grouped by category, for documentation and tooling.
  """
  @spec by_category() :: %{atom() => [atom()]}
  def by_category, do: @taxonomy
end
