defmodule TymeslotWeb.UkrainianSignUpJourneyTest do
  @moduledoc """
  Someone signs up in Ukrainian and keeps the meeting type they are given,
  whose name has no Latin letter or digit, and a visitor books it: from the
  host's page, and from the type's own link.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :bookings
  @moduletag :i18n
  @moduletag :integration

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.Test.ClockHelpers
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()
    ClockHelpers.freeze_clock_unless_frozen()
    :ok
  end

  @quill "1"

  @tag :capture_log
  test "the seeded type can be booked on Quill", %{conn: conn} do
    {:ok, view, _html} =
      conn |> put_req_header("accept-language", "uk") |> live(~p"/auth/signup")

    view
    |> form("#signup-form", %{
      "user" => %{"email" => "olena@example.com", "password" => "ValidPassword123!"}
    })
    |> render_submit()

    user = Repo.get_by!(UserSchema, email: "olena@example.com")
    assert [%{name: "Ознайомча розмова"} = type] = MeetingTypes.get_all_meeting_types(user.id)

    # What the rest of the setup leaves behind: a calendar and a link.
    insert(:calendar_integration, user: user, is_active: true)
    {:ok, profile} = Profiles.ensure_default_username(Profiles.get_profile(user.id))
    assert profile.booking_theme == @quill

    book(conn, ~p"/#{profile.username}", "from-page@example.com")
    book(conn, ~p"/#{profile.username}/oznaiomcha-rozmova", "from-link@example.com")

    booked =
      for email <- ["from-page@example.com", "from-link@example.com"],
          do: Repo.get_by!(MeetingSchema, attendee_email: email)

    assert Enum.map(booked, & &1.meeting_type_id) == [type.id, type.id]
    assert Enum.map(booked, & &1.organizer_user_id) == [user.id, user.id]
  end

  defp book(conn, path, email) do
    {:ok, page, _html} = live(conn, path <> "?timezone=Europe/Kyiv")

    BookingDriver.book(page,
      attendee: %{name: "Visitor", email: email, message: "Looking forward to it"}
    )
  end
end
