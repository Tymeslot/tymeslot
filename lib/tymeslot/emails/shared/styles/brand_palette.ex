defmodule Tymeslot.Emails.Shared.Styles.BrandPalette do
  @moduledoc """
  Derives the email brand colour family from a single seed colour.

  The seed is the first of these that is set: the colour a host picked for
  their booking page, in the emails about their bookings (`with_seed/2`); the
  instance's accent (see `Tymeslot.AppSettings`); the stock turquoise. One hex
  value is supplied; the remaining three tokens of the family — `deep`, `ink`,
  and `tint` — are derived here so the family stays internally consistent
  whatever the seed.

  Only the `:confirmed` family is derivable. Amber and rose are semantic
  signals rather than decoration: recolouring `:cancelled` to a brand colour
  would produce a cancellation email that reads as a confirmation.
  `Tymeslot.Emails.Shared.Styles.Tokens` keeps those two fixed.

  ## Derivation

  The transforms are calibrated against the hand-tuned turquoise family, so
  seeding with the stock accent reproduces it closely enough that the
  difference does not survive an inbox:

    * `accent` — the seed, verbatim, never adjusted. This is the brand
      colour as configured; it is preserved as-is because it is an identity
      colour, not because anything renders it as text on a background.
      Surfaces that carry text — buttons, the stage band, links — use `deep`
      instead, so text stays legible.
    * `deep` — the seed darkened, for the stage band and link text.
    * `ink` — a heavily darkened, slightly desaturated variant, used as text
      on `tint`.
    * `tint` — a near-white wash of the seed's hue, used as a badge and callout
      background.

  ## Contrast

  `ink` and `deep` are both used *behind or beneath text*, so both are
  darkened until they clear a WCAG threshold. `deep` is the stage band's
  background: the band's 32px title is large and bold, but the same band also
  carries an 11px eyebrow and a 15px subtitle (see
  `Tymeslot.Emails.Shared.Stage`), neither of which meets the large-text
  carve-out, so `deep` is held to 4.5:1 — the same normal-text threshold as
  `ink` on `tint`. The stock family is stored already clearing both and
  `family/0` hands it back verbatim, so an instance that configures no accent
  never reaches the clamp at all. Seeding explicitly with the stock accent
  does engage it: the untouched transform lands `deep` at 3.6:1, and the
  clamp walks it down to 5.1:1. A seed that would otherwise produce
  unreadable emails, such as a pale yellow, is walked down much further.

  The seed itself is deliberately exempt: it only draws decoration (a
  callout's edge, a link's hover colour), so a light brand colour keeps its
  look there while buttons, links and the band stay readable on `deep`.

  ## Cost

  Derivation is a bounded loop of arithmetic, microseconds per call, so it is
  not cached. A `:persistent_term` slot would cost far more: every host brings
  their own seed, and each write there scans every process on the node.
  """

  alias Tymeslot.Emails.Branding
  alias Tymeslot.Utils.Colour

  @typedoc "The four colour tokens making up one intent family."
  @type family :: %{
          accent: String.t(),
          deep: String.t(),
          ink: String.t(),
          tint: String.t()
        }

  # Near-white text drawn on `band_color` (the `deep` token). Defined here
  # rather than in `Tokens` because the `deep` contrast clamp needs it, and a
  # second copy over there would let the two drift apart.
  @band_text "#f8f8f5"

  # Transform constants, calibrated against the stock turquoise family
  # (`Emails.Branding.stock_family/0`): seeding with the stock accent
  # reproduces it, so the default look is unchanged.
  @deep_lightness_drop 0.085
  @deep_saturation_gain 1.04
  @ink_lightness 0.20
  @ink_saturation_scale 0.88
  @tint_lightness 0.925
  @tint_saturation_ceiling 0.58

  # WCAG 2.1 minimums. Body text on `tint` is normal weight. The stage band's
  # title on `deep` is large and bold, but its eyebrow (11px) and subtitle
  # (15px) are not, so `deep` is held to the same normal-text floor rather
  # than the 3.0 large-text one.
  @ink_min_contrast 4.5
  @band_min_contrast 4.5

  # The process dictionary key `with_seed/2` holds the host's family under.
  @scoped_family {__MODULE__, :scoped_family}

  @doc "The near-white text colour drawn on a stage band."
  @spec band_text() :: String.t()
  def band_text, do: @band_text

  @doc """
  Runs `fun` with `seed` as the brand colour of every email it renders, in
  place of the instance's accent. A `nil` or unparseable seed leaves the
  instance's accent in force.

  The seed holds for the calling process until `fun` returns, as a locale does
  under `Gettext.with_locale/3`, so every component an email is built from
  picks it up, the stylesheet's link colour included.
  """
  @spec with_seed(String.t() | nil, (-> result)) :: result when result: term()
  def with_seed(seed, fun) when is_function(fun, 0) do
    previous = Process.put(@scoped_family, derive(seed))

    try do
      fun.()
    after
      Process.put(@scoped_family, previous)
    end
  end

  @doc """
  The brand colour family emails render with: the host's inside `with_seed/2`,
  otherwise derived from the configured accent when one is set and parses, and
  the stock turquoise when neither applies.

  This is a branding question — what family backs an email — rather than a
  styling one. It is resolved here, against `Emails.Branding`, rather than the
  other way around, so `Tokens` (and this module) never point back up at a
  module that configures them.
  """
  @spec family() :: family()
  def family do
    Process.get(@scoped_family) || derive(Branding.accent()) || Branding.stock_family()
  end

  @doc """
  Derives the brand family from a hex seed, or `nil` when the seed is not a
  valid hex colour so callers fall back to the stock family.

  ## Examples

      iex> Tymeslot.Emails.Shared.Styles.BrandPalette.derive("nonsense")
      nil
  """
  @spec derive(String.t() | nil) :: family() | nil
  def derive(seed_hex) do
    case Colour.normalise_hex(seed_hex) do
      nil -> nil
      hex -> build(hex)
    end
  end

  defp build(hex) do
    {h, s, l} = Colour.hex_to_hsl(hex)

    tint =
      Colour.hsl_to_hex({h, min(s, @tint_saturation_ceiling), @tint_lightness})

    deep =
      {h, Colour.clamp(s * @deep_saturation_gain, 0.0, 1.0),
       Colour.clamp(l - @deep_lightness_drop, 0.0, 1.0)}
      |> Colour.darken_until_contrast(@band_text, @band_min_contrast)
      |> Colour.hsl_to_hex()

    ink =
      {h, Colour.clamp(s * @ink_saturation_scale, 0.0, 1.0), @ink_lightness}
      |> Colour.darken_until_contrast(tint, @ink_min_contrast)
      |> Colour.hsl_to_hex()

    %{accent: hex, deep: deep, ink: ink, tint: tint}
  end
end
