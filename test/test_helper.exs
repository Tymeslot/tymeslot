# Configure Swoosh for testing
Application.put_env(:swoosh, :api_client, false)
Application.put_env(:tymeslot, Tymeslot.Mailer, adapter: Swoosh.Adapters.Test)

# Start Ecto sandbox - ensure Repo is ready first
{:ok, _result} = Application.ensure_all_started(:tymeslot)

# Run the suite as an established install, so sign-ups skip the first-user
# admin bootstrap's lock (see Tymeslot.Test.AdminBootstrapHelpers).
Tymeslot.Test.AdminBootstrapHelpers.close!()

# Clear out jobs a migration committed (see Tymeslot.Test.SuiteConfig).
Tymeslot.Test.SuiteConfig.discard_committed_jobs!()

# Keep enqueued jobs' ids apart from the ones Oban.Testing makes up (see
# Tymeslot.Test.SuiteConfig).
Tymeslot.Test.SuiteConfig.separate_job_ids!()

Ecto.Adapters.SQL.Sandbox.mode(Tymeslot.Repo, :manual)

# Mox mocks are defined once, at compile time, in
# test/support/mocks/defmocks.ex.

# Analytics: collect emitted events across the suite; assert completeness only
# under ANALYTICS_COMPLETENESS=1 (see Tymeslot.Test.SuiteConfig).
Tymeslot.Test.SuiteConfig.setup_analytics_completeness(
  Tymeslot.Analytics.TestCollector,
  Tymeslot.Analytics.Contract
)

Tymeslot.Test.SuiteConfig.cleanup_uploads_after_suite()
Tymeslot.Test.SuiteConfig.setup_log_capture()

ExUnit.start()

# The bound for a bare `assert_receive` and for `render_async/1`, which reads
# it. ExUnit's 100 ms default is far too little for a message from another
# process on a loaded machine: the gate runs one scheduler per partition on a
# CPU quota it can oversubscribe, so a whole node can stall for 100 ms at a
# time. A passing assertion returns as soon as its message arrives, so a long
# bound costs nothing. Absence checks (`refute_receive`) keep their own short
# default.
base_config = [
  capture_log: true,
  exclude: Tymeslot.Test.SuiteConfig.default_exclude_tags(),
  formatters: Tymeslot.Test.SuiteConfig.formatters(),
  assert_receive_timeout: 5_000
]

exunit_config =
  case Tymeslot.Test.SuiteConfig.max_cases() do
    nil -> base_config
    max_cases -> Keyword.put(base_config, :max_cases, max_cases)
  end

ExUnit.configure(exunit_config)

# Start the Playwright driver for E2E browser tests
if System.get_env("E2E") == "true" do
  Application.put_env(:phoenix_test, :base_url, TymeslotWeb.Endpoint.url())

  # The browser console goes to a file rather than stdout. LiveView turns its
  # own client-side debug logging on whenever the page is served from
  # localhost, so every mount and every diff would be echoed through the
  # logger, burying the ExUnit output (and the failure it is there to show)
  # under thousands of "received diff - Object" lines. JavaScript errors also
  # fail the test that raised them (`TymeslotWeb.E2E.PageErrors`), so nothing
  # diagnostic is lost by moving the stream off the terminal.
  console_log_path = Path.join(System.tmp_dir!(), "tymeslot-e2e-console.log")
  TymeslotWeb.E2E.ConsoleLog.open!(console_log_path)
  IO.puts("E2E browser console: #{console_log_path}")

  # The Playwright driver, and so the browser it launches, inherit this
  # environment; see the file for why. A FONTCONFIG_FILE already set wins.
  # Chromium on macOS does not read fontconfig, and is unaffected.
  if System.get_env("FONTCONFIG_FILE") in [nil, ""] do
    System.put_env("FONTCONFIG_FILE", Path.expand("support/e2e/fonts.conf", __DIR__))
  end

  {:ok, _pid} = PhoenixTest.Playwright.Supervisor.start_link()
end
