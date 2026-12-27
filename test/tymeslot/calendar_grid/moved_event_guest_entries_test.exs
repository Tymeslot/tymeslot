defmodule Tymeslot.CalendarGrid.MovedEventGuestEntriesTest do
  @moduledoc """
  A move to another calendar files an event under a new uid, while its guests
  keep the calendar entry they were emailed. What the organiser does with the
  event afterwards is carried to the delivered attachment, which must name
  that entry, with a SEQUENCE above the last one the guest was sent.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :notifications
  @moduletag :emails
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.AttendeeEmailDelivery, only: [calendar_attachment: 1]

  alias Ecto.Changeset
  alias Tymeslot.CalendarGrid
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.CalendarGrid.SeriesTransfer
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.SeriesRuleQueries
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity
  alias Tymeslot.Meetings.AttendeeNotifications.Worker

  @start ~U[2026-11-03 09:30:00.000000Z]
  @second ~U[2026-11-10 09:30:00.000000Z]

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)
    user = insert(:user)
    %{user: user, calendar: calendar(user, "google"), other: calendar(user, "google")}
  end

  describe "a single event" do
    test "its guests keep one entry through a move, a new time and the cancellation", ctx do
      event = insert_event(ctx.calendar, %{uid: "review@google.com", provider_event_id: "review"})
      [invited] = invite(event, ctx.user)

      moved = move(event, ctx.other, ctx.user, "first-move")
      assert SeriesEntries.recorded(event) == []

      # A sync may delete the event's row and write it again.
      moved = rebuilt(moved)
      [updated] = change_time(moved, ctx.user)

      moved_again = moved |> Repo.reload!() |> move(ctx.calendar, ctx.user, "second-move")
      [updated_again] = change_time(moved_again, ctx.user)

      [cancelled] = cancel(Repo.reload!(moved_again), ctx.user, :occurrence)

      sent = [invited, updated, updated_again, cancelled]
      assert sent |> Enum.map(&elem(&1, 0)) |> Enum.uniq() == ["review@google.com"]
      assert rising?(sent)
    end

    test "an original left behind on its calendar keeps the entry", ctx do
      event = insert_event(ctx.calendar, %{uid: "review@google.com", provider_event_id: "review"})
      invite(event, ctx.user)

      moved = move(event, ctx.other, ctx.user, "copy", {:error, :server_error})

      assert SeriesIdentity.entry_uid(moved) == moved.uid
      assert [{"review@google.com", _sequence}] = cancel(event, ctx.user, :occurrence)
    end

    # Outlook cancels an entry of its own as the original is deleted, not the
    # one Tymeslot's attachment made.
    test "one moved off an Outlook calendar keeps the entry", ctx do
      outlook = calendar(ctx.user, "outlook")

      event =
        insert_event(outlook, %{
          provider: "outlook",
          uid: "outlook-uid",
          provider_event_id: "outlook-id"
        })

      invite(event, ctx.user)
      moved = move(event, ctx.other, ctx.user, "from-outlook")

      assert [{"outlook-uid", _sequence}] = change_time(moved, ctx.user)
    end

    # A sync files the item under its iCalendar UID in place of its item id.
    test "one moved to an Exchange mailbox keeps the entry through its first sync", ctx do
      exchange = calendar(ctx.user, "exchange")
      event = insert_event(ctx.calendar, %{uid: "review@google.com", provider_event_id: "review"})
      invite(event, ctx.user)

      moved = move(event, exchange, ctx.user, "item-1")
      assert SeriesIdentity.entry_uid(moved) == "review@google.com"

      synced = moved |> Changeset.change(uid: "ical-1") |> Repo.update!()
      assert SeriesIdentity.entry_uid(synced) == "review@google.com"
    end

    test "someone else's event is filed under its new uid alone", ctx do
      event =
        insert_event(ctx.calendar, %{
          uid: "theirs@google.com",
          provider_event_id: "theirs",
          created_by_tymeslot: false,
          organiser: %{"email" => "someone@else.example"}
        })

      moved = move(event, ctx.other, ctx.user, "mine-now")
      assert SeriesIdentity.entry_uid(moved) == moved.uid
    end
  end

  describe "a series" do
    setup ctx do
      cache_rule(ctx.calendar, "series1")

      %{
        first: insert_occurrence(ctx.calendar, "review@google.com", "series1", @start),
        second: insert_occurrence(ctx.calendar, "review@google.com", "series1", @second)
      }
    end

    test "its guests keep their entries through a move, new times and the cancellation", ctx do
      # The invitation of a new series is its first occurrence, under the
      # series' uid.
      invited = invite_series(ctx.calendar, ctx.first)
      [own] = change_time(ctx.second, ctx.user)
      assert {"review@google.com_20261110T093000Z", _sequence} = own

      {first, second} = move_series(ctx.second, ctx.other, ctx.user, "moved@google.com")

      [first_updated] = change_time(first, ctx.user)
      [second_updated] = change_time(second, ctx.user)

      cancelled = Map.new(cancel(Repo.reload!(second), ctx.user, :series))

      assert Map.keys(cancelled) ==
               ["review@google.com", "review@google.com_20261110T093000Z"]

      assert rising?([
               invited,
               first_updated,
               List.keyfind(Map.to_list(cancelled), elem(invited, 0), 0)
             ])

      assert rising?([own, second_updated, List.keyfind(Map.to_list(cancelled), elem(own, 0), 0)])
    end

    test "cancelled from an occurrence straight after the move, both entries go", ctx do
      invite_series(ctx.calendar, ctx.first)
      change_time(ctx.second, ctx.user)
      {first, _second} = move_series(ctx.first, ctx.other, ctx.user, "moved@google.com")

      assert first |> cancel(ctx.user, :series) |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
               ["review@google.com", "review@google.com_20261110T093000Z"]
    end

    test "an original left behind on its calendar keeps the entries", ctx do
      invite_series(ctx.calendar, ctx.first)

      {first, _second} =
        move_series(ctx.first, ctx.other, ctx.user, "moved@google.com", :left_behind)

      assert SeriesIdentity.entry_uid(first) == "moved@google.com"
    end

    test "the invitation of an Outlook series keeps its entry", ctx do
      source = calendar(ctx.user, "outlook")
      destination = calendar(ctx.user, "outlook")
      cache_rule(source, "master-o", "outlook-series")
      occurrence = insert_outlook_occurrence(source, "outlook-first", "master-o")
      [invited] = change_time(occurrence, ctx.user)

      written = %{uid: "outlook-copy", id: "master-c", calendar_id: "work", source: :removed}
      assert {:ok, _moved} = transfer(Repo.reload!(occurrence), destination, ctx.user, written)

      cache_rule(destination, "master-c", "outlook-copy")
      moved = insert_outlook_occurrence(destination, "outlook-copied-first", "master-c")
      [updated] = change_time(moved, ctx.user)

      assert {"outlook-series", _sequence} = invited
      assert elem(updated, 0) == "outlook-series"
      assert rising?([invited, updated])
    end

    test "an Outlook occurrence emailed on its own keeps its entry", ctx do
      source = calendar(ctx.user, "outlook")
      destination = calendar(ctx.user, "outlook")
      cache_rule(source, "master-o", "outlook-series")
      occurrence = insert_outlook_occurrence(source, "outlook-second", "master-o", @second)
      [own] = change_time(occurrence, ctx.user)

      written = %{uid: "outlook-copy", id: "master-c", calendar_id: "work", source: :removed}
      assert {:ok, _moved} = transfer(Repo.reload!(occurrence), destination, ctx.user, written)

      # Outlook files each occurrence of the copy under a uid of its own; the
      # copy keeps the slot, not the later time the occurrence was moved to.
      cache_rule(destination, "master-c", "outlook-copy")
      moved = insert_outlook_occurrence(destination, "outlook-copied", "master-c", @second)
      [updated] = change_time(moved, ctx.user)

      assert {"outlook-second", _sequence} = own
      assert elem(updated, 0) == "outlook-second"
      assert rising?([own, updated])

      third = DateTime.add(@second, 7, :day)
      other = insert_outlook_occurrence(destination, "outlook-other", "master-c", third)
      assert [{"outlook-other", _sequence}] = change_time(other, ctx.user)
    end

    test "a CalDAV occurrence emailed on its own keeps its entry", ctx do
      source = calendar(ctx.user, "caldav")
      destination = calendar(ctx.user, "caldav")
      occurrence = insert_caldav_occurrence(source, "standup@example.com", "/src/standup.ics")
      [own] = change_time(occurrence, ctx.user)

      written = %{
        uid: "copy@example.com",
        id: "/dest/copy.ics",
        calendar_id: "/dest/",
        source: :removed
      }

      assert {:ok, _moved} = transfer(Repo.reload!(occurrence), destination, ctx.user, written)

      moved = insert_caldav_occurrence(destination, "copy@example.com", "/dest/copy.ics")
      [updated] = change_time(moved, ctx.user)

      assert elem(own, 0) == elem(updated, 0)
      assert rising?([own, updated])
    end
  end

  defp calendar(user, provider) do
    insert(:calendar_integration,
      user: user,
      provider: provider,
      is_active: true,
      calendar_paths: ["/dest/"],
      calendar_list: [%{"id" => "work", "name" => "Work", "selected" => true}]
    )
  end

  defp insert_event(integration, attrs) do
    insert(
      :provider_calendar_event,
      Map.merge(
        %{
          calendar_integration: integration,
          provider: integration.provider,
          provider_calendar_id: "work",
          summary: "Design review",
          location: "",
          description: "",
          all_day: false,
          start_at: @start,
          end_at: DateTime.add(@start, 1, :hour),
          attendees: [%{"email" => "ada@example.com"}],
          last_notified_state: %{},
          sync_state: "synced"
        },
        attrs
      )
    )
  end

  # An occurrence as a Google sync caches it, under its series' iCalUID and
  # its original start.
  defp insert_occurrence(integration, series_uid, master_id, start) do
    stamp = Calendar.strftime(start, "%Y%m%dT%H%M%SZ")

    insert_event(integration, %{
      uid: "#{series_uid}_#{stamp}",
      provider_event_id: "#{master_id}_#{stamp}",
      recurring_event_id: master_id,
      recurrence_rule: "FREQ=WEEKLY;BYDAY=TU",
      provider_metadata: %{"iCalUID" => series_uid, "recurringEventId" => master_id},
      start_at: start,
      end_at: DateTime.add(start, 1, :hour)
    })
  end

  defp insert_caldav_occurrence(integration, series_uid, href) do
    insert_event(integration, %{
      uid: "#{series_uid}_20261110T093000",
      provider_event_id: href,
      recurrence_rule: "FREQ=WEEKLY;BYDAY=TU",
      provider_metadata: %{"uid" => series_uid},
      start_at: @second,
      end_at: DateTime.add(@second, 1, :hour)
    })
  end

  defp insert_outlook_occurrence(integration, uid, master_id, start \\ @start) do
    insert_event(integration, %{
      uid: uid,
      provider_event_id: "#{uid}-id",
      recurring_event_id: master_id,
      recurrence_rule: "FREQ=WEEKLY;BYDAY=TU",
      start_at: start,
      end_at: DateTime.add(start, 1, :hour),
      provider_metadata: %{
        "type" => "occurrence",
        "seriesMasterId" => master_id,
        "originalStart" => DateTime.to_iso8601(start)
      }
    })
  end

  defp cache_rule(integration, master_id, ical_uid \\ nil) do
    {:ok, _row} =
      SeriesRuleQueries.put(integration.id, master_id, %{
        rule: "FREQ=WEEKLY;BYDAY=TU",
        master_start: @start,
        ical_uid: ical_uid,
        fetched_at: DateTime.utc_now()
      })
  end

  defp invite(event, user) do
    assert %{added: {:ok, :sent}} =
             AttendeeNotifications.membership_changed(%{event | attendees: []}, event, user.id)

    delivered_entries()
  end

  defp invite_series(integration, first) do
    created = %{
      Repo.preload(first, :calendar_integration)
      | uid: "review@google.com",
        provider_event_id: "series1",
        recurring_event_id: nil,
        calendar_integration_id: integration.id
    }

    assert {:ok, :sent} = AttendeeNotifications.event_created(created, created.attendees)
    [invited] = delivered_entries()
    invited
  end

  defp move(event, integration, user, minted_id, deleted \\ :ok) do
    expect(Tymeslot.CalendarMock, :create_event, fn _payload, _context ->
      {:ok, CreatedEvent.provider_minted(minted_id, ical_uid: "#{minted_id}@google.com")}
    end)

    expect(Tymeslot.CalendarMock, :delete_event, fn _uid, _context, _opts -> deleted end)

    assert {:ok, %{uid: uid}} =
             Changes.move_event(user.id, event, %{integration: integration, calendar_id: "work"})

    assert uid == "#{minted_id}@google.com"
    {:ok, moved} = ProviderCalendarEventQueries.get_by_uid(integration.id, uid)
    moved
  end

  # Moves the series and caches the occurrences the destination's sync brings.
  defp move_series(stored, integration, user, uid, source \\ :removed) do
    written = %{uid: uid, id: "series2", calendar_id: "work", source: source}
    assert {:ok, _moved} = stored |> Repo.reload!() |> transfer(integration, user, written)

    cache_rule(integration, "series2")

    {insert_occurrence(integration, uid, "series2", @start),
     insert_occurrence(integration, uid, "series2", @second)}
  end

  defp transfer(stored, integration, user, written) do
    SeriesTransfer.move(
      user.id,
      stored,
      %{integration: integration, calendar_id: written.calendar_id},
      writer: fn _family, _transfer -> {:ok, written} end
    )
  end

  defp rebuilt(event) do
    Repo.delete!(event)

    insert_event(Repo.preload(event, :calendar_integration).calendar_integration, %{
      uid: event.uid,
      provider_event_id: event.provider_event_id
    })
  end

  # Moves the event an hour later and has its guests told, as "Tell guests"
  # does once the debounce is over.
  defp change_time(event, user) do
    later =
      event
      |> Repo.reload!()
      |> then(
        &Changeset.change(&1,
          start_at: DateTime.add(&1.start_at, 1, :hour),
          end_at: DateTime.add(&1.end_at, 1, :hour)
        )
      )
      |> Repo.update!()

    integrations = CalendarGrid.list_active_integrations(user.id)

    assert {:ok, :sent} = Changes.tell_guests(user.id, integrations, event, later, :this_only)

    assert :ok =
             perform_job(Worker, %{
               "event_id" => later.id,
               "kind" => "provider_calendar_event",
               "action" => "update"
             })

    delivered_entries()
  end

  defp cancel(event, user, scope) do
    assert {:ok, :sent} = AttendeeNotifications.event_deleted_confirm(event, user.id, scope)
    delivered_entries()
  end

  # The entries, by uid and SEQUENCE, the one queued email changes. Every uid
  # is followed by Tymeslot's own domain in an attachment.
  defp delivered_entries do
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :emails)
    assert_received {:email, email}
    refute_received {:email, _another}

    ~r/^UID:([^\r]+)@[^@\r]+\r?$.*?^SEQUENCE:(\d+)\r?$/ms
    |> Regex.scan(calendar_attachment(email).data, capture: :all_but_first)
    |> Enum.map(fn [uid, sequence] -> {uid, String.to_integer(sequence)} end)
  end

  defp rising?(sent) do
    sequences = Enum.map(sent, &elem(&1, 1))
    sequences == sequences |> Enum.uniq() |> Enum.sort()
  end
end
