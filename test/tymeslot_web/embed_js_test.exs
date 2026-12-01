defmodule TymeslotWeb.EmbedJsTest do
  use ExUnit.Case, async: true
  @moduletag :utils

  alias Tymeslot.Locales

  @embed_js_source Path.expand("../../assets/js/embed.js", __DIR__)

  test "embed.js is declared as a publicly served static path" do
    # Ensures embed.js will be served by Plug.Static when assets are deployed.
    # If this is removed from static_paths, the widget will 404 for all embedders.
    assert "embed.js" in TymeslotWeb.static_paths()
  end

  # This guards a build asset's location, not application code, so there is no
  # Tymeslot function for it to call.
  # credo:disable-for-next-line Jump.CredoChecks.VacuousTest
  test "embed.js source file exists at the expected asset location" do
    assert File.exists?(@embed_js_source),
           "embed.js not found at #{@embed_js_source} — behavioral tests in embed.test.js depend on this file"
  end

  # The script cannot read the config, so it keeps its own copy of the
  # booking-only codes, which it never picks from the visitor's browser.
  test "embed.js lists exactly the configured booking-only locales" do
    [_declaration, list] =
      Regex.run(~r/const BOOKING_ONLY = \[([^\]]*)\];/, File.read!(@embed_js_source))

    codes = ~r/'([^']+)'/ |> Regex.scan(list) |> Enum.map(fn [_quoted, code] -> code end)

    booking_only =
      Enum.filter(Locales.supported_codes(:booking), &Locales.booking_only?/1)

    assert booking_only != []
    assert Enum.sort(codes) == Enum.sort(booking_only)
  end
end
