defmodule TymeslotWeb.E2E.BookingReconnectTest do
  @moduledoc """
  A booking page that loses its connection, as a phone's does in the
  background, comes back with the details typed, the guests and the location
  chosen. Only a browser sends the form back when it reconnects.
  """
  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :scheduling
  @moduletag sync: :browser

  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.TestHelpers.Eventually

  @people "[data-testid='guest-count-people']"
  @phone "[data-testid='location-phone']"

  test "the number of people picked survives a dropped connection", %{conn: conn} do
    user = insert(:user, onboarding_completed_at: DateTime.utc_now(:second))
    profile = BookingTestHelpers.bookable_profile(user, "1", "reconnecting-host")

    insert(:meeting_type,
      user: user,
      name: "Family Tour",
      duration_minutes: 30,
      is_active: true,
      allow_guests: true,
      guest_mode: :number
    )

    conn =
      conn
      |> visit("/#{profile.username}/family-tour?#{details_query()}")
      |> wait_for_live()
      |> assert_has(@people, text: "1")
      |> click("[data-testid='guest-count-more']")
      |> assert_has(@people, text: "2")
      |> click("[data-testid='guest-count-more']")
      |> assert_has(@people, text: "3")
      |> fill_field("input[name='booking[name]']", "Family Booker")
      |> drop_connection()
      |> assert_has(@people, text: "3")

    assert value(conn, "[name='booking[name]']") == "Family Booker"
  end

  test "the guests, the location and a number typed offline survive a dropped connection",
       %{conn: conn} do
    user = insert(:user, onboarding_completed_at: DateTime.utc_now(:second))
    profile = BookingTestHelpers.bookable_profile(user, "1", "reconnecting-caller")

    insert(:meeting_type,
      user: user,
      name: "Consultation",
      duration_minutes: 30,
      is_active: true,
      allow_guests: true,
      locations: [
        in_person_location([], id: "loc-office", label: "Our office"),
        %LocationOption{
          id: "loc-call",
          kind: :phone,
          label: "Phone call",
          collect_from_guest: true,
          position: 1
        }
      ]
    )

    conn =
      conn
      |> visit("/#{profile.username}/consultation?#{details_query()}")
      |> wait_for_live()
      |> click("[data-location-id='loc-call']")
      |> assert_has(@phone)
      |> fill_field(@phone, "+1 555")
      |> click("[data-testid='guest-toggle']")
      |> add_guest("one@example.com")
      |> add_guest("two@example.com")
      |> drop_connection("document.querySelector(\"#{@phone}\").value = '+1 555 0100';")
      |> assert_has("[data-testid='guest-chip']", text: "one@example.com")
      |> assert_has("[data-testid='guest-chip']", text: "two@example.com")
      |> assert_has("[data-location-id='loc-call'].location-option--selected")

    assert value(conn, @phone) == "+1 555 0100"
  end

  defp details_query do
    date = Date.utc_today() |> Date.add(3) |> Date.to_iso8601()
    URI.encode_query(%{"date" => date, "time" => "10:00 AM", "step" => "booking"})
  end

  defp add_guest(conn, email) do
    conn
    |> fill_field("[data-testid='guest-input']", email)
    |> click("[data-testid='guest-add']")
    |> assert_has("[data-testid='guest-chip']", text: email)
  end

  defp value(conn, selector),
    do: evaluate_script(conn, "return document.querySelector(\"#{selector}\").value")

  # `offline` is JavaScript run while the page has no connection.
  defp drop_connection(conn, offline \\ "") do
    # The page process is a new one after this: a fresh mount, not a pause.
    assert evaluate_script(conn, """
             window.joinsBefore = window.liveSocket.main.joinCount;
             window.liveSocket.disconnect(() => {
               #{offline}
               window.liveSocket.connect();
             });
             return true;
           """)

    Eventually.eventually(
      fn ->
        evaluate_script(conn, """
          const { main } = window.liveSocket;
          return main.joinCount > window.joinsBefore && !main.isJoinPending();
        """)
      end,
      timeout: 10_000
    )

    conn
  end
end
