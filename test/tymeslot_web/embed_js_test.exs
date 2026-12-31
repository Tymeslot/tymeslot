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

  # The script cannot read the server's catalogues, so it carries its own
  # words for every language a booking page can be in, keyed by lowercase tag.
  test "embed.js has words for exactly the booking locales" do
    [_declaration, strings] =
      Regex.run(~r/const STRINGS = \{\n(.*?)\n  \};/s, File.read!(@embed_js_source))

    keys =
      ~r/^    '?([a-z-]+)'?: \{$/m
      |> Regex.scan(strings, capture: :all_but_first)
      |> List.flatten()

    tags = Enum.map(Locales.supported_codes(:booking), &String.downcase(Locales.bcp47(&1)))

    assert Enum.sort(keys) == Enum.sort(tags)
  end
end
