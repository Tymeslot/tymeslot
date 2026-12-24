defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.MissingBookingsTest do
  @moduledoc """
  What a CalDAV sync does with a booking whose event is missing from its
  calendar: cancelled when the event is gone from the whole account, kept
  when it was moved, and asked about again when the account cannot say.

  The bookings are shaped as real CalDAV ones: linked by `calendar_uid`, with
  no `provider_event_id`.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateSchema
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  @booking "booking@test"
  # In the account, but not among the calendars the integration syncs.
  @unselected "/calendars/user/unselected/"

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    :ok
  end

  describe "a full listing the event is missing from" do
    test "cancels the booking and tells the guest when no calendar has the event" do
      integration = integration(3)
      meeting = booking(integration, path1())
      serve(%{})

      assert :ok = sync(integration)

      assert_cancelled(meeting)
      refute @booking in cached_uids(integration)
      assert_searched([path1(), path2(), @unselected])
    end

    test "keeps a booking moved to a calendar read after its old one" do
      integration = integration(3)
      meeting = booking(integration, path1())
      serve(%{resources: %{path2() => [moved_to(path2(), meeting)]}})

      assert :ok = sync(integration)

      assert_kept(meeting, path2())
      assert cached_href(integration, @booking) == "#{path2()}moved.ics"
    end

    test "keeps a booking moved to a calendar read before its old one" do
      integration = integration(3)
      meeting = booking(integration, path2())
      serve(%{resources: %{path1() => [moved_to(path1(), meeting)]}})

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      assert cached_href(integration, @booking) == "#{path1()}moved.ics"
    end

    # A copy of the event in a second calendar is no move.
    test "leaves a booking where it is while its own calendar still has the event" do
      integration = integration(3)
      meeting = booking(integration, path2())

      unmoved = {"#{path2()}#{@booking}.ics", ical_at(@booking, meeting.start_time)}

      serve(%{resources: %{path1() => [moved_to(path1(), meeting)], path2() => [unmoved]}})

      assert :ok = sync(integration)
      assert_kept(meeting, path2())
    end

    test "leaves a booking where it is while its own calendar does not answer" do
      integration = integration(3)
      meeting = booking(integration, path2())
      moved = moved_to(path1(), meeting)
      serve(%{resources: %{path1() => [moved]}, failing: %{path2() => 503}})

      assert :ok = sync(integration)
      assert_kept(meeting, path2())

      serve(%{resources: %{path1() => [moved]}})
      assert :ok = sync(integration)
      assert_kept(meeting, path1())
    end

    test "cancels nothing when the event stands somewhere but cannot be read" do
      integration = integration(3)
      meeting = booking(integration, path1())
      {href, ical} = moved_to(@unselected, meeting)
      unreadable = String.replace(ical, ~r/DTSTART:.*/, "DTSTART:garbage")
      serve(%{resources: %{@unselected => [{href, unreadable}]}})

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      assert @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "old"
    end

    test "keeps a booking of which only another person's calendar has a copy, where it is" do
      integration = integration(3, calendar_list: with_colleague())
      meeting = booking(integration, path1())
      serve(%{resources: %{@unselected => [moved_to(@unselected, meeting)]}})

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      refute @booking in cached_uids(integration)
    end

    test "finds the host's own event before another person's copy" do
      integration = integration(3, calendar_list: with_colleague(path2()))
      meeting = booking(integration, path1())

      serve(%{
        resources: %{
          path2() => [moved_to(path2(), meeting)],
          @unselected => [moved_to(@unselected, meeting)]
        }
      })

      assert :ok = sync(integration)
      assert_kept(meeting, @unselected)
    end

    test "tells the host of a time changed along with a move to a calendar not synced" do
      integration = integration(3)
      meeting = booking(integration, path1())
      later = DateTime.add(meeting.start_time, 2, :hour)

      serve(%{
        resources: %{@unselected => [moved_to(@unselected, %{meeting | start_time: later})]}
      })

      assert :ok = sync(integration)

      assert %{
               status: :confirmed,
               calendar_path: @unselected,
               calendar_sync_status: :externally_modified
             } = Repo.reload!(meeting)
    end

    test "keeps a booking moved to a listed calendar that is not synced, and follows it" do
      integration = integration(3)
      meeting = booking(integration, path1())
      serve(%{resources: %{@unselected => [moved_to(@unselected, meeting)]}})

      assert :ok = sync(integration)

      assert_kept(meeting, @unselected)
      refute @booking in cached_uids(integration)
    end

    # The path would resolve to nothing, and the next change to the booking
    # fail with it.
    test "keeps a booking moved to a calendar the integration does not list, path and all" do
      integration = integration(3, calendar_list: listed([path1(), path2()]))
      meeting = booking(integration, path1())
      serve(%{resources: %{@unselected => [moved_to(@unselected, meeting)]}})

      assert :ok = sync(integration)
      assert_kept(meeting, path1())
    end

    test "keeps the booking, its row and the CTag while a lookup fails, then cancels it" do
      integration = integration(2)
      meeting = booking(integration, path1())
      serve(%{failing: %{@unselected => 503}})

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      assert @booking in cached_uids(integration)
      # The walk went on to the second calendar.
      assert "stays-#{path2()}" in cached_uids(integration)
      assert tokens(integration) == %{path1() => "old", path2() => "new"}
      assert sync_failures(integration) == 0

      serve(%{})
      assert :ok = sync(integration)

      assert_cancelled(meeting)
      refute @booking in cached_uids(integration)
      assert tokens(integration) == %{path1() => "new", path2() => "new"}
    end

    test "leaves the booking alone and finishes when the server refuses a lookup" do
      integration = integration(2)
      meeting = booking(integration, path1())
      serve(%{failing: %{@unselected => 403}})

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      refute @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "new"
    end

    # A 404 to the listing of the calendars is no answer about the event.
    test "leaves the booking alone when the account's calendars cannot be listed" do
      integration = integration(2)
      meeting = booking(integration, path1())
      serve(%{failing: %{:discovery => 404}})

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      assert tokens(integration)[path1()] == "new"
    end

    test "gives up a lookup that has failed for days, leaving the booking alone" do
      integration = integration(2)
      meeting = booking(integration, path1())
      serve(%{failing: %{@unselected => 503}})

      # The first lookup is not the last, however long ago the last sync was.
      confirmed_days_ago(integration, 4)
      assert :ok = sync(integration)
      assert @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "old"

      missing_for_days(integration, 4)
      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      refute @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "new"
    end

    test "looks up a limited number per run and gets through the rest in the next ones" do
      integration = integration(2)
      uids = for n <- 1..25, do: "booking-#{n}@test"

      meetings =
        for {uid, days_ahead} <- Enum.with_index(uids, 30),
            do: booking(integration, path1(), uid, days_ahead)

      others = for n <- 1..25, do: "other-#{n}@test"
      insert_confirmed_events(integration, path1(), others)
      serve(%{resources: %{path1() => Enum.map(others, &resource(path1(), &1))}})

      assert :ok = sync(integration)

      assert Enum.count(meetings, &(Repo.reload!(&1).status == :cancelled)) == 20
      assert Enum.count(uids, &(&1 in cached_uids(integration))) == 5
      assert tokens(integration)[path1()] == "old"

      assert :ok = sync(integration)

      assert Enum.reject(meetings, &(Repo.reload!(&1).status == :cancelled)) == []
      assert tokens(integration)[path1()] == "new"
    end

    test "keeps the row of an event that was linked to a booking during the lookups" do
      integration = integration(2)
      asked = booking(integration, path1())
      insert_confirmed_events(integration, path1(), ["linked-late@test"])

      ReqTest.stub(:tymeslot_http, fn conn ->
        unless Repo.exists?(from m in "meetings", where: m.calendar_uid == "linked-late@test") do
          if conn.request_path == @unselected,
            do: meeting(integration, path1(), "linked-late@test", 40)
        end

        CalDAVAccountStub.serve(conn, account(%{}))
      end)

      assert :ok = sync(integration)

      assert_cancelled(asked)
      assert "linked-late@test" in cached_uids(integration)
      assert tokens(integration)[path1()] == "old"

      assert :ok = sync(integration)
      refute "linked-late@test" in cached_uids(integration)
    end

    test "reports another calendar's failure rather than the outstanding check" do
      integration = integration(3)
      insert_confirmed_events(integration, path1(), ["a@test", "b@test"])
      meeting = booking(integration, path2())

      serve(%{resources: %{path1() => []}, failing: %{@unselected => 503}})

      assert {:discard, reason} = sync(integration)
      assert reason =~ "circuit breaker"
      assert_kept(meeting, path2())
      assert @booking in cached_uids(integration)
    end
  end

  describe "a delta that reports the event deleted" do
    test "cancels the booking and tells the guest when no calendar has the event" do
      integration = integration(1)
      meeting = booking(integration, path1())
      # The server is free to spell the href its own way.
      serve(%{
        deltas: %{path1() => %{deleted: ["https://dav.example.com#{path1()}booking%40test.ics"]}}
      })

      assert :ok = sync(integration)

      assert_cancelled(meeting)
      refute @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "new"
    end

    test "keeps a booking moved to another calendar" do
      integration = integration(1)
      meeting = booking(integration, path1())

      serve(%{
        resources: %{path2() => [moved_to(path2(), meeting)]},
        deltas: %{path1() => deleted(), path2() => %{changed: [moved_to(path2(), meeting)]}}
      })

      assert :ok = sync(integration)

      assert_kept(meeting, path2())
      assert cached_href(integration, @booking) == "#{path2()}moved.ics"
      assert tokens(integration) == %{path1() => "new", path2() => "new"}
    end

    test "follows a booking moved to a calendar whose delta is read first" do
      integration = integration(1)
      meeting = booking(integration, path2())

      serve(%{
        resources: %{path1() => [moved_to(path1(), meeting)]},
        deltas: %{
          path1() => %{changed: [moved_to(path1(), meeting)]},
          path2() => %{deleted: ["#{path2()}#{@booking}.ics"]}
        }
      })

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      assert tokens(integration) == %{path1() => "new", path2() => "new"}
    end

    test "keeps a booking deleted and recreated in one delta, without a lookup" do
      integration = integration(1)
      meeting = booking(integration, path1())
      serve(%{deltas: %{path1() => Map.put(deleted(), :changed, [moved_to(path1(), meeting)])}})

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      assert cached_href(integration, @booking) == "#{path1()}moved.ics"
      refute_received {:dav_report, _path, _uid}
    end

    test "keeps a booking recreated as a series in one delta, without a lookup" do
      integration = integration(1)
      meeting = booking(integration, path1())

      # A queued edit keeps the row under the bare UID and the old href.
      Repo.update_all(ProviderCalendarEventSchema, set: [sync_state: "failed"])

      {href, ical} = moved_to(path1(), meeting)
      series = String.replace(ical, "SUMMARY:", "RRULE:FREQ=WEEKLY;COUNT=3\nSUMMARY:")
      serve(%{deltas: %{path1() => Map.put(deleted(), :changed, [{href, series}])}})

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      assert @booking in cached_uids(integration)
      assert Enum.any?(cached_uids(integration), &String.starts_with?(&1, @booking <> "_"))
      refute_received {:dav_report, _path, _uid}
    end

    test "holds the token while a lookup fails, applies the rest, and cancels once answered" do
      integration = integration(1)
      meeting = booking(integration, path1())
      insert_confirmed_events(integration, path1(), ["unlinked@test"])

      deltas = %{
        path1() => %{
          changed: [resource(path1(), "new@test")],
          deleted: ["#{path1()}#{@booking}.ics", "#{path1()}unlinked@test.ics"]
        }
      }

      serve(%{deltas: deltas, failing: %{path2() => 503}})
      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      assert @booking in cached_uids(integration)
      assert "new@test" in cached_uids(integration)
      refute "unlinked@test" in cached_uids(integration)
      assert tokens(integration) == %{path1() => "old", path2() => "new"}

      serve(%{deltas: deltas})
      assert :ok = sync(integration)

      assert_cancelled(meeting)
      assert tokens(integration) == %{path1() => "new", path2() => "new"}
    end

    test "looks nothing up for an unlinked event or a booking that is over" do
      integration = integration(1)
      over = booking(integration, path1())
      yesterday = DateTime.add(DateTime.utc_now(:second), -1, :day)

      over
      |> Changeset.change(
        start_time: DateTime.add(yesterday, -1, :hour),
        end_time: yesterday
      )
      |> Repo.update!()

      insert_confirmed_events(integration, path1(), ["unlinked@test"])

      serve(%{
        deltas: %{
          path1() => %{deleted: ["#{path1()}#{@booking}.ics", "#{path1()}unlinked@test.ics"]}
        }
      })

      assert :ok = sync(integration)

      assert_kept(over, path1())
      assert cached_uids(integration) == ["stays-#{path2()}", "stays-#{path1()}"]
      refute_received {:dav_report, _path, _uid}
    end
  end

  # Both synced calendars hold an event that stays, so that one event missing
  # is not a calendar emptied, which the deletion breaker refuses.
  defp integration(tier, attrs \\ []) do
    integration =
      insert(
        :calendar_integration,
        Keyword.merge(
          [
            provider: "caldav",
            is_active: true,
            caldav_sync_tier: tier,
            caldav_sync_tokens: %{path1() => "old", path2() => "old"},
            calendar_paths: [path1(), path2()],
            calendar_list: listed([path1(), path2(), @unselected])
          ],
          attrs
        )
      )

    for path <- [path1(), path2()],
        do: insert_confirmed_events(integration, path, ["stays-#{path}"])

    integration
  end

  defp listed(paths),
    do: for(path <- paths, do: %{id: path, path: path, selected: path != @unselected})

  # The calendars listed, `path` among them a colleague's.
  defp with_colleague(path \\ @unselected) do
    for entry <- listed([path1(), path2(), @unselected]),
        do: if(entry.id == path, do: Map.put(entry, :owner_name, "Grace"), else: entry)
  end

  defp booking(integration, path, uid \\ @booking, days_ahead \\ 30) do
    insert_confirmed_events(integration, path, [uid])
    meeting(integration, path, uid, days_ahead)
  end

  defp meeting(integration, path, uid, days_ahead) do
    start_time = DateTime.add(DateTime.utc_now(:second), days_ahead, :day)

    insert(:meeting,
      calendar_integration_id: integration.id,
      organizer_user_id: integration.user_id,
      calendar_uid: uid,
      provider_event_id: nil,
      calendar_path: path,
      status: :confirmed,
      start_time: start_time,
      end_time: DateTime.add(start_time, 1, :hour)
    )
  end

  defp serve(overrides) do
    account = account(overrides)
    ReqTest.stub(:tymeslot_http, &CalDAVAccountStub.serve(&1, account))
  end

  defp account(overrides) do
    stays =
      for path <- [path1(), path2()], into: %{}, do: {path, [resource(path, "stays-#{path}")]}

    resources =
      Map.merge(stays, Map.get(overrides, :resources, %{}), fn
        _path, _stays, [] -> []
        _path, stays, more -> stays ++ more
      end)

    %{
      calendars: [path1(), path2(), @unselected],
      tokens: %{path1() => "new", path2() => "new"},
      notify: self()
    }
    |> Map.merge(overrides)
    |> Map.put(:resources, resources)
  end

  defp resource(path, uid), do: {"#{path}#{uid}.ics", future_ical(uid)}

  # A client that moves an event need not keep the resource's name.
  # The start comes from the meeting: read from the clock again, it could fall
  # a second later, which the sync rightly reports as a changed time.
  defp moved_to(path, meeting),
    do: {"#{path}moved.ics", ical_at(@booking, meeting.start_time)}

  defp deleted, do: %{deleted: ["#{path1()}#{@booking}.ics"]}

  defp sync(integration),
    do: perform_job(SyncCalDavCalendarWorker, %{"calendar_integration_id" => integration.id})

  defp tokens(integration), do: Repo.reload!(integration).caldav_sync_tokens

  defp confirmed_days_ago(integration, days) do
    Repo.update_all(
      from(e in ProviderCalendarEventSchema, where: e.calendar_integration_id == ^integration.id),
      set: [synced_at: DateTime.add(DateTime.utc_now(:microsecond), -days, :day)]
    )
  end

  defp missing_for_days(integration, days) do
    {1, _rows} =
      Repo.update_all(
        from(e in ProviderCalendarEventSchema,
          where: e.calendar_integration_id == ^integration.id and not is_nil(e.missing_since)
        ),
        set: [missing_since: DateTime.add(DateTime.utc_now(:microsecond), -days, :day)]
      )
  end

  defp sync_failures(integration) do
    Repo.one(
      from h in IntegrationHealthStateSchema,
        where: h.integration_type == :calendar and h.integration_id == ^integration.id,
        select: h.consecutive_sync_failures
    ) || 0
  end

  defp cached_uids(integration) do
    Repo.all(
      from e in ProviderCalendarEventSchema,
        where: e.calendar_integration_id == ^integration.id,
        select: e.uid,
        order_by: e.uid
    )
  end

  defp cached_href(integration, uid) do
    Repo.one(
      from e in ProviderCalendarEventSchema,
        where: e.calendar_integration_id == ^integration.id and e.uid == ^uid,
        select: e.provider_event_id
    )
  end

  defp assert_cancelled(meeting) do
    assert %{status: :cancelled, calendar_sync_status: :externally_deleted} =
             Repo.reload!(meeting)

    assert_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_cancellation_emails", "meeting_id" => meeting.id}
    )
  end

  defp assert_kept(meeting, calendar_path) do
    assert %{status: :confirmed, calendar_sync_status: nil, calendar_path: ^calendar_path} =
             Repo.reload!(meeting)

    refute_enqueued(worker: EmailWorker)
  end

  defp assert_searched(paths) do
    for path <- paths, do: assert_received({:dav_report, ^path, @booking})
  end
end
