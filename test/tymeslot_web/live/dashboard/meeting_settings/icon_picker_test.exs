defmodule TymeslotWeb.Dashboard.MeetingSettings.IconPickerTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :meeting_types
  @moduletag :components

  import Phoenix.LiveViewTest

  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias TymeslotWeb.Components.CoreComponents.Heroicons
  alias TymeslotWeb.Dashboard.MeetingSettings.Components.BookingComponents

  # The icon is all a button shows, so its accessible name is the only text a
  # screen reader gets.
  test "names every icon in the host's language" do
    english = button_names("en")
    german = button_names("de")

    assert length(english) == length(MeetingTypeSchema.valid_icons())
    assert "No Icon" in english
    assert "Kein Symbol" in german

    untranslated = for {name, name} <- Enum.zip(english, german), do: name
    assert untranslated == []
  end

  test "every offered icon resolves to a vendored heroicon" do
    ["none" | icons] = MeetingTypeSchema.valid_icons()

    assert icons != []
    assert Enum.reject(icons, &Heroicons.known?/1) == []
  end

  defp button_names(locale) do
    html =
      Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
        render_component(&BookingComponents.icon_picker/1,
          selected_icon: "none",
          form_errors: %{},
          myself: nil
        )
      end)

    html
    |> Floki.parse_fragment!()
    |> Floki.attribute("button", "aria-label")
  end
end
