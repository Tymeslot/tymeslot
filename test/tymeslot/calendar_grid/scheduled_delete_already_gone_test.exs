defmodule Tymeslot.CalendarGrid.ScheduledDeleteAlreadyGoneTest do
  @moduledoc """
  A scheduled delete the calendar answers with `:not_found`. An event no
  calendar of the account has is already gone: everything a delete does still
  happens, guests told included. One moved to another calendar since the last
  sync still exists, so the delete is reported as failed and nothing changes.

  The same holds for an event whose cached row a sync dropped during the undo
  window, before the delete ever reached the calendar: it is looked up, not
  taken for deleted.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.Test.CalendarGridHelpers

  alias Ecto.Changeset
  alias Tymeslot.Availability.Cache
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.CalendarGrid.UndeliveredUpdates
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Workers.CalendarEventDeleteWorker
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

    %{user: user, google: google}
  end

  # The delete answers 404, then the account has (`{:ok, [...]}`) or lacks
  # the event, and is asked once.
  defp expect_404_then_lookup(provider_event_id, answer) do
    expect(Tymeslot.CalendarMock, :delete_event, fn _uid, _context, _opts ->
      {:error, :not_found}
    end)

    expect_lookup(provider_event_id, answer)
  end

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
    expect_404_then_lookup("standup", {:error, :not_found})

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

    expect_404_then_lookup("standup", {:ok, [:found_on_another_calendar]})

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
    expect_404_then_lookup("standup", {:ok, [:found_on_another_calendar]})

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
    expect_404_then_lookup("standup", {:error, :unconfirmed})

    assert run_delete(user, event, :occurrence) == {:failed, :unconfirmed}
    assert cached?(event)

    assert_enqueued(
      worker: SyncGoogleCalendarWorker,
      args: %{"calendar_integration_id" => google.id}
    )
  end

  # Whatever the provider says stopped its lookup, the organiser hears that
  # the calendar could not confirm the event gone, and the grid is refreshed.
  test "a lookup stopped for any reason reports the delete unconfirmed, and asks for a sync", %{
    user: user,
    google: google
  } do
    event = insert_event(google, @standup)
    expect_404_then_lookup("standup", {:error, :truncated})

    assert run_delete(user, event, :occurrence) == {:failed, :unconfirmed}
    assert cached?(event)

    assert_enqueued(
      worker: SyncGoogleCalendarWorker,
      args: %{"calendar_integration_id" => google.id}
    )
  end

  test "a lookup that timed out is retried, and reported unconfirmed on the last attempt", %{
    user: user,
    google: google
  } do
    event = insert_event(google, @standup)
    {:ok, token} = Changes.schedule_delete(user.id, event, :occurrence, delay: 0)
    %Oban.Job{args: args} = Repo.get!(Oban.Job, token)

    expect_404_then_lookup("standup", {:error, :timeout})
    assert {:error, :unconfirmed} = perform_job(CalendarEventDeleteWorker, args, attempt: 1)
    refute_received {:calendar_delete_result, _user_id, ^token, _outcome}

    expect_404_then_lookup("standup", {:error, :timeout})
    assert :ok = perform_job(CalendarEventDeleteWorker, args, attempt: 3)
    assert_receive {:calendar_delete_result, _user_id, _token, {:failed, :unconfirmed}}
    assert cached?(event)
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

      key = Cache.booking_window_events_key(user.id)
      :ok = Cache.put(key, :stale)
      expect_404_then_lookup(unquote(address), {:error, :not_found})

      assert run_delete(user, clicked, unquote(scope), notify_attendees: true) == :deleted

      assert [%{args: args}] = cancellations()
      assert Map.get(args, "event_series", false) == unquote(whole_series?)
      assert Enum.map(rows, &cached?/1) == unquote(kept)
      assert UndeliveredUpdates.list_for_event(user.id, google.id, clicked.uid) == []
      assert Cache.get_or_compute(key, fn -> :recomputed end) == :recomputed
    end

    test "a delete (#{scope}) of a series moved to another calendar fails", %{
      user: user,
      google: google
    } do
      [clicked, _other] = rows = occurrences(google)
      expect_404_then_lookup(unquote(address), {:ok, [:found_on_another_calendar]})

      assert run_delete(user, clicked, unquote(scope), notify_attendees: true) ==
               {:failed, :not_found}

      assert Enum.map(rows, &cached?/1) == [true, true]
      assert cancellations() == []
    end
  end

  describe "a delete whose cached row a sync filed anew during the undo window" do
    setup %{user: user} do
      outlook =
        insert(:calendar_integration,
          user: user,
          provider: "outlook",
          calendar_list: [
            %{"id" => "primary", "name" => "Calendar", "primary" => true, "selected" => true},
            %{"id" => "projects", "name" => "Projects", "selected" => true}
          ]
        )

      %{event: insert_event(outlook, Map.put(@standup, :recurring_event_id, "standup-series"))}
    end

    test "still deletes the date moved to another calendar of the account", ctx do
      %{user: user, event: event} = ctx
      {:ok, token} = Changes.schedule_delete(user.id, event, :occurrence, delay: 0)

      event
      |> Changeset.change(provider_calendar_id: "projects", provider_event_id: "moved")
      |> Repo.update!()

      expect(Tymeslot.CalendarMock, :delete_event, fn _uid, _context, opts ->
        assert opts[:provider_event_id] == "moved"
        assert opts[:calendar_id] == "projects"
        :ok
      end)

      Oban.drain_queue(queue: :calendar_events, with_scheduled: true)
      assert_receive {:calendar_delete_result, _user_id, ^token, :deleted}
      refute cached?(event)
    end
  end

  describe "a delete whose cached row a sync dropped during the undo window" do
    # The sync runs between the schedule and the job, as a move in the
    # provider would have it: the row goes, and the provider is never asked
    # to delete.
    defp run_after_sync(user, event, scope) do
      {:ok, token} = Changes.schedule_delete(user.id, event, scope, delay: 0)
      drop_rows(event)
      Oban.drain_queue(queue: :calendar_events, with_scheduled: true)
      assert_receive {:calendar_delete_result, _user_id, ^token, outcome}
      outcome
    end

    defp drop_rows(rows) do
      for row <- List.wrap(rows),
          do:
            {:ok, _row} =
              ProviderCalendarEventQueries.delete_by_uid(row.calendar_integration_id, row.uid)
    end

    test "an event moved to another calendar is not reported deleted, and a sync is asked for", %{
      user: user,
      google: google
    } do
      event = insert_event(google, @standup, attendees: [%{"email" => "guest@example.com"}])
      expect_lookup("standup", {:ok, [:found_on_another_calendar]})

      assert run_after_sync(user, event, :occurrence) == {:failed, :not_found}
      assert cancellations() == []

      assert_enqueued(
        worker: SyncGoogleCalendarWorker,
        args: %{"calendar_integration_id" => google.id}
      )
    end

    test "an event found nowhere is deleted", %{user: user, google: google} do
      event = insert_event(google, @standup)
      expect_lookup("standup", {:error, :not_found})

      assert run_after_sync(user, event, :occurrence) == :deleted
    end

    test "a lookup that fails reports the delete unconfirmed", %{user: user, google: google} do
      event = insert_event(google, @standup)
      expect_lookup("standup", {:error, :unconfirmed})

      assert run_after_sync(user, event, :occurrence) == {:failed, :unconfirmed}
    end

    test "a lookup stopped for any reason reports the delete unconfirmed, and asks for a sync",
         %{user: user, google: google} do
      event = insert_event(google, @standup)
      expect_lookup("standup", {:error, :truncated})

      assert run_after_sync(user, event, :occurrence) == {:failed, :unconfirmed}

      assert_enqueued(
        worker: SyncGoogleCalendarWorker,
        args: %{"calendar_integration_id" => google.id}
      )
    end

    test "the event is looked for around the start it was cached with", %{
      user: user,
      google: google
    } do
      event = insert_event(google, @standup)

      expect(Tymeslot.CalendarMock, :fetch_event, fn ref, _context ->
        assert ref.start == @standup.start_at
        {:error, :not_found}
      end)

      assert run_after_sync(user, event, :occurrence) == :deleted
    end

    test "a job stored without a start is looked for without one", %{user: user, google: google} do
      event = insert_event(google, @standup)

      expect(Tymeslot.CalendarMock, :fetch_event, fn ref, _context ->
        refute Map.has_key?(ref, :start)
        {:ok, [:found_on_another_calendar]}
      end)

      {:ok, token} = Changes.schedule_delete(user.id, event, :occurrence, delay: 0)
      %Oban.Job{args: args} = Repo.get!(Oban.Job, token)
      drop_rows(event)
      args = update_in(args, ["lookup"], &Map.delete(&1, "start"))

      assert :ok = perform_job(CalendarEventDeleteWorker, args)
      assert_receive {:calendar_delete_result, _user_id, _token, {:failed, :not_found}}
    end

    test "a moved occurrence is looked for by its series, as the delete would", %{
      user: user,
      google: google
    } do
      [clicked, _other] = rows = occurrences(google)

      expect(Tymeslot.CalendarMock, :fetch_event, fn ref, _context ->
        assert %{uid: "series-1@google.com", series_master_id: "series-1"} = ref
        assert ref.provider_event_id == "series-1_20260601T090000Z"
        {:ok, [:found_on_another_calendar]}
      end)

      {:ok, token} = Changes.schedule_delete(user.id, clicked, :occurrence, delay: 0)
      drop_rows(rows)
      Oban.drain_queue(queue: :calendar_events, with_scheduled: true)

      assert_receive {:calendar_delete_result, _user_id, ^token, {:failed, :not_found}}
    end

    test "a job run again after its first attempt deleted the event still reads as deleted", %{
      user: user,
      google: google
    } do
      event = insert_event(google, @standup)
      expect(Tymeslot.CalendarMock, :delete_event, fn _uid, _context, _opts -> :ok end)

      {:ok, token} = Changes.schedule_delete(user.id, event, :occurrence, delay: 0)
      Oban.drain_queue(queue: :calendar_events, with_scheduled: true)
      assert_receive {:calendar_delete_result, _user_id, ^token, :deleted}
      refute cached?(event)

      expect_lookup("standup", {:error, :not_found})
      job = Repo.get!(Oban.Job, token)
      assert :ok = perform_job(CalendarEventDeleteWorker, job.args, attempt: 2)
      assert_receive {:calendar_delete_result, _user_id, _token, :deleted}
    end
  end
end
