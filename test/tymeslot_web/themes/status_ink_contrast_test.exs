defmodule TymeslotWeb.Themes.StatusInkContrastTest do
  @moduledoc """
  The status colours Paper and Folio mix from a fixed hue and the palette's
  text colour read as text (WCAG AA) in every palette and each of its sets:
  the success, warning and danger inks on the card and the canvas, and the
  seat badges' inks on their own washes.
  """

  # The test reads shipped stylesheets, not application code.
  # credo:disable-for-this-file Jump.CredoChecks.VacuousTest

  use ExUnit.Case, async: true

  @moduletag :themes
  @moduletag :unit

  alias Tymeslot.ThemeCustomizations.FolioSpec
  alias Tymeslot.ThemeCustomizations.Options.Palette
  alias Tymeslot.ThemeCustomizations.PaperSpec
  alias Tymeslot.ThemeCustomizations.Specs
  alias Tymeslot.Utils.Colour

  # WCAG 2.2 SC 1.4.3, normal-size text.
  @aa 4.5

  @status_pairs for ink <- ~w(--theme-success --theme-warning --theme-danger),
                    ground <- ~w(--theme-surface --theme-canvas),
                    do: {ink, ground}

  @seat_pairs for level <- ~w(green amber red), do: {"--seat-#{level}", "--seat-#{level}-bg"}

  for {theme, spec} <- [paper: PaperSpec, folio: FolioSpec] do
    test "#{theme}'s status inks read on the card and the canvas in every palette" do
      assert unreadable(unquote(theme), unquote(spec), @status_pairs) == []
    end

    test "#{theme}'s seat badges read on their washes in every palette" do
      assert unreadable(unquote(theme), unquote(spec), @seat_pairs) == []
    end
  end

  defp unreadable(theme, spec, pairs) do
    declared = declarations(theme)
    schemes = Specs.group(spec, Palette).schemes
    sets = palette_sets(spec, schemes)

    assert schemes != []
    assert sets |> Enum.map(&elem(&1, 0)) |> Enum.uniq() == schemes

    for {scheme, mode, palette} <- sets,
        # The page's style block overrides the stylesheet's defaults.
        vars = Map.merge(declared, palette),
        {ink, ground} <- pairs,
        ratio =
          Colour.contrast_ratio(resolve("var(#{ink})", vars), resolve("var(#{ground})", vars)),
        ratio < @aa,
        do: {scheme, mode, ink, ground, Float.round(ratio, 2)}
  end

  defp declarations(theme) do
    css = File.read!("assets/css/scheduling/themes/#{theme}/modules/variables.css")

    ~r/^\s*(--[\w-]+):\s*([^;]+);/m
    |> Regex.scan(css, capture: :all_but_first)
    |> Map.new(&List.to_tuple/1)
  end

  # A scheme with no dark set of its own has an empty one, which is left out.
  defp palette_sets(spec, schemes) do
    defaults = Map.new(spec.defaults(), fn {key, value} -> {Atom.to_string(key), value} end)

    for scheme <- schemes,
        tokens = spec.tokens(Map.put(defaults, "color_scheme", scheme), %{}),
        {mode, vars} <- [light: tokens.vars, dark: tokens.dark_vars],
        vars != %{},
        do: {scheme, mode, vars}
  end

  # What the browser computes for the forms these tokens take: a hex colour,
  # `var(--name)` and `color-mix(in srgb, <colour> <share>%, <colour>)`.
  defp resolve("#" <> _digits = hex, _vars), do: hex

  defp resolve("var(" <> rest, vars),
    do: resolve(Map.fetch!(vars, String.trim_trailing(rest, ")")), vars)

  defp resolve("color-mix(" <> _rest = value, vars) do
    [_match, colour, percent, other] =
      Regex.run(~r/^color-mix\(in srgb, (\S+) (\d+)%, (\S+)\)$/, value)

    share = String.to_integer(percent) / 100

    [colour, other]
    |> Enum.map(&(&1 |> resolve(vars) |> Colour.parse_hex() |> Tuple.to_list()))
    |> Enum.zip_with(fn [from, to] -> round(from * share + to * (1 - share)) end)
    |> List.to_tuple()
    |> Colour.to_hex()
  end
end
