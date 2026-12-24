defmodule Tymeslot.Test.SuiteConfig do
  @moduledoc """
  Shared `test_helper.exs` wiring, reusable by any project that depends on
  Core.

  Keeps the parallelism sizing, default tag exclusions, and analytics
  completeness gate in one place instead of copy-pasted per project, so the
  suites can't drift on how many cases they run or which tags they skip.
  """

  alias Oban.Job
  alias Tymeslot.Repo
  alias Tymeslot.Test.HtmlFailureFormatter
  alias Tymeslot.Test.LogCapture

  # See `separate_job_ids!/0`.
  @first_enqueued_job_id 1_000_000_000_000

  # Slow/external suites are opt-in — run them explicitly with `--include`
  # (or `--only`), e.g. `mix test --only e2e`.
  @default_exclude_tags [
    backup_tests: true,
    oauth_integration: true,
    calendar_integration: true,
    stripe_live: true,
    e2e: true,
    migrations: true,
    proxy_integration: true,
    catalogue_freshness: true,
    tld_freshness: true,
    tz_freshness: true,
    disposable_freshness: true,
    cloudron_package_freshness: true
  ]

  @doc """
  Default `:exclude` tags every suite skips unless explicitly included.

  `:catalogue_freshness` differs from its neighbours: it needs no external
  service, only a great deal of time. Those tests run gettext extraction in a
  subprocess to compare .pot catalogues against source, which force-recompiles
  the app being extracted from, and at ~100s they were the single largest cost
  in the suite that owns them. Excluding them keeps the guarantee on a schedule
  rather than on every local run.

  `:tld_freshness` and `:tz_freshness` need outbound network access to IANA,
  `:disposable_freshness` to GitHub and publicsuffix.org, and
  `:cloudron_package_freshness` to git.cloudron.io, which a local run
  cannot be assumed to have and which would make the suite fail offline for a
  reason that has nothing to do with the change under test.

  `:git_cliff` is excluded only where the binary is missing, so the changelog
  config tests run by default for anyone able to cut a release (and in the
  release workflow, which installs git-cliff) and are skipped elsewhere rather
  than failing. ExUnit prints the exclusion at the top of the run, so the skip
  is visible rather than silent.
  """
  @spec default_exclude_tags() :: keyword()
  def default_exclude_tags do
    case System.find_executable("git-cliff") do
      nil -> Keyword.put(@default_exclude_tags, :git_cliff, true)
      _found -> @default_exclude_tags
    end
  end

  @doc """
  The `:skip` value for a module in a default-excluded suite: `false` when the
  run asked for the suite, a reason otherwise.

  ExUnit lets an include override an exclude, so a domain sweep such as
  `mix test --only calendar` also runs the Nextcloud and Baikal suites, which
  carry `:calendar` beside `:calendar_integration`, and fails them on a machine
  without those servers. A module tagged

      @moduletag :calendar_integration
      @moduletag skip: SuiteConfig.unless_included(:calendar_integration)

  is reported as skipped by such a sweep and still runs under
  `--only calendar_integration` or `--include calendar_integration`. A run that
  names a test by line (`path:LINE`) also counts as asking for it.

  It reads the `:include` filters `mix test` configures before it compiles the
  test files, so it must be called from a module attribute, at compile time. A
  tag not excluded by default (`:git_cliff` where the binary is installed)
  never skips.
  """
  @spec unless_included(atom(), list()) :: false | String.t()
  def unless_included(tag, include \\ Keyword.get(ExUnit.configuration(), :include, []))
      when is_atom(tag) do
    if Keyword.has_key?(default_exclude_tags(), tag) and
         not Enum.any?(include, &opts_in?(&1, tag)) do
      "#{tag} suite: run it with --only #{tag}"
    else
      false
    end
  end

  defp opts_in?(tag, tag), do: true
  defp opts_in?({tag, _value}, tag), do: true
  defp opts_in?({:location, _location}, _tag), do: true
  defp opts_in?(_filter, _tag), do: false

  @doc """
  The configured ExUnit formatters with `ExUnit.CLIFormatter` swapped for
  `Tymeslot.Test.HtmlFailureFormatter`, so a failed `html =~` prints an excerpt
  rather than the whole page. Any `--formatter` given on the command line is
  kept.
  """
  @spec formatters() :: [module()]
  def formatters do
    for formatter <- ExUnit.configuration()[:formatters] do
      if formatter == ExUnit.CLIFormatter, do: HtmlFailureFormatter, else: formatter
    end
  end

  @doc """
  Concurrency cap for ExUnit. Honours `TEST_MAX_CASES`, otherwise one case per
  scheduler, bounded by the DB pool (min 2). Returns `nil` when `TEST_MAX_CASES`
  is set but unparseable, letting the caller fall back to the ExUnit default.
  """
  @spec max_cases() :: pos_integer() | nil
  def max_cases do
    case System.get_env("TEST_MAX_CASES") do
      nil ->
        default_max_cases()

      value ->
        case Integer.parse(value) do
          {int, _rest} -> int
          :error -> nil
        end
    end
  end

  # An async case checks out one sandbox connection and holds it for its whole
  # lifetime, so the pool is the ceiling; two are left spare for checkouts made
  # outside a case's own owner. Cases spend most of their time waiting on
  # Postgres rather than on CPU, so the scheduler term oversubscribes (matching
  # ExUnit's own default) and the pool is what actually binds on a derived pool.
  @spec default_max_cases() :: pos_integer()
  defp default_max_cases do
    pool_size =
      :tymeslot
      |> Application.get_env(Tymeslot.Repo, [])
      |> Keyword.get(:pool_size, 10)

    (System.schedulers_online() * 2)
    |> min(pool_size - 2)
    |> max(2)
  end

  @doc """
  Starts the analytics `collector`, attaches it, and — only under
  `ANALYTICS_COMPLETENESS=1` — registers an after-suite assertion that every
  event in `registry` fired. Partial/focused runs won't exercise every flow, so
  the assertion is gated off for them.
  """
  @spec setup_analytics_completeness(module(), module()) :: :ok
  def setup_analytics_completeness(collector, registry) do
    {:ok, _collector} = collector.start_link()
    collector.attach()

    if System.get_env("ANALYTICS_COMPLETENESS") == "1" do
      ExUnit.after_suite(fn _result ->
        collector.assert_complete!(registry.registry())
        :ok
      end)
    end

    :ok
  end

  @doc """
  Installs the suite-wide `Tymeslot.Test.LogCapture` handler, and registers an
  after-suite check that fails the run if any `:logger` handler id ended up
  listed twice.

  A duplicated id means `:logger` called that handler twice per event for the
  rest of the run, so every test counting log lines after that point failed for
  a reason none of them could show. The check names the cause instead; see the
  `LogCapture` moduledoc for the race that produces it.
  """
  @spec setup_log_capture() :: :ok
  def setup_log_capture do
    :ok = LogCapture.install()

    ExUnit.after_suite(fn _result ->
      ids = :logger.get_handler_ids()

      if ids != Enum.uniq(ids) do
        raise "the :logger handler list is corrupted, some ids appear twice: #{inspect(ids)}. " <>
                "A test added or removed a :logger handler while others were running; " <>
                "see Tymeslot.Test.LogCapture."
      end

      :ok
    end)

    :ok
  end

  @doc """
  Deletes every Oban job committed to the test database, outside any sandbox.

  Tests insert jobs inside their sandbox transaction, so nothing they enqueue
  survives them. What does survive is a job a migration inserts (see
  `Tymeslot.Workers.UploadMetadataSweepWorker`), which `test_helper.exs`
  commits when it migrates the database; left in place, it would show up in
  every `all_enqueued/1` and every drain of its queue. Run from
  `test_helper.exs`, after migrating and before the sandbox goes manual.
  """
  @spec discard_committed_jobs!() :: :ok
  def discard_committed_jobs! do
    {_count, _rows} = Repo.delete_all(Job)
    :ok
  end

  @doc """
  Starts the ids of enqueued Oban jobs far above any id
  `Oban.Testing.perform_job/3` makes up.

  A performed job has no row, only an id from `System.unique_integer/1`. That
  counter and the table's sequence cover the same small numbers, so without
  the gap a worker that rereads its own row by id
  (`Tymeslot.Workers.SyncRequest.rerun_if_requested/2`) now and then finds
  another job's. The sequence never moves back, so concurrent runs on one
  database are safe.
  """
  @spec separate_job_ids!() :: :ok
  def separate_job_ids! do
    Repo.query!(
      "SELECT setval('oban_jobs_id_seq', GREATEST(last_value, $1)) FROM oban_jobs_id_seq",
      [@first_enqueued_job_id]
    )

    :ok
  end

  @doc """
  Registers an after-suite hook that removes the temp upload directory the run
  wrote avatars/attachments into, so nothing leaks between runs or into the repo.
  """
  @spec cleanup_uploads_after_suite() :: :ok
  def cleanup_uploads_after_suite do
    ExUnit.after_suite(fn _result ->
      case Application.get_env(:tymeslot, :upload_directory) do
        nil -> :ok
        dir -> File.rm_rf(dir)
      end

      :ok
    end)

    :ok
  end
end
