defmodule Tymeslot.CalendarGrid.ScheduledDeleteAlreadyGoneTest do
  @moduledoc """
  A scheduled delete the calendar answers with `:not_found`. An event no
  calendar of the account has is already gone: everything a delete does still
  happens, guests told included. One moved to another calendar since the last
  sync still exists, so the delete is reported as failed and nothing changes.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.Test.CalendarGridHelpers

  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.CalendarGrid.UndeliveredUpdates
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncGoogleCalendarWorker

  @standup %{
    summary: "Standup",
    provider_calendar_id: "primary",
    provider_event_id: "standup",
    start_at: ~U[2026-06-01 09:00:00.000000Z],
    end_at: ~U[2026-06-01 09:30:00.000000Z]
  }

  setup :verify_on_exit!

  setup do
    user = insert(:user)
    google = insert(:calendar_integration, user: user, provider: "google")
    Phoenix.PubSub.subscribe(Tymeslot.PubSub, "calendar_events:#{user.id}")

    expect(Tymeslot.CalendarMock, :delete_event, fn _uid, _context, _opts ->
      {:error, :not_found}
    end)

    %{user: user, google: google}
  end

  # The account has (`{:ok, [...]}`) or lacks the event, and is asked once.
  defp expect_lookup(provider_event_id, answer) do
    expect(Tymeslot.CalendarMock, :fetch_event, fn ref, _context ->
      assert ref.provider_event_id == provider_event_id
      assert ref.calendar_id == "primary"
      answer
    end)
  end

  defp run_delete(user, event, scope, opts \\ []) do
    {:ok, token} = Changes.schedule_delete(user.id, event, scope, [delay: 0] ++ opts)
    Oban.drain_queue(queue: :calendar_events, with_scheduled: true)
    assert_receive {:calendar_delete_result, _user_id, ^token, outcome}
    outcome
  end

  defp occurrences(google) do
    for stamp <- ["20260601T090000Z", "20260608T090000Z"] do
      insert_event(google, @standup,
        uid: "series-1@google.com_#{stamp}",
        provider_event_id: "series-1_#{stamp}",
        recurring_event_id: "series-1",
        attendees: [%{"email" => "guest@example.com"}]
      )
    end
  end

  defp cached?(event),
    do:
      match?(
        {:ok, _row},
        ProviderCalendarEventQueries.get_by_uid(event.calendar_integration_id, event.uid)
      )

  defp cancellations do
    [worker: EmailWorker]
    |> all_enqueued()
    |> Enum.filter(&(&1.args["method"] == "cancel"))
  end

  test "an event that is gone counts as deleted, and its row goes", %{user: user, google: google} do
    event = insert_event(google, @standup)
    expect_lookup("standup", {:error, :not_found})

    assert run_delete(user, event, :occurrence) == :deleted
    refute cached?(event)
  end

  test "a booking's copy moved to another calendar is not deleted, and the booking stands", %{
    user: user,
    google: google
  } do
    event = insert_event(google, @standup)

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        calendar_integration_id: google.id,
        provider_event_id: "standup"
      )

    expect_lookup("standup", {:ok, [:found_on_another_calendar]})

    assert run_delete(user, event, :occurrence) == {:failed, :not_found}
    assert cached?(event)
    {:ok, kept} = MeetingQueries.get_meeting(meeting.id)
    assert kept.status == meeting.status
    refute_enqueued(worker: EmailWorker)
  end

  test "an event moved to another calendar asks for a sync, so the grid shows where it went", %{
    user: user,
    google: google
  } do
    event = insert_event(google, @standup)
    refute_enqueued(worker: SyncGoogleCalendarWorker)
    expect_lookup("standup", {:ok, [:found_on_another_calendar]})

    assert run_delete(user, event, :occurrence) == {:failed, :not_found}

    assert_enqueued(
      worker: SyncGoogleCalendarWorker,
      args: %{"calendar_integration_id" => google.id}
    )
  end

  test "an event the calendar cannot confirm gone is kept, and a sync is asked for", %{
    user: user,
    google: google
  } do
    event = insert_event(google, @standup)
    expect_lookup("standup", {:error, :unconfirmed})

    assert run_delete(user, event, :occurrence) == {:failed, :unconfirmed}
    assert cached?(event)

    assert_enqueued(
      worker: SyncGoogleCalendarWorker,
      args: %{"calendar_integration_id" => google.id}
    )
  end

  for {scope, address, whole_series?, kept} <- [
        {:occurrence, "series-1_20260601T090000Z", false, [false, true]},
        {:series, "series-1", true, [false, false]}
      ] do
    test "a delete (#{scope}) of a series already gone tells the guests and is cleaned up like any delete",
         %{
           user: user,
           google: google
         } do
      [clicked, _other] = rows = occurrences(google)

      :ok =
        UndeliveredUpdates.note_delivery(
          google.id,
          clicked.uid,
          "guest@example.com",
          {:error, :smtp}
        )

      key = AvailabilityCache.booking_window_events_key(user.id)
      :ok = AvailabilityCache.put(key, :stale)
      expect_lookup(unquote(address), {:error, :not_found})

      assert run_delete(user, clicked, unquote(scope), notify_attendees: true) == :deleted

      assert [%{args: args}] = cancellations()
      assert Map.get(args, "event_series", false) == unquote(whole_series?)
      assert Enum.map(rows, &cached?/1) == unquote(kept)
      assert UndeliveredUpdates.list_for_event(user.id, google.id, clicked.uid) == []
      assert AvailabilityCache.get_or_compute(key, fn -> :recomputed end) == :recomputed
    end

    test "a delete (#{scope}) of a series moved to another calendar fails", %{
      user: user,
      google: google
    } do
      [clicked, _other] = rows = occurrences(google)
      expect_lookup(unquote(address), {:ok, [:found_on_another_calendar]})

      assert run_delete(user, clicked, unquote(scope), notify_attendees: true) ==
               {:failed, :not_found}

      assert Enum.map(rows, &cached?/1) == [true, true]
      assert cancellations() == []
    end
  end
end
