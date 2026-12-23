defmodule TymeslotWeb.E2E.BookingReconnectTest do
  @moduledoc """
  A booking page that loses its connection, as a phone's does in the
  background, comes back with the details typed and the number of people
  picked. Only a browser sends the form back when it reconnects.
  """
  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :scheduling
  @moduletag sync: :browser

  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.TestHelpers.Eventually

  @people "[data-testid='guest-count-people']"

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

    date = Date.utc_today() |> Date.add(3) |> Date.to_iso8601()
    query = URI.encode_query(%{"date" => date, "time" => "10:00 AM", "step" => "booking"})

    conn =
      conn
      |> visit("/#{profile.username}/family-tour?#{query}")
      |> wait_for_live()
      |> assert_has(@people, text: "1")
      |> click("[data-testid='guest-count-more']")
      |> assert_has(@people, text: "2")
      |> click("[data-testid='guest-count-more']")
      |> assert_has(@people, text: "3")
      |> fill_field("input[name='booking[name]']", "Family Booker")

    # The page process is a new one after this: a fresh mount, not a pause.
    assert evaluate_script(conn, """
             window.joinsBefore = window.liveSocket.main.joinCount;
             window.liveSocket.disconnect(() => window.liveSocket.connect());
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

    assert_has(conn, @people, text: "3")

    assert evaluate_script(
             conn,
             "return document.querySelector(\"[name='booking[name]']\").value"
           ) ==
             "Family Booker"
  end
end
