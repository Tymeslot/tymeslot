defmodule TymeslotWeb.Components.FlagHelpersLoggingTest do
  # Lowers the global Logger level to read a debug line.
  use TymeslotWeb.ConnCase, async: false

  @moduletag :components
  @moduletag :ui
  @moduletag sync: :logger

  import Phoenix.LiveViewTest

  alias Tymeslot.Test.LogCapture
  alias TymeslotWeb.Components.FlagHelpers

  test "a missing flag, met on every render, is logged at debug only" do
    LogCapture.attach(logger_level: :debug, scope: :test)

    render_component(&FlagHelpers.safe_flag/1, country_code: :dza, class: "w-6 h-4")

    assert %{level: :debug} = LogCapture.await_log("Missing flag for country code")
  end
end
