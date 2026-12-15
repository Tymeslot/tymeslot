defmodule Tymeslot.Emails.Shared.Styles.BrandPaletteTest do
  use ExUnit.Case, async: true

  @moduletag :emails

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Emails.Branding
  alias Tymeslot.Emails.Shared.Styles.BrandPalette
  alias Tymeslot.Emails.Shared.Styles.Tokens
  alias Tymeslot.Utils.Colour

  doctest Tymeslot.Emails.Shared.Styles.BrandPalette

  describe "derive/1" do
    test "returns nil for anything that is not a hex colour" do
      assert BrandPalette.derive(nil) == nil
      assert BrandPalette.derive("") == nil
      assert BrandPalette.derive("turquoise") == nil
    end

    test "keeps the seed verbatim as the accent" do
      assert %{accent: "#7c3aed"} = BrandPalette.derive("#7c3aed")
    end

    test "normalises the seed before using it" do
      assert %{accent: "#7c3aed"} = BrandPalette.derive("#7C3AED")
    end

    test "reproduces the hand-tuned ink and tint closely enough to be invisible" do
      derived = BrandPalette.derive("#14b8a6")

      # Not an equality assertion: the transforms are calibrated against the
      # hand-tuned values rather than fitted to them exactly. What matters is
      # that seeding with the stock accent does not visibly change the emails.
      #
      # `deep` is asserted separately below: `Branding.stock_family/0` now
      # ships a hand-tuned deep that already clears 4.5:1 against band text
      # (unlike the old "#0d9488", which only managed ≈3.52:1), so re-deriving
      # from the stock accent lands close to it rather than diverging.
      assert derived.accent == "#14b8a6"
      assert Colour.contrast_ratio(derived.ink, "#0f5954") <= 1.05
      assert Colour.contrast_ratio(derived.tint, "#e1f7f3") <= 1.05
    end

    test "darkens the stock accent's deep token past the hand-tuned value to clear 4.5:1" do
      derived = BrandPalette.derive("#14b8a6")

      # `Branding.stock_family/0` (what an instance with no configured accent
      # actually renders with) is unaffected: it is returned verbatim and
      # never reaches `derive/1`. This only applies to an admin who
      # explicitly retypes the stock hex as their own accent.
      assert Colour.contrast_ratio(BrandPalette.band_text(), derived.deep) >= 4.5
    end

    test "derives a tint light enough and an ink dark enough to read as a pair" do
      %{ink: ink, tint: tint} = BrandPalette.derive("#7c3aed")

      assert Colour.contrast_ratio(ink, tint) >= 4.5
    end

    test "keeps band text legible on the derived deep colour" do
      %{deep: deep} = BrandPalette.derive("#7c3aed")

      assert Colour.contrast_ratio(BrandPalette.band_text(), deep) >= 4.5
    end
  end

  describe "family/0" do
    test "returns the stock family verbatim, bypassing the clamp, when no accent is configured" do
      without_scoped_config(:tymeslot, :email_brand_accent)

      assert BrandPalette.family() == Branding.stock_family()
    end
  end

  describe "contrast clamping" do
    # A pale yellow is the case the clamp exists for: derived naively, both the
    # band and the badge text would be unreadable.
    @pale_seed "#f5d90a"

    test "darkens the deep token until band text clears the normal-text bar" do
      %{deep: deep} = BrandPalette.derive(@pale_seed)

      assert Colour.contrast_ratio(BrandPalette.band_text(), deep) >= 4.5
    end

    test "darkens the ink token until body text clears the normal-text bar" do
      %{ink: ink, tint: tint} = BrandPalette.derive(@pale_seed)

      assert Colour.contrast_ratio(ink, tint) >= 4.5
    end

    test "holds for every seed across the hue wheel" do
      for hue <- 0..350//10 do
        seed = Colour.hsl_to_hex({hue * 1.0, 0.9, 0.6})
        %{deep: deep, ink: ink, tint: tint} = BrandPalette.derive(seed)

        assert Colour.contrast_ratio(BrandPalette.band_text(), deep) >= 4.5,
               "band text fails on seed #{seed}"

        assert Colour.contrast_ratio(ink, tint) >= 4.5, "badge text fails on seed #{seed}"
      end
    end
  end

  describe "with_seed/2" do
    test "the seed outranks the instance accent, only while the function runs" do
      with_scoped_config(:tymeslot, :email_brand_accent, "#e11d48")

      assert BrandPalette.with_seed("#7c3aed", &BrandPalette.family/0) ==
               BrandPalette.derive("#7c3aed")

      assert BrandPalette.family() == BrandPalette.derive("#e11d48")
    end

    test "no seed, or an unparseable one, leaves the instance accent in force" do
      with_scoped_config(:tymeslot, :email_brand_accent, "#e11d48")
      instance = BrandPalette.derive("#e11d48")

      assert BrandPalette.with_seed(nil, &BrandPalette.family/0) == instance
      assert BrandPalette.with_seed("nonsense", &BrandPalette.family/0) == instance
    end

    test "the seed is dropped when the function raises" do
      without_scoped_config(:tymeslot, :email_brand_accent)

      assert_raise RuntimeError, fn ->
        BrandPalette.with_seed("#7c3aed", fn -> raise "render failed" end)
      end

      assert BrandPalette.family() == Branding.stock_family()
    end

    test "amber and rose keep their meaning whatever the seed" do
      fixed = {Tokens.intent(:alert), Tokens.intent(:cancelled)}

      assert BrandPalette.with_seed("#7c3aed", fn ->
               {Tokens.intent(:alert), Tokens.intent(:cancelled)}
             end) == fixed
    end
  end

  describe "Tokens.intent/1 integration" do
    test "falls back to the stock turquoise when no accent is configured" do
      without_scoped_config(:tymeslot, :email_brand_accent)

      assert %{accent: "#14b8a6", accent_deep: "#0d786c", tint: "#e1f7f3"} =
               Tokens.intent(:confirmed)
    end

    test "falls back to the stock turquoise when the configured accent is unparseable" do
      with_scoped_config(:tymeslot, :email_brand_accent, "not-a-colour")

      assert %{accent: "#14b8a6"} = Tokens.intent(:confirmed)
    end

    test "resolves the confirmed family against the configured accent" do
      with_scoped_config(:tymeslot, :email_brand_accent, "#7c3aed")

      tokens = Tokens.intent(:confirmed)

      assert tokens.accent == "#7c3aed"
      assert tokens.band_color == tokens.accent_deep
    end

    test "leaves the alert and cancelled families untouched by the brand accent" do
      with_scoped_config(:tymeslot, :email_brand_accent, "#7c3aed")

      assert %{accent: "#f59e0b"} = Tokens.intent(:alert)
      assert %{accent: "#e26d5c"} = Tokens.intent(:cancelled)
    end

    test "still raises on an intent outside the taxonomy" do
      # Picked at runtime so the type checker cannot narrow the argument and
      # flag the deliberately-invalid call as a type error.
      unknown = Enum.random([:rescheduled])

      assert_raise FunctionClauseError, fn -> Tokens.intent(unknown) end
    end
  end
end
