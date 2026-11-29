defmodule TymeslotWeb.BrowserCase do
  @moduledoc """
  Test case for Wallaby-based E2E browser tests.

  Wraps `Wallaby.Feature` with project-specific setup: sandbox sharing,
  global Mox configuration, stateful component reset, and factory imports.

  Tests use the `feature` macro (from `Wallaby.Feature`) instead of `test`.
  The macro manages browser session lifecycle and injects `%{session: session}`.

  ## Usage

      use TymeslotWeb.BrowserCase
      @moduletag :e2e

      feature "user can log in", %{session: session} do
        session
        |> visit("/auth/login")
        |> fill_in(Query.text_field("email"), with: "user@example.com")
        ...
      end
  """

  use ExUnit.CaseTemplate

  alias Tymeslot.DataCase
  alias Tymeslot.TestMocks

  import Tymeslot.ConfigTestHelpers

  using do
    quote do
      use Wallaby.Feature

      import Tymeslot.Factory
      import TymeslotWeb.E2EHelpers
      import TymeslotWeb.E2E.Viewport, only: [fit_session: 1, resize_window: 3]
      import Wallaby.Browser, except: [resize_window: 3]
      import Wallaby.Query

      # Sizes are viewport sizes; see `TymeslotWeb.E2E.Viewport`. This runs
      # after `Wallaby.Feature`'s setup, which starts the sessions.
      setup context do
        fit_session(context)
      end

      # A domain sweep (`--only auth`) would otherwise run every browser test
      # it reaches, failing them where chromedriver is not running; see
      # `Tymeslot.Test.SuiteConfig.unless_included/1`.
      @moduletag skip: Tymeslot.Test.SuiteConfig.unless_included(:e2e)
    end
  end

  setup tags do
    # Do NOT call DataCase.setup_sandbox here — Wallaby.Feature handles sandbox
    # checkout itself (via otp_app + ecto_repos config) and passes the metadata
    # to the browser session. A double checkout would split the sandbox: factory
    # data would land in one connection while Phoenix.Ecto.SQL.Sandbox routes the
    # server to a different one, making inserted rows invisible to browser requests.
    DataCase.reset_stateful_components(tags)

    # Force-disable legal agreements for Core E2E tests. A downstream overlay
    # can set enforce_legal_agreements: true, which overrides Core's test.exs
    # value when the suite runs under that overlay. The runtime override below
    # ensures Core E2E tests never see the legal gate.
    with_config(:tymeslot, :enforce_legal_agreements, false)

    # Browser requests are handled by a different OS process than the test,
    # so Mox expectations must be set globally.
    Mox.set_mox_global(tags)
    TestMocks.setup_all_mocks()

    :ok
  end
end
