defmodule TymeslotWeb.Live.Dashboard.EmbedSettings.SnippetLabelTest do
  # Sets the booking pages' fallback language, which is global.
  use ExUnit.Case, async: false

  @moduletag :unit
  @moduletag :i18n
  @moduletag sync: :app_env

  alias Tymeslot.Profiles.ProfileSchema
  alias TymeslotWeb.Live.Dashboard.EmbedSettings.SnippetLabel

  setup do
    previous = Application.get_env(:tymeslot, :booking_default_locale)
    Application.put_env(:tymeslot, :booking_default_locale, "nl")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:tymeslot, :booking_default_locale, previous),
        else: Application.delete_env(:tymeslot, :booking_default_locale)
    end)
  end

  describe "an Auto snippet, the booking pages falling back to a booking-only language" do
    test "is in the organiser's original while they have not added it" do
      profile = %ProfileSchema{content_locale: "en"}

      assert SnippetLabel.label("popup", "", profile) == "Book a Meeting"
      assert SnippetLabel.label("link", "", profile) == "Schedule a meeting"
    end

    test "is in it once the organiser has added it" do
      profile = %ProfileSchema{content_locale: "en", translation_locales: ["nl"]}

      assert SnippetLabel.label("popup", "", profile) == "Afspraak boeken"
    end
  end
end
