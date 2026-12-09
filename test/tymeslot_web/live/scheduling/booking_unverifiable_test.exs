defmodule TymeslotWeb.Scheduling.BookingUnverifiableTest do
  @moduledoc """
  A booking refused at submit because the organiser's calendars could not
  all be read tells the booker to try again, and is not logged as a failure:
  the check worked as meant and already logged its cause.
  """

  use TymeslotWeb.LiveCase, async: true

  import Mox
  import Tymeslot.BookingTestHelpers
  import Tymeslot.Factory
  import Tymeslot.TestHelpers.Eventually

  @moduletag :bookings
  @moduletag :live

  alias Ecto.Changeset
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_calendar_mocks()
    TestMocks.setup_email_mocks()

    user = insert(:user)
    profile = insert(:profile, user: user, username: "unverifiable", timezone: "America/New_York")

    schedule =
      insert(:availability_schedule,
        profile: profile,
        is_default: true,
        advance_booking_days: 30,
        min_advance_hours: 0,
        buffer_before_minutes: 0,
        buffer_after_minutes: 0
      )

    insert(:calendar_integration, user: user, provider: "google", is_active: true)
    event_type = insert(:meeting_type, user: user, duration_minutes: 30, is_active: true)

    for day_of_week <- 1..7 do
      insert(:weekly_availability,
        schedule: schedule,
        day_of_week: day_of_week,
        is_available: true,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      )
    end

    %{profile: profile, event_type: event_type}
  end

  test "is refused with a try-again message and no error logged",
       %{conn: conn, profile: profile, event_type: event_type} do
    view = navigate_to_booking_form(conn, profile, event_type)

    # The calendars were readable when the times were offered and are not
    # when the booking is submitted.
    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:error, :all_calendars_unavailable}
    end)

    errors =
      logged_errors(fn ->
        view
        |> form("form[data-testid='booking-form']", %{
          "booking" => %{"name" => "Ada Booker", "email" => "ada@example.com"}
        })
        |> render_submit()

        eventually(fn -> assert render(view) =~ "check the host" end)
      end)

    refute Enum.any?(errors, &(&1 =~ "Failed to create meeting appointment"))
    assert Repo.aggregate(MeetingSchema, :count, :id) == 0
  end

  # The page does not offer an invitation-only type without its invitation,
  # so the type is closed to the public after the booker has reached the form.
  test "an invitation refusal is not logged as an error",
       %{conn: conn, profile: profile, event_type: event_type} do
    view = navigate_to_booking_form(conn, profile, event_type)

    event_type |> Changeset.change(invitation_only: true) |> Repo.update!()

    errors =
      logged_errors(fn ->
        view
        |> form("form[data-testid='booking-form']", %{
          "booking" => %{"name" => "Ada Booker", "email" => "ada@example.com"}
        })
        |> render_submit()

        eventually(fn -> assert render(view) =~ "invitation" end)
      end)

    refute Enum.any?(errors, &(&1 =~ "Failed to create meeting appointment"))
    assert Repo.aggregate(MeetingSchema, :count, :id) == 0
  end

  # Scoped to this test: a node-wide capture also records what concurrent
  # tests log, so it would see their failed bookings as this one's.
  defp logged_errors(fun) do
    LogCapture.with_capture([scope: :test, level: :error], fun)
    Enum.map(LogCapture.drain(), &LogCapture.message_text(&1.msg))
  end
end
