defmodule TymeslotWeb.Live.Dashboard.EmbedSettings.SnippetLabelTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :i18n

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Profiles.ProfileSchema
  alias TymeslotWeb.Live.Dashboard.EmbedSettings.SnippetLabel

  setup do
    with_scoped_config(:tymeslot, :booking_default_locale, "nl")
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
