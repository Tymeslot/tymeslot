defmodule TymeslotWeb.Components.FlagHelpersTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :components
  @moduletag :ui

  import Phoenix.LiveViewTest

  alias Tymeslot.Locales
  alias Tymeslot.Timezones
  alias TymeslotWeb.Components.CoreComponents.Icons
  alias TymeslotWeb.Components.FlagHelpers

  describe "safe_flag/1" do
    test "renders the flag SVG for a known country code" do
      html = render_component(&FlagHelpers.safe_flag/1, country_code: :usa, class: "w-6 h-4")

      assert html =~ "<svg"
    end

    test "renders fallback icon for Algeria (:dza) which has no Flagpack flag" do
      html =
        render_component(&FlagHelpers.safe_flag/1,
          country_code: :dza,
          class: "w-6 h-4",
          fallback_icon: "hero-globe-europe-africa"
        )

      assert html =~ globe_icon()
    end

    test "renders nothing when show_fallback is false and flag is missing" do
      html =
        render_component(&FlagHelpers.safe_flag/1,
          country_code: :dza,
          class: "w-6 h-4",
          show_fallback: false
        )

      refute html =~ "<svg"
    end

    test "renders the default globe fallback for nil country code" do
      html = render_component(&FlagHelpers.safe_flag/1, country_code: nil, class: "w-6 h-4")
      assert html =~ globe_icon()
    end
  end

  describe "timezone_flag/1" do
    test "renders flag for a timezone with a known flag" do
      html =
        render_component(&FlagHelpers.timezone_flag/1,
          timezone: "America/New_York",
          class: "w-6 h-4"
        )

      assert html =~ "<svg"
    end

    test "renders fallback for Africa/Algiers (Algeria has no Flagpack flag)" do
      html =
        render_component(&FlagHelpers.timezone_flag/1,
          timezone: "Africa/Algiers",
          class: "w-6 h-4",
          fallback_icon: "hero-globe-europe-africa"
        )

      assert html =~ globe_icon()
    end

    test "renders fallback for unknown timezone" do
      html =
        render_component(&FlagHelpers.timezone_flag/1,
          timezone: "Fake/Zone",
          class: "w-6 h-4",
          fallback_icon: "hero-globe-europe-africa"
        )

      assert html =~ globe_icon()
    end
  end

  describe "countries offered to users" do
    # A missing flag falls back to the globe and is only logged at debug, so
    # this list is what brings a new gap to anyone's attention.
    test "all have a flag, bar the known gaps" do
      zone_countries =
        for {_label, zone} <- Timezones.all_options(), do: Timezones.country_code(zone)

      locale_countries = Enum.map(Locales.supported(:booking), & &1.country_code)

      unsupported =
        (zone_countries ++ locale_countries)
        |> Enum.reject(&(is_nil(&1) or Timezones.flag_exists?(&1)))
        |> Enum.uniq()
        |> Enum.sort()

      assert unsupported == [:dza, :mmr, :myt]
    end
  end

  # The globe fallback's markup exactly as `<.icon>` draws it.
  defp globe_icon do
    render_component(&Icons.icon/1, name: "hero-globe-europe-africa", class: "w-full h-full")
  end
end
