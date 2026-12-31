defmodule Tymeslot.Integrations.Calendar.Outlook.EditedOccurrenceSyncTest do
  @moduledoc """
  One date of an Outlook series edited on its own. Graph lists an unchanged
  occurrence without its iCalendar UID and an edited one with it, and does not
  document whether the edited one keeps its id. Either way the date is on the
  calendar once, from the sync that reads the edit to the weekly full read that
  removes what it does not list.

  Only the HTTP client is stubbed, with Graph as this account sees it
  (`Tymeslot.Test.OutlookCalendarFeeds`).
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration
  @moduletag sync: :mox_global

  import Mox
  import Tymeslot.Test.OutlookCalendarFeeds

  alias Ecto.Changeset
  alias Tymeslot.Availability.Bookability
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.Integrations.Calendar.ColourOverride
  alias Tymeslot.Integrations.Calendar.ColourOverrideQueries
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.EventNormaliser
  alias Tymeslot.Integrations.Calendar.Outlook.FeedHoldings
  alias Tymeslot.Integrations.Calendar.Outlook.SyncCycle
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.UndeliveredUpdateQueries
  alias Tymeslot.Meetings.AttendeeNotifications.LastNotifiedState

  @guest "ada@example.com"

  # The circuit breaker runs the reads in its own process.
  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub_with(OutlookCalendarAPIMock, OutlookCalendarAPI)
    start = DateTime.new!(Date.add(Date.utc_today(), 30), ~T[09:00:00])

    %{
      start: start,
      integration: outlook(calendar_list: Enum.take(calendar_list(), 1))
    }
  end

  describe "an occurrence that keeps its id when it is edited" do
    test "is cached once, as edited, through the weekly full read", ctx do
      sync(ctx, [master(ctx), stub(ctx, "occ-1")])
      assert [%{id: row_id, uid: "occ-1", summary: "Stand-up"}] = rows(ctx)

      sync(ctx, [exception(ctx, "occ-1")])
      assert [%{id: ^row_id, uid: "ical-date-1", summary: "Moved"}] = rows(ctx)

      full_read(ctx, [master(ctx), exception(ctx, "occ-1")])
      assert [%{id: ^row_id, uid: "ical-date-1", summary: "Moved"}] = rows(ctx)
    end

    test "keeps the colour and the video its organiser gave it", ctx do
      video = insert(:video_integration, user: owner(ctx))
      sync(ctx, [master(ctx), stub(ctx, "occ-1")])
      choose_colour(ctx, "occ-1", "sage")

      ctx
      |> rows()
      |> hd()
      |> Changeset.change(video_link: "https://video.example/1", video_integration_id: video.id)
      |> Repo.update!()

      sync(ctx, [exception(ctx, "occ-1")])

      assert [%{uid: "ical-date-1", video_link: "https://video.example/1"}] = rows(ctx)
      assert [%{provider_uid: "ical-date-1", colour: "sage"}] = Repo.all(ColourOverride)
    end

    test "is cached once when one read lists it both ways", ctx do
      sync(ctx, [master(ctx), stub(ctx, "occ-1"), exception(ctx, "occ-1")])

      assert [%{uid: "ical-date-1", summary: "Moved"}] = rows(ctx)
    end

    test "is deleted when its edit is read before the delete runs", ctx do
      sync(ctx, [master(ctx), stub(ctx, "occ-1")])
      [row] = rows(ctx)
      {:ok, token} = Changes.schedule_delete(ctx.integration.user_id, row, :occurrence, [])

      notified(ctx, [exception(ctx, "occ-1")])
      assert [%{uid: "ical-date-1"}] = rows(ctx)

      stub(Tymeslot.CalendarMock, :fetch_event, fn _ref, _context -> {:ok, %{}} end)

      expect(Tymeslot.CalendarMock, :delete_event, fn "ical-date-1", _context, opts ->
        assert opts[:provider_event_id] == "occ-1"
        :ok
      end)

      Phoenix.PubSub.subscribe(Tymeslot.PubSub, "calendar_events:#{ctx.integration.user_id}")
      Oban.drain_queue(queue: :calendar_events, with_scheduled: true)

      assert_receive {:calendar_delete_result, _user_id, ^token, :deleted}
      assert rows(ctx) == []
    end

    test "has its guests told by an email queued before its edit is read", ctx do
      sync(ctx, [master(ctx), stub(ctx, "occ-1")])
      [row] = rows(ctx)
      tell_guest(ctx, row)
      assert %{success: 1} = Oban.drain_queue(queue: :emails, with_scheduled: true)
      assert [%{args: %{"event_uid" => "occ-1"}}] = all_enqueued(queue: :emails)

      notified(ctx, [ctx |> exception("occ-1") |> invite()])

      assert [{@guest, "Moved"}] = deliver_updates()
    end

    test "goes when Graph removes it", ctx do
      sync(ctx, [master(ctx), stub(ctx, "occ-1")])
      sync(ctx, [exception(ctx, "occ-1")])
      sync(ctx, [removed("occ-1")])

      assert rows(ctx) == []
    end
  end

  describe "an occurrence given another id when it is edited" do
    for {order, batches} <- [
          {"removed and listed in one read", [[:removed, :exception]]},
          {"listed and removed in one read", [[:exception, :removed]]},
          {"listed by one read and removed by the next", [[:exception], [:removed]]},
          {"removed by one read and listed by the next", [[:removed], [:exception]]}
        ] do
      test "is cached once when #{order}", ctx do
        sync(ctx, [master(ctx), stub(ctx, "occ-1")])

        for batch <- unquote(batches) do
          sync(
            ctx,
            Enum.map(batch, fn
              :removed -> removed("occ-1")
              :exception -> exception(ctx, "exc-1")
            end)
          )
        end

        assert [%{uid: "ical-date-1", provider_event_id: "exc-1", summary: "Moved"}] = rows(ctx)

        full_read(ctx, [master(ctx), exception(ctx, "exc-1")])
        assert [%{uid: "ical-date-1", provider_event_id: "exc-1"}] = rows(ctx)
      end
    end
  end

  # A notification has the occurrence read by its id, which gives it in full
  # though it is unchanged.
  test "an unchanged occurrence read in full stays through the weekly full read", ctx do
    sync(ctx, [master(ctx), stub(ctx, "occ-1")])
    [%{id: row_id}] = rows(ctx)

    in_full = ctx |> exception("occ-1") |> Map.merge(%{"type" => "occurrence"})
    notified(ctx, [in_full])
    assert [%{id: ^row_id, uid: "ical-date-1"}] = rows(ctx)

    full_read(ctx, [master(ctx), stub(ctx, "occ-1")])
    assert [%{id: ^row_id, uid: "ical-date-1", summary: "Stand-up"}] = rows(ctx)
  end

  describe "a date already cached twice, under its id and its UID" do
    setup ctx do
      left = cache(ctx, "occ-1", %{summary: "Stand-up", ical_sequence: 3})
      own = cache(ctx, "ical-date-1", %{summary: "Moved", ical_sequence: 1})
      %{left: left, own: own}
    end

    for read <- [:delta, :full] do
      test "is cached once after a #{read} read lists it", ctx do
        listed = [master(ctx), exception(ctx, "occ-1")]
        if unquote(read) == :full, do: full_read(ctx, listed), else: sync(ctx, listed)

        own_id = ctx.own.id
        assert [%{id: ^own_id, uid: "ical-date-1", summary: "Moved"} = row] = rows(ctx)
        # An invitation numbered below one its guests have would be ignored.
        assert row.ical_sequence == 3
      end
    end

    test "tells its guests nothing by itself", ctx do
      for row <- [ctx.left, ctx.own], do: told(row, row.summary)

      sync(ctx, [ctx |> exception("occ-1") |> invite()])

      assert [_one] = rows(ctx)
      assert all_enqueued(queue: :emails) == []
    end

    for {edited, waiting} <- [
          {"the one that goes", [:left]},
          {"the one that stays", [:own]},
          {"each", [:left, :own]}
        ] do
      test "tells its guests once of an update waiting for #{edited}", ctx do
        for name <- unquote(waiting), do: tell_guest(ctx, ctx[name])

        sync(ctx, [ctx |> exception("occ-1") |> invite()])

        own_id = ctx.own.id
        assert [%{args: %{"event_id" => ^own_id}}] = all_enqueued(queue: :emails)

        Oban.drain_queue(queue: :emails, with_scheduled: true)
        assert [{@guest, "Moved"}] = deliver_updates()
      end
    end

    test "keeps what its guests were told last", ctx do
      told(ctx.left, "Told last")
      told(ctx.own, "Told first")

      sync(ctx, [ctx |> exception("occ-1") |> invite()])

      assert [%{ical_sequence: 3, last_notified_state: %{"title" => "Told last"}}] = rows(ctx)
    end

    test "keeps the colour chosen for either, the shown one's first", ctx do
      choose_colour(ctx, "occ-1", "sage")
      sync(ctx, [exception(ctx, "occ-1")])
      assert [%{provider_uid: "ical-date-1", colour: "sage"}] = Repo.all(ColourOverride)

      cache(ctx, "occ-1", %{})
      choose_colour(ctx, "occ-1", "grape")
      sync(ctx, [exception(ctx, "occ-1")])
      assert [%{provider_uid: "ical-date-1", colour: "sage"}] = Repo.all(ColourOverride)
      assert [_one] = rows(ctx)
    end

    test "is cached once when a full read lists it as unchanged", ctx do
      full_read(ctx, [master(ctx), stub(ctx, "occ-1")])

      assert [%{uid: "ical-date-1", summary: "Stand-up"}] = rows(ctx)
    end
  end

  # Outlook hands on uids longer than 255 characters, whatever is kept by them.
  describe "an occurrence whose UID is 300 characters long" do
    setup ctx do
      sync(ctx, [master(ctx), stub(ctx, "occ-1")])
      %{uid: String.duplicate("0", 300)}
    end

    test "keeps the colour chosen for it", ctx do
      choose_colour(ctx, "occ-1", "sage")

      sync(ctx, [%{exception(ctx, "occ-1") | "iCalUId" => ctx.uid}])

      assert [%{summary: "Moved"}] = rows(ctx)
      assert [%{provider_uid: uid, colour: "sage"}] = Repo.all(ColourOverride)
      assert uid == ctx.uid
    end

    test "keeps the free choice made for it", ctx do
      %{user_id: user_id, id: id} = ctx.integration
      :ok = Bookability.set(user_id, id, "occ-1", false)

      sync(ctx, [%{exception(ctx, "occ-1") | "iCalUId" => ctx.uid}])

      assert [%{summary: "Moved"}] = rows(ctx)
      assert Bookability.for_user(user_id) == %{{id, ctx.uid} => false}
    end

    test "keeps the update that could not be delivered to its guest", ctx do
      now = DateTime.utc_now(:second)
      {:ok, _kept} = UndeliveredUpdateQueries.upsert(ctx.integration.id, "occ-1", @guest, now)

      sync(ctx, [%{exception(ctx, "occ-1") | "iCalUId" => ctx.uid}])

      assert [%{summary: "Moved"}] = rows(ctx)
      assert UndeliveredUpdateQueries.event_uids(ctx.integration.id) == [ctx.uid]
    end
  end

  # --- The account -----------------------------------------------------------

  # A sync that reads `events` as the changes since the last one.
  defp sync(ctx, events) do
    graph(%{{:link, "default"} => page(events, "default")})
    assert :ok = ctx.integration |> reload() |> SyncCycle.run()
  end

  # The weekly sync, which reads the whole calendar and removes what is gone.
  defp full_read(ctx, events) do
    graph(%{{:start, "own-default"} => page(events, "default")})

    assert :ok =
             ctx.integration
             |> reload()
             |> Changeset.change(
               last_full_sync_at: DateTime.add(DateTime.utc_now(:second), -8, :day)
             )
             |> Repo.update!()
             |> reload()
             |> SyncCycle.run()
  end

  defp notified(ctx, raw_events) do
    integration = reload(ctx.integration)

    {:ok, events} =
      EventNormaliser.normalise_events(raw_events, %{
        calendar_integration_id: integration.id,
        provider_calendar_id: "own-default",
        synced_at: DateTime.utc_now(:microsecond)
      })

    assert {:ok, _written} = FeedHoldings.write(integration, :notification, events)
  end

  defp master(ctx) do
    ctx
    |> listed("master-1", "Stand-up", 0)
    |> Map.merge(%{
      "type" => "seriesMaster",
      "recurrence" => %{
        "pattern" => %{"type" => "daily", "interval" => 1},
        "range" => %{
          "type" => "numbered",
          "numberOfOccurrences" => 1,
          "startDate" => ctx.start |> DateTime.to_date() |> Date.to_iso8601()
        }
      }
    })
  end

  # An unchanged occurrence, as Graph's delta lists it.
  defp stub(ctx, id) do
    ctx
    |> listed(id, "Stand-up", 0)
    |> Map.take(["id", "start", "end"])
    |> Map.merge(%{"type" => "occurrence", "seriesMasterId" => "master-1"})
  end

  defp exception(ctx, id) do
    ctx
    |> listed(id, "Moved", 30)
    |> Map.merge(%{
      "type" => "exception",
      "iCalUId" => "ical-date-1",
      "seriesMasterId" => "master-1",
      "originalStart" => DateTime.to_iso8601(ctx.start)
    })
  end

  defp listed(ctx, id, subject, minutes_later) do
    from = DateTime.add(ctx.start, minutes_later, :minute)
    to = DateTime.add(from, 1, :hour)
    event(id, subject, DateTime.to_iso8601(from), DateTime.to_iso8601(to))
  end

  defp removed(id), do: %{"id" => id, "@removed" => %{"reason" => "deleted"}}

  defp cache(ctx, uid, attrs) do
    insert(
      :provider_calendar_event,
      Map.merge(
        %{
          calendar_integration: ctx.integration,
          provider: "outlook",
          provider_calendar_id: "own-default",
          provider_event_id: "occ-1",
          recurring_event_id: "master-1",
          uid: uid,
          start_at: ctx.start,
          end_at: DateTime.add(ctx.start, 1, :hour)
        },
        attrs
      )
    )
  end

  # The grid's edit of `row`, whose guest its organiser then has told of it.
  defp tell_guest(ctx, row) do
    row = Repo.update!(Changeset.change(row, attendees: [%{"email" => @guest}]))
    edited = Repo.update!(Changeset.change(row, summary: "Moved"))
    before = %{row | summary: "Before"}

    assert {:ok, :sent} =
             Changes.tell_guests(
               ctx.integration.user_id,
               [reload(ctx.integration)],
               before,
               edited,
               nil
             )
  end

  # `row` as an email to its guest that called it `title` leaves it.
  defp told(row, title) do
    row
    |> Changeset.change(
      attendees: [%{"email" => @guest}],
      last_notified_state: LastNotifiedState.serialise(%{title: title}, [%{email: @guest}])
    )
    |> Repo.update!()
  end

  defp invite(raw),
    do: Map.put(raw, "attendees", [%{"emailAddress" => %{"address" => @guest}}])

  # Runs the queued update emails: who each went to, and the title it gave.
  defp deliver_updates do
    test_pid = self()

    stub(Tymeslot.EmailServiceMock, :send_event_update_notification, fn email, details ->
      send(test_pid, {:told, email, details.event_title})
      {:ok, "sent"}
    end)

    Oban.drain_queue(queue: :emails, with_scheduled: true)
    received_updates()
  end

  defp received_updates do
    receive do
      {:told, email, title} -> [{email, title} | received_updates()]
    after
      0 -> []
    end
  end

  defp choose_colour(ctx, uid, colour) do
    {:ok, _set} =
      ColourOverrideQueries.set_external(
        ctx.integration.user_id,
        ctx.integration.id,
        uid,
        colour
      )
  end

  defp owner(ctx), do: Repo.preload(ctx.integration, :user).user

  defp rows(ctx),
    do: Repo.all_by(ProviderCalendarEventSchema, calendar_integration_id: ctx.integration.id)
end
