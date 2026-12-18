defmodule Tymeslot.Themes.ThemeTelemetryTest do
  @moduledoc """
  The themes hosts choose, reported as telemetry, and the one place a theme
  becomes a metric tag.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :themes

  import Tymeslot.Factory

  alias Tymeslot.BookingPages
  alias Tymeslot.Profiles
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Themes.Telemetry, as: ThemeTelemetry

  @selected [:tymeslot, :theme, :selected]

  setup do
    TelemetryCapture.attach([@selected])
    %{profile: insert(:profile, booking_theme: "2")}
  end

  describe "a profile's theme" do
    test "choosing one reports its key on the profile surface", %{profile: profile} do
      assert {:ok, _updated} = Profiles.update_booking_theme(profile, "1")

      assert_received {@selected, _ref, %{count: 1}, %{theme: :quill, surface: :profile}}
      refute_received {@selected, _ref, _measurements, _metadata}
    end

    test "an id no theme has is refused and not reported", %{profile: profile} do
      assert {:error, _reason} = Profiles.update_booking_theme(profile, "nonexistent-theme")

      refute_received {@selected, _ref, _measurements, _metadata}
    end
  end

  describe "a booking page's theme" do
    test "switching a page reports the theme on the booking page surface", %{profile: profile} do
      page = insert(:booking_page, profile: profile, booking_theme: "2")

      assert {:ok, _page} = BookingPages.update_theme(page, "1")

      assert_received {@selected, _ref, %{count: 1}, %{theme: :quill, surface: :booking_page}}
      refute_received {@selected, _ref, _measurements, _metadata}
    end

    test "a new page reports the theme it starts on", %{profile: profile} do
      assert {:ok, page} =
               BookingPages.create(profile, %{"name" => "Coaching", "slug" => "coaching"})

      assert page.booking_theme == "2"
      assert_received {@selected, _ref, %{count: 1}, %{theme: :rhythm, surface: :booking_page}}
    end

    test "a page that was not created is not reported", %{profile: profile} do
      assert {:error, _changeset} = BookingPages.create(profile, %{"name" => "", "slug" => ""})

      refute_received {@selected, _ref, _measurements, _metadata}
    end
  end

  describe "tag/1" do
    test "names a theme by its key, whether given its id or its key" do
      assert ThemeTelemetry.tag("1") == :quill
      assert ThemeTelemetry.tag("2") == :rhythm
      assert ThemeTelemetry.tag(:rhythm) == :rhythm
    end

    test "gives every other value one tag, so none opens a series of its own" do
      assert ThemeTelemetry.tag("99999") == :other
      assert ThemeTelemetry.tag("<script>") == :other
      assert ThemeTelemetry.tag(:no_such_theme) == :other
      assert ThemeTelemetry.tag(nil) == :other
      assert ThemeTelemetry.tag(%{}) == :other
    end
  end
end
