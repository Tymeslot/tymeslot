defmodule TymeslotWeb.E2E.PaperPackageDatesTest do
  @moduledoc """
  Paper in a real browser when the date a visitor picked turns out to be sold
  only in a package. Picking a time puts the details in the picker's place on
  a wide card, through a class the browser holds, and the refused submission
  leaves that class where it is: the package's dates, now what the picker
  shows, have to be on screen all the same, above the details, with the
  keyboard focus on them.
  """
  use TymeslotWeb.BrowserCase, async: false

  import Tymeslot.PackageTestHelpers

  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias TymeslotWeb.E2E.BookerSteps

  @moduletag :e2e
  @moduletag :themes
  @moduletag sync: :browser

  @package "[data-testid='package']"

  # The card's own width decides: from 52rem the details take the picker's
  # place, below that they stand under it.
  for {card, width} <- [{"wide", 1280}, {"narrow", 760}] do
    test "a picked date now sold in a package shows the package's dates on a #{card} card", %{
      conn: conn
    } do
      user = create_onboarded_user()
      insert(:calendar_integration, user_id: user.id, user: user)
      type = package_type(%{user: user}, series_mode: nil)
      for days <- [1, 3], do: plan!(type, at(days))
      profile = Profiles.get_profile(user.id)

      conn =
        conn
        |> resize_window(unquote(width), 900)
        |> visit("/#{profile.username}/pottery-course?theme=3")
        |> wait_for_live()
        |> BookerSteps.pick_first("[data-testid='session-entry']:not([disabled])")
        |> BookerSteps.pick_first_free_slot()
        |> BookerSteps.fill_booking_form()

      {:ok, _package} = MeetingTypes.update_meeting_type(type, %{series_mode: :package})

      conn =
        conn
        |> BookerSteps.click_submit_booking()
        |> assert_has("#{@package} [data-testid='package-date']", count: 2)
        |> assert_no_horizontal_overflow("Paper's package dates at #{unquote(width)}px")

      assert package_layout(conn) == %{"focused" => true, "aboveDetails" => true}
    end
  end

  defp package_layout(conn) do
    evaluate_script(
      conn,
      """
      const dates = document.querySelector(arguments[0]);
      const details = document.querySelector("[data-testid='paper-book']");
      return {
        focused: document.activeElement === dates,
        aboveDetails: dates.getBoundingClientRect().bottom <= details.getBoundingClientRect().top,
      };
      """,
      [@package]
    )
  end
end
