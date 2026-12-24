defmodule Tymeslot.Integrations.Calendar.RefusedBookingWriteTest do
  @moduledoc """
  A booking write Google refuses as unauthorised, for a host with a second,
  working calendar: only the connection that refused it is flagged, however
  many writes were on their way to it.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integrations
  @moduletag :calendar

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Integrations.Calendar.WriteRefusal
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      calendar_module: Operations,
      google_calendar_api_module: GoogleCalendarAPIMock,
      outlook_calendar_api_module: OutlookCalendarAPIMock
    )

    user = insert(:user)
    calendars = [%{id: "work", primary: true, selected: true}, %{id: "team", selected: true}]

    google =
      insert(:calendar_integration, user: user, provider: "google", calendar_list: calendars)

    # Bookings go to both of its calendars.
    insert(:meeting_type, user: user, calendar_integration: google, target_calendar_id: "team")

    outlook =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        calendar_list: [%{id: "out", primary: true, selected: true}],
        default_booking_calendar_id: "out"
      )

    %{user: user, google: google, outlook: outlook}
  end

  test "two bookings refused at once flag that connection alone", ctx do
    first = booked_into(ctx.google, "team")
    second = booked_into(ctx.google, "team", a_day_after(first))

    # The other booking's refusal is settled while this one waits for its own.
    expect(GoogleCalendarAPIMock, :create_event, fn _integration, "team", _event ->
      expect(GoogleCalendarAPIMock, :create_event, fn _integration, "team", _event ->
        refused()
      end)

      assert {:discard, "Authentication failed"} = write("create", second)
      refused()
    end)

    assert {:discard, "Authentication failed"} = write("create", first)

    assert_refused_by(ctx.google, "team")
    assert_untouched(ctx.outlook)

    # The host is asked to reconnect once, for the booking refused first, so
    # the other one is reported by itself.
    assert ["send_calendar_sync_error", "send_integration_reauth_notification"] =
             [worker: EmailWorker]
             |> all_enqueued()
             |> Enum.map(& &1.args["action"])
             |> Enum.sort()

    assert_enqueued(
      worker: EmailWorker,
      args: %{"meeting_id" => first.id, "error_reason" => "access_refused"}
    )
  end

  test "a reschedule and a cancellation refused later flag no other connection", ctx do
    rescheduled = booked_into(ctx.google, "team", provider_event_id: "event-1")

    cancelled =
      booked_into(ctx.google, "team", provider_event_id: "event-2", status: :cancelled)

    {:ok, _flagged, :new_flag} = WriteRefusal.flag(ctx.google)

    expect(GoogleCalendarAPIMock, :get_event, fn _integration, "team", "event-1" ->
      {:ok, %{"id" => "event-1", "status" => "confirmed"}}
    end)

    expect(GoogleCalendarAPIMock, :update_event, fn _integration, "team", "event-1", _event ->
      refused()
    end)

    expect(GoogleCalendarAPIMock, :delete_event, fn _integration, "team", "event-2" ->
      refused()
    end)

    assert {:discard, "Authentication failed"} = write("update", rescheduled)
    assert {:discard, "Authentication failed"} = write("delete", cancelled)

    assert_refused_by(ctx.google, "team")
    assert_untouched(ctx.outlook)
  end

  test "a booking sent to another connection than its own flags the one that refused it", ctx do
    {:ok, _flagged, :new_flag} = WriteRefusal.flag(ctx.google)

    ctx.google
    |> Changeset.change(writes_refused_calendar_id: "work")
    |> Repo.update!()

    expect(OutlookCalendarAPIMock, :create_event, fn _integration, "out", _event ->
      refused()
    end)

    assert {:discard, "Authentication failed"} = write("create", booked_into(ctx.google, "team"))

    assert_refused_by(ctx.outlook, "out")
    assert_refused_by(ctx.google, "work")
  end

  defp booked_into(integration, calendar_id, attrs \\ []) do
    insert(
      :meeting,
      [
        organizer_user_id: integration.user_id,
        calendar_integration_id: integration.id,
        calendar_path: calendar_id
      ] ++ attrs
    )
  end

  defp a_day_after(meeting) do
    [
      start_time: DateTime.add(meeting.start_time, 1, :day),
      end_time: DateTime.add(meeting.end_time, 1, :day)
    ]
  end

  defp write(action, meeting),
    do: perform_job(CalendarEventWorker, %{"action" => action, "meeting_id" => meeting.id})

  defp refused, do: {:error, :unauthorized, "Insufficient authentication scopes"}

  defp assert_refused_by(integration, calendar_id) do
    assert %{
             needs_reauth: true,
             reauth_cause: :write_unauthorized,
             writes_refused_at: %DateTime{},
             writes_refused_calendar_id: ^calendar_id
           } = Repo.reload!(integration)
  end

  defp assert_untouched(integration) do
    assert %{needs_reauth: false, writes_refused_at: nil, writes_refused_calendar_id: nil} =
             Repo.reload!(integration)
  end
end
