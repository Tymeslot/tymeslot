defmodule TymeslotWeb.BrowserCase do
  @moduledoc """
  Test case for E2E browser tests, driven by Playwright through
  `PhoenixTest.Playwright`.

  Wraps `PhoenixTest.Playwright.Case` with project-specific setup: global Mox
  configuration, stateful component reset, factory imports, and a guard that
  fails the test on any uncaught exception or `console.error` in the page.

  The case checks out the Ecto sandbox itself and passes its metadata to the
  browser in the user agent, so `Phoenix.Ecto.SQL.Sandbox` in the endpoint
  routes the browser's requests to the test's connection. Tests receive the
  browser session as `conn` (a Playwright session, not a `Plug.Conn`) and use
  the `PhoenixTest` API on it.

  Per-test browser context options go in a tag, as Playwright takes them when
  it creates the context:

      @tag browser_context_opts: [timezone_id: "Asia/Kolkata"]
      @tag browser_context_opts: [permissions: ["clipboard-read"]]

  Application config a test needs goes in a tag too, keyed by app:

      @moduletag app_config: [tymeslot: [meeting_payments_enabled: true]]

  The case puts it before the browser context exists and restores it after
  the context has closed, so no LiveView the pages still hold can mount or
  reconnect under the restored values. `with_config/2` in a test's own
  `setup` restores first and the context closes after, leaving that window
  open.

  `@tag expected_page_errors: [...]` names the errors a test's page logs on
  purpose (see `TymeslotWeb.E2E.PageErrors`).

  `@tag trace: :open` records a Playwright trace and opens it in the trace
  viewer, and `@tag screenshot: true` saves a screenshot when the test ends.

  ## Usage

      use TymeslotWeb.BrowserCase, async: false
      @moduletag :e2e

      test "user can log in", %{conn: conn} do
        conn
        |> visit("/auth/login")
        |> wait_for_live()
        |> fill_in("Email", with: "user@example.com")
        ...
      end
  """

  use ExUnit.CaseTemplate

  alias Tymeslot.DataCase
  alias Tymeslot.TestMocks
  alias TymeslotWeb.E2E.PageErrors
  alias TymeslotWeb.E2EHelpers

  import Tymeslot.ConfigTestHelpers

  using do
    quote do
      use PhoenixTest.Playwright.Case

      import Tymeslot.Factory
      import TymeslotWeb.E2EHelpers

      # A domain sweep (`--only auth`) would otherwise run every browser test
      # it reaches, failing them where no Playwright server is running; see
      # `Tymeslot.Test.SuiteConfig.unless_included/1`.
      @moduletag skip: Tymeslot.Test.SuiteConfig.unless_included(:e2e)

      # After the Playwright case's own setup, which creates the session.
      setup {TymeslotWeb.BrowserCase, :prepare_session}
    end
  end

  setup tags do
    DataCase.reset_stateful_components(tags)

    # Force-disable legal agreements for Core E2E tests. A downstream overlay
    # can set enforce_legal_agreements: true, which overrides Core's test.exs
    # value when the suite runs under that overlay. The runtime override below
    # ensures Core E2E tests never see the legal gate.
    with_config(:tymeslot, :enforce_legal_agreements, false)

    # This setup runs before the Playwright case's, which creates the browser
    # context, so these restores run after the context has closed.
    for {app, config} <- Map.get(tags, :app_config, []), do: with_config(app, config)

    # Browser requests are handled by a different OS process than the test,
    # so Mox expectations must be set globally.
    Mox.set_mox_global(tags)
    TestMocks.setup_all_mocks()

    :ok
  end

  # Every session starts at this viewport, the size a test gets unless it
  # resizes; a test asking for another size resizes before its first visit.
  @default_viewport {1280, 800}

  @doc false
  @spec prepare_session(map()) :: :ok
  def prepare_session(%{conn: conn} = tags) do
    {width, height} = @default_viewport
    E2EHelpers.resize_window(conn, width, height)
    PageErrors.watch!(conn, Map.get(tags, :expected_page_errors, []))
  end
end
