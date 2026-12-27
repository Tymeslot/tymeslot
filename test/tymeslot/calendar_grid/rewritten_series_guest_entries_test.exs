defmodule Tymeslot.CalendarGrid.RewrittenSeriesGuestEntriesTest do
  @moduledoc """
  An edit of every occurrence of a series, or of one and every following one,
  files occurrences under new uids, while their guests keep the calendar
  entries they were emailed. What the organiser does afterwards is carried to
  the delivered attachment, which must name those entries, each with a SEQUENCE
  above the last one the guest was sent.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :notifications
  @moduletag :emails
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.AttendeeEmailDelivery

  alias Ecto.Changeset
  alias Tymeslot.CalendarGrid
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Integrations.Calendar.SeriesRuleQueries
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntrySchema
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity
  alias Tymeslot.Meetings.AttendeeNotifications.Worker

  @first ~U[2026-11-03 09:30:00.000000Z]
  @second ~U[2026-11-10 09:30:00.000000Z]
  @third ~U[2026-11-17 09:30:00.000000Z]
  @fourth ~U[2026-11-24 09:30:00.000000Z]
  @rule "FREQ=WEEKLY;BYDAY=TU"

  @series %{uid: "series", id: "/cal/series.ics", start: @first}

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)
    %{user: insert(:user)}
  end

  for provider <- ["google", "outlook", "caldav"] do
    describe "a #{provider} series edited from one occurrence on" do
      setup %{user: user} do
        integration = calendar(user, unquote(provider))
        cache_rule(integration, @series)
        second = occurrence(integration, @series, @second)
        third = occurrence(integration, @series, @third)
        tail = %{uid: "tail", id: "/cal/tail.ics", start: later(@second)}

        %{integration: integration, second: second, third: third, tail: tail}
      end

      test "keeps the entries of the dates emailed about on their own", ctx do
        [held_second] = retitle(ctx.second, ctx.user)
        [held_third] = retitle(ctx.third, ctx.user)

        [told_second, told_third] = split(ctx)

        [second] = ctx.integration |> occurrence(ctx.tail, later(@second)) |> retitle(ctx.user)
        [third] = ctx.integration |> occurrence(ctx.tail, later(@third)) |> retitle(ctx.user)

        assert rising?([held_second, told_second, second])
        assert rising?([held_third, told_third, third])
      end

      test "moves the entries of the following dates with the edited one", ctx do
        [{third, held}] = retitle(ctx.third, ctx.user)

        told = split(ctx)

        assert {_uid, moved} = List.keyfind(told, third, 0)
        assert moved > held
        assert length(told) == 2
      end

      test "tells a guest of the later dates who is not on the edited one", ctx do
        [{third, held}] = retitle(ctx.third, ctx.user)

        assert [{^third, moved}] = split(%{ctx | second: without_guests(ctx.second)})
        assert moved > held
      end

      test "tells them so when every occurrence is edited from it", ctx do
        [{third, held}] = retitle(ctx.third, ctx.user)
        answer = whole_series_answer(ctx.integration)

        assert [{^third, moved}] = edit(without_guests(ctx.second), ctx.user, :all, answer)
        assert moved > held
      end

      test "takes every date it reached from a guest it removed", ctx do
        [{third, held}] = retitle(ctx.third, ctx.user)

        cancelled =
          remove_guests(ctx.second, ctx.user, :following, {:ok, %{tail: split_off(ctx)}})

        assert {_uid, sequence} = List.keyfind(cancelled, third, 0)
        assert sequence > held
      end

      test "cancels each date's entry with the half it went to", ctx do
        [{second, _sequence}] = retitle(ctx.second, ctx.user)
        [{third, _sequence}] = retitle(ctx.third, ctx.user)
        split(ctx)

        head = occurrence(ctx.integration, @series, @first)
        tail = occurrence(ctx.integration, ctx.tail, later(@third))

        assert ["series"] = head |> cancel_series(ctx.user) |> uids()
        assert Enum.sort([second, third]) == tail |> cancel_series(ctx.user) |> uids()
      end

      test "changes the entry the edit was told about when no email had gone out before", ctx do
        [told] = split(ctx)
        [updated] = ctx.integration |> occurrence(ctx.tail, later(@second)) |> retitle(ctx.user)

        assert rising?([told, updated])
      end
    end

    describe "a #{provider} series whose guests hold a date under another uid" do
      setup %{user: user} do
        integration = calendar(user, unquote(provider))
        cache_rule(integration, @series)
        %{integration: integration, second: occurrence(integration, @series, @second)}
      end

      test "is changed and cancelled by that uid after a split from the date", ctx do
        hold(ctx.second, "from-before-the-move", 2)
        tail = %{uid: "tail", id: "/cal/tail.ics", start: later(@second)}

        assert [{"from-before-the-move", sequence}] = split(Map.put(ctx, :tail, tail))
        assert sequence > 2

        cancelled =
          ctx.integration
          |> occurrence(tail, later(@third))
          |> cancel_series(ctx.user)
          |> List.keyfind("from-before-the-move", 0)

        assert rising?([{"from-before-the-move", sequence}, cancelled])
      end

      test "is changed by the same uid each time the date is moved with the others", ctx do
        moved = %{@series | start: later(@first)}
        entry_uid = SeriesIdentity.entry_uid(ctx.second)

        first_told =
          Map.new(edit(ctx.second, ctx.user, :all, whole_series_answer(ctx.integration)))

        cache_rule(ctx.integration, moved)
        second = occurrence(ctx.integration, moved, later(@second))
        second_told = Map.new(edit(second, ctx.user, :all, whole_series_answer(ctx.integration)))

        assert Map.keys(first_told) == Map.keys(second_told)
        assert second_told[entry_uid] > first_told[entry_uid]
      end

      test "keeps two dates apart when one is moved to where the other was", ctx do
        [{second_uid, _sequence} = held] = retitle(ctx.second, ctx.user)
        third = occurrence(ctx.integration, @series, @third)

        told =
          edit(
            third,
            ctx.user,
            :all,
            whole_series_answer(ctx.integration),
            &DateTime.add(&1, 7, :day)
          )

        # The series' first date, the second and the edited third.
        assert length(uids(told)) == 3
        assert rising?([held, {second_uid, Map.new(told)[second_uid]}])

        moved = %{@series | start: @second}
        cache_rule(ctx.integration, moved)
        [again] = ctx.integration |> occurrence(moved, @third) |> retitle(ctx.user)
        assert elem(again, 0) == second_uid
      end

      test "gives a date a uid of its own when the guests hold its uid for another", ctx do
        third = occurrence(ctx.integration, @series, @third)
        [{third_uid, _sequence}] = retitle(third, ctx.user)

        third_told =
          edit(
            third,
            ctx.user,
            :all,
            whole_series_answer(ctx.integration),
            &DateTime.add(&1, 7, :day)
          )

        assert third_uid in uids(third_told)

        moved = %{@series | start: @second}
        cache_rule(ctx.integration, moved)

        [{new_uid, _sequence}] =
          ctx.integration
          |> occurrence(moved, @third)
          |> Changeset.change(uid: third.uid)
          |> Repo.update!()
          |> retitle(ctx.user)

        refute new_uid in uids(third_told)
      end
    end

    describe "a #{provider} series edited as a whole" do
      test "keeps the entries of its dates when the edit moves them", %{user: user} do
        integration = calendar(user, unquote(provider))
        cache_rule(integration, @series)
        second = occurrence(integration, @series, @second)
        [held_third] = integration |> occurrence(@series, @third) |> retitle(user)

        told = Map.new(edit(second, user, :all, whole_series_answer(integration)))

        moved = %{@series | start: later(@first)}
        cache_rule(integration, moved)
        [updated_second] = integration |> occurrence(moved, later(@second)) |> retitle(user)
        [updated_third] = integration |> occurrence(moved, later(@third)) |> retitle(user)

        assert rising?([{second.uid, told[second.uid]}, updated_second])

        {third_uid, _sequence} = held_third
        assert rising?([held_third, {third_uid, told[third_uid]}, updated_third])
      end

      test "sends every date where it is after a move nobody was told of", %{user: user} do
        integration = calendar(user, unquote(provider))
        cache_rule(integration, @series)
        first = occurrence(integration, @series, @first)
        # The entry of the invitation the series was created with.
        hold(first, "series", 0)
        [{third, _sequence}] = integration |> occurrence(@series, @third) |> retitle(user)

        integration
        |> occurrence(@series, @second)
        |> write(user, :all, whole_series_answer(integration))

        moved = %{@series | start: later(@first)}
        cache_rule(integration, moved)
        second = occurrence(integration, moved, later(@second))

        starts = told_starts(second, user, :all, whole_series_answer(integration))

        assert starts["series"] == later(later(@first))
        assert starts[third] == later(later(@third))
        assert second.start_at |> later() |> then(&(&1 in Map.values(starts)))
        assert map_size(starts) == 3
      end

      test "sends a date moved on its own from where it was moved to", %{user: user} do
        integration = calendar(user, unquote(provider))
        cache_rule(integration, @series)
        second = occurrence(integration, @series, @second)
        third = occurrence(integration, @series, @third)
        [{third_uid, _sequence}] = retitle(third, user)

        third
        |> Repo.reload!()
        |> Changeset.change(start_at: later(@third), end_at: later(later(@third)))
        |> Repo.update!()

        starts = told_starts(second, user, :all, whole_series_answer(integration))
        assert starts[third_uid] == later(later(@third))
      end

      test "takes every date from a guest the edit removed", %{user: user} do
        integration = calendar(user, unquote(provider))
        cache_rule(integration, @series)
        second = occurrence(integration, @series, @second)
        [{third, held}] = integration |> occurrence(@series, @third) |> retitle(user)

        cancelled = remove_guests(second, user, :all, whole_series_answer(integration))

        assert {_uid, sequence} = List.keyfind(cancelled, third, 0)
        assert sequence > held
      end

      test "keeps the entry of a date whose update was still held when it moved", %{user: user} do
        integration = calendar(user, unquote(provider))
        cache_rule(integration, @series)
        second = occurrence(integration, @series, @second)
        integration |> occurrence(@series, @third) |> tell_retitled(user)

        write(second, user, :all, whole_series_answer(integration))
        [held_third] = delivered("send_event_update_notification")

        moved = %{@series | start: later(@first)}
        cache_rule(integration, moved)
        [updated_third] = integration |> occurrence(moved, later(@third)) |> retitle(user)

        assert rising?([held_third, updated_third])
      end
    end
  end

  # Tuesdays at 09:00 in London, where the clocks go forward on 28 March 2027
  # and back on 31 October. Each case moves one date for all of them, to 09:00
  # on another day, and names the start each entry should then have.
  @crossings [
    {"onto summer time",
     %{
       starts: [~U[2027-03-16 09:00:00.000000Z], ~U[2027-03-30 08:00:00.000000Z]],
       edited: {~U[2027-03-23 09:00:00.000000Z], ~U[2027-03-29 08:00:00.000000Z]},
       moved: [~U[2027-03-22 09:00:00.000000Z], ~U[2027-04-05 08:00:00.000000Z]]
     }},
    {"onto winter time",
     %{
       starts: [~U[2027-10-12 08:00:00.000000Z], ~U[2027-11-02 09:00:00.000000Z]],
       edited: {~U[2027-10-26 08:00:00.000000Z], ~U[2027-11-01 09:00:00.000000Z]},
       moved: [~U[2027-10-18 08:00:00.000000Z], ~U[2027-11-08 09:00:00.000000Z]]
     }},
    {"with only another date crossing the change",
     %{
       starts: [~U[2027-03-16 09:00:00.000000Z], ~U[2027-03-23 09:00:00.000000Z]],
       edited: {~U[2027-03-30 08:00:00.000000Z], ~U[2027-04-04 08:00:00.000000Z]},
       moved: [~U[2027-03-21 09:00:00.000000Z], ~U[2027-03-28 08:00:00.000000Z]]
     }}
  ]

  for provider <- ["google", "outlook", "caldav"], {crossing, dates} <- @crossings do
    test "a #{provider} series moved #{crossing} keeps its time of day", %{user: user} do
      %{starts: [first, other], edited: {from, to}, moved: [moved_first, moved_other]} =
        unquote(Macro.escape(dates))

      integration = calendar(user, unquote(provider))
      series = Map.merge(@series, %{start: first, zone: "Europe/London"})
      cache_rule(integration, series)
      integration |> occurrence(series, first) |> hold("series", 0)
      [{other_uid, _sequence}] = integration |> occurrence(series, other) |> retitle(user)
      edited = occurrence(integration, series, from)

      answer = whole_series_answer(integration)
      starts = told_starts(edited, user, :all, answer, &DateTime.add(&1, DateTime.diff(to, from)))

      assert starts["series"] == moved_first
      assert starts[other_uid] == moved_other

      assert starts |> Map.values() |> Enum.sort(DateTime) ==
               Enum.sort([moved_first, moved_other, to], DateTime)
    end

    test "a #{provider} series moved #{crossing} is recorded as it was told", %{user: user} do
      %{starts: [first, other], edited: {from, to}, moved: [_first, moved_other]} =
        unquote(Macro.escape(dates))

      integration = calendar(user, unquote(provider))
      series = Map.merge(@series, %{start: first, zone: "Europe/London"})
      cache_rule(integration, series)
      other = occurrence(integration, series, other)
      [{other_uid, _sequence}] = retitle(other, user)
      edited = occurrence(integration, series, from)

      answer = whole_series_answer(integration)
      write(edited, user, :all, answer, &DateTime.add(&1, DateTime.diff(to, from)))

      assert [recorded] = other |> SeriesEntries.recorded() |> Enum.filter(&(&1.uid == other_uid))
      assert {recorded.start, recorded.end} == {moved_other, later(moved_other)}
    end
  end

  for provider <- ["google", "outlook", "caldav"] do
    test "a #{provider} date recorded an hour off is moved from where the calendar has it", %{
      user: user
    } do
      integration = calendar(user, unquote(provider))
      cache_rule(integration, @series)
      second = occurrence(integration, @series, @second)
      third = occurrence(integration, @series, @third)
      hold(%{third | start_at: later(@third), end_at: later(later(@third))}, "third", 3)

      starts = told_starts(second, user, :all, whole_series_answer(integration))
      assert starts["third"] == later(@third)
    end
  end

  # Up to v1.66.0 a write to the whole series recorded each entry at its new
  # start, under the uid it had before, and said neither who holds it nor
  # which uid the occurrence has once synced.
  for provider <- ["google", "caldav"] do
    describe "a #{provider} series an older release moved an hour" do
      setup %{user: user} do
        integration = calendar(user, unquote(provider))
        moved = %{@series | start: later(@first)}
        cache_rule(integration, moved)
        old_uid = filed(unquote(provider), @series, stamp(@second), @second)[:uid]
        second = occurrence(integration, moved, later(@second))
        recorded_by_older_release(second, old_uid, later(@second), 4)

        %{integration: integration, moved: moved, second: second, old_uid: old_uid}
      end

      test "changes the entry the guests hold when a date is edited", ctx do
        [{uid, sequence}] = retitle(ctx.second, ctx.user)

        assert uid == ctx.old_uid
        assert sequence > 4
      end

      test "still changes it after every date has moved again", ctx do
        third = occurrence(ctx.integration, ctx.moved, later(@third))
        told = edit(third, ctx.user, :all, whole_series_answer(ctx.integration))

        moved = %{@series | start: later(ctx.moved.start)}
        cache_rule(ctx.integration, moved)

        [updated] =
          ctx.integration |> occurrence(moved, later(later(@second))) |> retitle(ctx.user)

        assert rising?([{ctx.old_uid, 4}, List.keyfind(told, ctx.old_uid, 0), updated])
      end

      test "leaves an entry alone whose uid a date still has", ctx do
        third = occurrence(ctx.integration, ctx.moved, later(@third))
        fourth = occurrence(ctx.integration, ctx.moved, later(@fourth))
        recorded_by_older_release(third, third.uid, fourth.start_at, 3)

        [{uid, _sequence}] = retitle(third, ctx.user)
        assert uid == third.uid
      end
    end
  end

  test "an Outlook date an older release emailed about keeps its entry after a split", %{
    user: user
  } do
    integration = calendar(user, "outlook")
    cache_rule(integration, @series)
    second = occurrence(integration, @series, @second)
    third = occurrence(integration, @series, @third)
    recorded_by_older_release(third, third.uid, @third, 4)
    tail = %{uid: "tail", id: "/cal/tail.ics", start: later(@second)}

    told = split(%{user: user, integration: integration, second: second, tail: tail})
    [updated] = integration |> occurrence(tail, later(@third)) |> retitle(user)

    assert rising?([{third.uid, 4}, List.keyfind(told, third.uid, 0), updated])
  end

  defp recorded_by_older_release(event, uid, start, sequence) do
    {:ok, address} = Occurrence.series_address(event)

    Repo.insert!(%SeriesEntrySchema{
      calendar_integration_id: event.calendar_integration_id,
      series_address: SeriesEntries.address_key(address),
      entry_uid: uid,
      start_at: start,
      end_at: later(start),
      sent_sequence: sequence
    })
  end

  defp calendar(user, provider),
    do: insert(:calendar_integration, user: user, provider: provider, calendar_paths: ["/cal/"])

  defp later(start), do: DateTime.add(start, 1, :hour)

  defp uids(entries), do: entries |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  # The emails changed one entry, each above the one before it.
  defp rising?(entries) do
    sequences = Enum.map(entries, &elem(&1, 1))
    assert [_one] = entries |> uids() |> Enum.uniq()
    sequences == sequences |> Enum.uniq() |> Enum.sort()
  end

  defp cache_rule(%{provider: "caldav"}, _series), do: :ok

  defp cache_rule(integration, series) do
    {:ok, _row} =
      SeriesRuleQueries.put(integration.id, series.id, %{
        rule: @rule,
        master_start: series.start,
        ical_uid: series.uid,
        fetched_at: DateTime.utc_now()
      })
  end

  # An occurrence as a sync caches it, filed under its slot in the series: in
  # UTC by Google, on the series' wall clock by a CalDAV server, and under a uid
  # of its own by Outlook.
  defp occurrence(%{provider: provider} = integration, series, start) do
    insert_timed_event(
      integration,
      [
        provider: provider,
        recurrence_rule: @rule,
        start_at: start,
        end_at: later(start),
        timezone: zone(series),
        # An address of the test's own: how often one is emailed is limited.
        attendees: [%{"email" => "guest-#{integration.id}@example.com"}],
        sync_state: "synced"
      ] ++ filed(provider, series, stamp(start), start)
    )
  end

  defp stamp(start), do: Calendar.strftime(start, "%Y%m%dT%H%M%S")

  defp zone(series), do: Map.get(series, :zone, "Etc/UTC")
  defp wall(series, start), do: start |> DateTime.shift_zone!(zone(series)) |> stamp()

  defp filed("google", series, stamp, _start) do
    [
      uid: "#{series.uid}_#{stamp}Z",
      provider_event_id: "#{series.id}_#{stamp}Z",
      recurring_event_id: series.id,
      provider_metadata: %{"iCalUID" => series.uid}
    ]
  end

  defp filed("outlook", series, stamp, start) do
    uid = "outlook-#{series.uid}-#{stamp}"

    [
      uid: uid,
      provider_event_id: "#{uid}-id",
      recurring_event_id: series.id,
      provider_metadata: %{"type" => "occurrence", "originalStart" => DateTime.to_iso8601(start)}
    ]
  end

  defp filed("caldav", series, _stamp, start) do
    [
      uid: "#{series.uid}_#{wall(series, start)}",
      provider_event_id: series.id,
      provider_metadata: %{"uid" => series.uid},
      raw_ical: """
      BEGIN:VCALENDAR
      VERSION:2.0
      BEGIN:VEVENT
      UID:#{series.uid}
      DTSTAMP:20261101T090000Z
      DTSTART;TZID=#{zone(series)}:#{wall(series, series.start)}
      DURATION:PT1H
      RRULE:#{@rule}
      SUMMARY:Review
      END:VEVENT
      END:VCALENDAR
      """
    ]
  end

  # Records that the guests hold `event`'s entry under `uid`, as after a move
  # from another calendar.
  defp hold(event, uid, sequence) do
    entry = SeriesIdentity.sent_entry(event, uid, sequence)
    guests = Enum.map(event.attendees, & &1["email"])
    :ok = SeriesEntries.record(event, [entry], {:sent, guests})
  end

  defp without_guests(event), do: event |> Changeset.change(attendees: []) |> Repo.update!()

  # Splits the series at its second occurrence, the rest an hour later.
  defp split(ctx) do
    entries = edit(ctx.second, ctx.user, :following, {:ok, %{tail: split_off(ctx)}})
    # The sync the split asks for reads both halves' rules.
    cache_rule(ctx.integration, @series)
    cache_rule(ctx.integration, ctx.tail)
    entries
  end

  defp split_off(%{integration: %{provider: "caldav"}, tail: tail}),
    do: %{uid: tail.uid, href: tail.id}

  defp split_off(%{tail: tail}), do: %{uid: tail.uid, id: tail.id}

  defp whole_series_answer(%{provider: "caldav"}), do: {:ok, %{document: "DOCUMENT"}}
  defp whole_series_answer(_integration), do: :ok

  # Moves the occurrence in `scope`, an hour later unless `move` says
  # otherwise, and tells its guests.
  defp edit(event, user, scope, answer, move \\ &later/1) do
    write_and_tell(event, user, scope, answer, move)
    delivered("send_event_update_notification")
  end

  # Moves the occurrence as `edit/5` does, and answers the start the email gives
  # each entry.
  defp told_starts(event, user, scope, answer, move \\ &later/1) do
    write_and_tell(event, user, scope, answer, move)
    [email] = deliver_all("send_event_update_notification")
    entry_starts(email)
  end

  defp write_and_tell(event, user, scope, answer, move) do
    updated = write(event, user, scope, answer, move)
    integrations = CalendarGrid.list_active_integrations(user.id)
    assert {:ok, :sent} = Changes.tell_guests(user.id, integrations, event, updated, scope)
  end

  defp write(event, user, scope, answer, move \\ &later/1) do
    expect(Tymeslot.CalendarMock, :update_event, fn _uid, _payload, _context -> answer end)
    changes = %{start_at: move.(event.start_at), end_at: move.(event.end_at)}
    assert {:ok, updated} = Changes.update_event(user.id, event, changes, recurrence_scope: scope)
    updated
  end

  # Takes every guest off the occurrences in `scope`, which tells them.
  defp remove_guests(event, user, scope, answer) do
    expect(Tymeslot.CalendarMock, :update_event, fn _uid, _payload, _context -> answer end)

    assert {:ok, updated} =
             Changes.update_event(user.id, event, %{attendees: []}, recurrence_scope: scope)

    assert %{removed: {:ok, :sent}} =
             AttendeeNotifications.membership_changed(event, updated, user.id)

    delivered("send_calendar_invitation")
  end

  # Retitles the occurrence on its own and has its guests told.
  defp retitle(event, user) do
    tell_retitled(event, user)

    assert :ok =
             perform_job(Worker, %{
               "event_id" => event.id,
               "kind" => "provider_calendar_event",
               "action" => "update"
             })

    delivered("send_event_update_notification")
  end

  # What waits out the debounce, in which further changes join it.
  defp tell_retitled(event, user) do
    retitled = event |> Changeset.change(summary: "Review (room 4)") |> Repo.update!()
    integrations = CalendarGrid.list_active_integrations(user.id)
    assert {:ok, :sent} = Changes.tell_guests(user.id, integrations, event, retitled, :this_only)
  end

  defp cancel_series(event, user) do
    assert {:ok, :sent} = AttendeeNotifications.event_deleted_confirm(event, user.id, :series)
    delivered("send_calendar_invitation")
  end

  defp delivered(action) do
    [email] = deliver_all(action)
    Repo.delete_all(Oban.Job)
    entry_sequences(email)
  end
end
