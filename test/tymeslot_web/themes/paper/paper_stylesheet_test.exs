defmodule TymeslotWeb.Themes.Paper.PaperStylesheetTest do
  @moduledoc """
  Paper's stylesheet against its spec: the status inks `variables.css` mixes
  from a fixed hue and the palette's text colour read as text (WCAG AA) on
  the card and the canvas, in every palette and both of its sets.
  """

  # The test reads a shipped stylesheet, not application code.
  # credo:disable-for-this-file Jump.CredoChecks.VacuousTest

  use ExUnit.Case, async: true

  @moduletag :themes
  @moduletag :unit

  alias Tymeslot.ThemeCustomizations.Options.Palette
  alias Tymeslot.ThemeCustomizations.PaperSpec
  alias Tymeslot.ThemeCustomizations.Specs
  alias Tymeslot.Utils.Colour

  @variables "assets/css/scheduling/themes/paper/modules/variables.css"

  # WCAG 2.2 SC 1.4.3, normal-size text.
  @aa 4.5

  for name <- ~w(success warning danger) do
    test "the #{name} ink reads on every palette's card and canvas, light and dark" do
      {hue, share} = status_mix(unquote(name))
      sets = palette_sets()

      # Every palette has a light and a dark set.
      assert length(sets) == 2 * length(Specs.group(PaperSpec, Palette).schemes)

      failures =
        for {scheme, mode, vars} <- sets,
            ink = mix(hue, share, vars["--theme-text"]),
            ground <- ["--theme-surface", "--theme-canvas"],
            ratio = Colour.contrast_ratio(ink, vars[ground]),
            ratio < @aa,
            do: {scheme, mode, ground, Float.round(ratio, 2)}

      assert failures == []
    end
  end

  # The hue and its share in `--theme-<name>: color-mix(in srgb, <hue> <share>%, var(--theme-text))`.
  defp status_mix(name) do
    pattern =
      ~r/^\s*--theme-#{name}: color-mix\(in srgb, (#[0-9a-f]{6}) (\d+)%, var\(--theme-text\)\);/m

    assert [_match, hue, percent] = Regex.run(pattern, File.read!(@variables))
    {hue, String.to_integer(percent) / 100}
  end

  defp palette_sets do
    defaults = Map.new(PaperSpec.defaults(), fn {key, value} -> {Atom.to_string(key), value} end)

    for scheme <- Specs.group(PaperSpec, Palette).schemes,
        tokens = PaperSpec.tokens(Map.put(defaults, "color_scheme", scheme), %{}),
        {mode, vars} <- [light: tokens.vars, dark: tokens.dark_vars],
        do: {scheme, mode, vars}
  end

  # What the browser computes for `color-mix(in srgb, hue share, text)`.
  defp mix(hue, share, text) do
    [Colour.parse_hex(hue), Colour.parse_hex(text)]
    |> Enum.map(&Tuple.to_list/1)
    |> Enum.zip_with(fn [from, to] -> round(from * share + to * (1 - share)) end)
    |> List.to_tuple()
    |> Colour.to_hex()
  end
end
