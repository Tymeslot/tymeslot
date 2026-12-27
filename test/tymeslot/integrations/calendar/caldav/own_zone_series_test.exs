defmodule Tymeslot.Integrations.Calendar.CalDAV.OwnZoneSeriesTest do
  @moduledoc """
  A series on a CalDAV calendar in a time zone only the calendar knows, read
  over a cache that counted it in UTC: its dates move to their own hour, and
  each keeps what the host and the guests have on it.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :meetings
  @moduletag :integration

  import Tymeslot.CalDAVSyncTestFixtures, only: [insert_confirmed_events: 3]
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.CalendarGrid.EventVideoRoomQueries
  alias Tymeslot.CalendarGrid.EventVideoRooms
  alias Tymeslot.CalendarGrid.EventVideoRoomSchema
  alias Tymeslot.Integrations.Calendar.CalDAV.EventProcessor
  alias Tymeslot.Integrations.Calendar.ColourOverride
  alias Tymeslot.Integrations.Calendar.ColourOverrideQueries
  alias Tymeslot.Integrations.Calendar.ICalNormaliser
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.UndeliveredUpdateSchema
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntrySchema
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Test.ICalSeriesFixtures
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Utils.DateTimeUtils.ICal
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  @path "/calendars/host/personal/"
  @href @path <> "series.ics"
  @uid "series@example.com"
  @berlin "Europe/Berlin"
  @tzid "TZID=Customized Time Zone"

  setup do
    with_scoped_config(:tymeslot, :calendar_module, Operations)
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})

    user = insert(:user)
    insert(:profile, user: user, timezone: @berlin)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        base_url: "https://dav.example.com",
        caldav_sync_tier: 2,
        caldav_sync_tokens: %{},
        calendar_paths: [@path],
        calendar_list: [%{id: @path, path: @path, selected: true}]
      )

    # Mondays after the change of the clocks that the series' first is before.
    monday = Date.utc_today() |> Date.add(7) |> Date.beginning_of_week()
    first = before_the_change(monday)

    %{user: user, integration: integration, monday: monday, first: first}
  end

  test "each date moves to its hour in its own row, and no booking is touched", ctx do
    document = document([weekly(ctx.first, "100000")])
    cache_as_counted_in_utc(ctx.integration, document)
    before = row_on(ctx.integration, ctx.monday)
    refute at_hour?(before, ctx.monday, ~T[10:00:00])
    colour(ctx, before.uid, "sage")
    meeting = booking(ctx.integration, ctx.monday)

    assert :ok = sync(ctx.integration, document)

    now = Repo.reload!(before)
    assert now.uid == before.uid
    assert at_hour?(now, ctx.monday, ~T[10:00:00])
    assert colours(ctx) == %{before.uid => "sage"}
    assert_untouched(meeting)
  end

  describe "a changed date" do
    setup ctx do
      document = document([weekly(ctx.first, "100000"), changed(ctx.monday)])
      cache_as_counted_in_utc(ctx.integration, document)

      rows = rows_on(ctx.integration, ctx.monday)
      assert [original, changed] = Enum.sort_by(rows, & &1.summary, :desc)
      assert changed.summary == "Changed"

      Map.merge(ctx, %{document: document, original: original, changed: changed})
    end

    test "takes the place of its original date, with all that is kept on it", ctx do
      %{integration: integration, original: original, changed: changed} = ctx
      colour(ctx, changed.uid, "sage")
      colour(ctx, original.uid, "grape")
      room = kept_elsewhere(ctx, changed.uid)
      changed |> Changeset.change(video_link: room.join_link) |> Repo.update!()
      meeting = booking(integration, ctx.monday)

      assert :ok = sync(integration, ctx.document)

      assert [row] = rows_on(integration, ctx.monday)
      assert {row.id, row.uid, row.summary} == {changed.id, original.uid, "Changed"}
      assert at_hour?(row, ctx.monday, ~T[15:00:00])

      assert colours(ctx) == %{row.uid => "sage"}
      assert [%{event_uid: uid}] = Repo.all(UndeliveredUpdateSchema)
      assert [%{filed_uid: ^uid, entry_uid: held}] = Repo.all(SeriesEntrySchema)
      assert {uid, held} == {row.uid, changed.uid}
      assert row.video_link == room.join_link
      assert EventVideoRooms.hand_to_link_holder(room) == :handed
      assert [%{provider_event_id: @href}] = Repo.all(EventVideoRoomSchema)
      assert_untouched(meeting)
    end

    test "keeps a colour given to its original date when it has none of its own", ctx do
      colour(ctx, ctx.original.uid, "grape")
      assert :ok = sync(ctx.integration, ctx.document)
      assert colours(ctx) == %{ctx.original.uid => "grape"}
    end

    test "is left as it is by the next sync", ctx do
      colour(ctx, ctx.changed.uid, "sage")
      assert :ok = sync(ctx.integration, ctx.document)
      rows = uids(ctx.integration)

      assert :ok = sync(ctx.integration, ctx.document, "ctag-3")
      assert uids(ctx.integration) == rows
      assert colours(ctx) == %{ctx.original.uid => "sage"}
    end
  end

  # Every date of such a series was on Monday in UTC, most of a day late, and is
  # now filed under another uid.
  test "a series whose every date is filed anew is not taken for deleted", ctx do
    document = document([weekly(ctx.first, "003000", ";BYDAY=MO")])
    cache_as_counted_in_utc(ctx.integration, document)
    in_week = &Enum.filter(rows(&1), fn row -> same_week?(row, ctx.monday) end)
    assert [before] = in_week.(ctx.integration)
    assert DateTime.to_date(before.start_at) == ctx.monday
    colour(ctx, before.uid, "sage")
    meeting = booking(ctx.integration, ctx.monday)

    assert :ok = sync(ctx.integration, document)

    now = Repo.reload!(before)
    refute now.uid == before.uid
    assert at_hour?(now, ctx.monday, ~T[00:30:00])
    assert [_now] = in_week.(ctx.integration)
    assert colours(ctx) == %{now.uid => "sage"}
    assert_untouched(meeting)
  end

  test "a date the series lists keeps its colour", ctx do
    listed = "RDATE;#{@tzid}:#{on(ctx.monday)}T140000"
    document = document([weekly(ctx.first, "100000", ";COUNT=1", [listed])])
    cache_as_counted_in_utc(ctx.integration, document)
    before = row_on(ctx.integration, ctx.monday)
    colour(ctx, before.uid, "sage")

    assert :ok = sync(ctx.integration, document)

    now = Repo.reload!(before)
    assert at_hour?(now, ctx.monday, ~T[14:00:00])
    refute now.uid == before.uid
    assert colours(ctx) == %{now.uid => "sage"}
  end

  describe "in a zone whose first part is one of the past" do
    test "a series from a summer keeps its rows, with all that is kept on them", ctx do
      document = with_past_part(document([weekly(summer_monday(), "100000")]))
      cache_as_counted_in_utc(ctx.integration, document, fn _wall -> 3600 end)
      before = row_on(ctx.integration, ctx.monday)
      assert before.uid =~ ~r/T090000$/
      cached = ctx.integration |> rows() |> length()

      colour(ctx, before.uid, "sage")
      room = kept_elsewhere(ctx, before.uid)
      before |> Changeset.change(video_link: room.join_link) |> Repo.update!()
      meeting = booking(ctx.integration, ctx.monday)

      assert :ok = sync(ctx.integration, document)

      now = Repo.reload!(before)
      assert now.uid =~ ~r/T080000$/
      assert at_hour?(now, ctx.monday, ~T[10:00:00])
      assert now.video_link == room.join_link
      assert colours(ctx) == %{now.uid => "sage"}
      assert [%{event_uid: uid}] = Repo.all(UndeliveredUpdateSchema)
      assert [%{filed_uid: ^uid}] = Repo.all(SeriesEntrySchema)
      assert uid == now.uid
      assert_in_delta ctx.integration |> rows() |> length(), cached, 1
      assert_untouched(meeting)
    end

    test "every date of a long daily series keeps its row", ctx do
      document =
        [weekly(summer_monday(), "100000")]
        |> document()
        |> with_past_part()
        |> String.replace("FREQ=WEEKLY", "FREQ=DAILY")

      cache_as_counted_in_utc(ctx.integration, document, fn _wall -> 3600 end)
      before = Map.new(rows(ctx.integration), &{&1.uid, &1.id})
      assert map_size(before) > 500

      assert :ok = sync(ctx.integration, document)

      now = Map.new(rows(ctx.integration), &{&1.uid, &1.id})
      kept = for {uid, id} <- before, do: {String.replace(uid, "T090000", "T080000"), id}
      assert length(kept -- Map.to_list(now)) <= 1
    end

    # An hour late, or early: the former uid of each date is the present one of
    # the date before it, or after it.
    for {offset, seconds} <- [{"+0100", 3600}, {"+0300", 10_800}] do
      test "of #{offset}, dates an hour apart do not take each other's rows", ctx do
        {_winter, summer} = ICalSeriesFixtures.winter_and_summer_mondays()
        listed = &with_past_part(listing(Date.add(summer, -52 * 7), summer, &1), unquote(offset))

        cache_as_counted_in_utc(ctx.integration, listed.(13..15), fn _wall -> unquote(seconds) end)

        assert_kept_apart(ctx, summer, listed.(13..15))
      end
    end
  end

  describe "dates an hour apart that a series lists" do
    test "do not take each other's rows", ctx do
      document = listing(ctx.first, ctx.monday, 13..15)
      cache_as_counted_in_utc(ctx.integration, document)

      assert_kept_apart(ctx, ctx.monday, document)
    end

    test "take nothing of one that is gone", ctx do
      {_winter, summer} = ICalSeriesFixtures.winter_and_summer_mondays()
      first = Date.add(summer, -52 * 7)
      cache_as_counted_in_utc(ctx.integration, listing(first, summer, [14, 16]))
      [gone, _kept] = ctx.integration |> rows_on(summer) |> Enum.sort_by(& &1.start_at, DateTime)
      colour(ctx, gone.uid, "sage")

      assert :ok = sync(ctx.integration, listing(first, summer, [13, 16]))

      assert [added, _kept] =
               ctx.integration |> rows_on(summer) |> Enum.sort_by(& &1.start_at, DateTime)

      assert at_hour?(added, summer, ~T[13:00:00])
      refute added.id == gone.id
      refute is_map_key(colours(ctx), added.uid)
    end
  end

  # A series of its first date, and of `date` at each of `hours`.
  defp listing(first, date, hours) do
    listed = Enum.map_join(hours, ",", &"#{on(date)}T#{&1}0000")
    document([weekly(first, "100000", ";COUNT=1", ["RDATE;#{@tzid}:#{listed}"])])
  end

  defp assert_kept_apart(ctx, date, document) do
    before = ctx.integration |> rows_on(date) |> Enum.sort_by(& &1.start_at, DateTime)
    assert length(before) == 3
    colours = ["sage", "grape", "tomato"]
    Enum.zip_with(before, colours, &colour(ctx, &1.uid, &2))

    assert :ok = sync(ctx.integration, document)

    now = Enum.map(before, &Repo.reload!/1)
    uids = Enum.map(now, & &1.uid)

    for {row, hour} <- Enum.zip(now, 13..15),
        do: assert(at_hour?(row, date, Time.new!(hour, 0, 0)))

    refute uids == Enum.map(before, & &1.uid)
    assert colours(ctx) == uids |> Enum.zip(colours) |> Map.new()
  end

  # A row that is to be handed over under a new uid is no deletion.
  test "a refused bulk deletion is logged without the dates that only move", ctx do
    document = listing(ctx.first, ctx.monday, 13..15)
    cache_as_counted_in_utc(ctx.integration, document)
    insert_confirmed_events(ctx.integration, @path, for(n <- 1..30, do: "gone-#{n}"))
    LogCapture.attach(scope: :test)

    assert {:discard, _reason} = sync(ctx.integration, document)

    assert [%{missing_count: 30}] =
             for(%{meta: %{missing_count: _count} = meta} <- LogCapture.drain(), do: meta)
  end

  # The last is past the days a calendar is cached for.
  test "a colour given to an event goes to every date it then lists", ctx do
    far =
      ctx.monday |> Date.add(400) |> Stream.iterate(&Date.add(&1, 7)) |> other_side(ctx.monday)

    event = &document([weekly(ctx.monday, "100000", "", &1) -- ["RRULE:FREQ=WEEKLY"]])
    assert :ok = sync(ctx.integration, event.([]))
    colour(ctx, @uid, "sage")

    listed = "RDATE;#{@tzid}:#{on(far)}T140000,#{on(Date.add(ctx.monday, 1))}T140000"
    assert :ok = sync(ctx.integration, event.([listed]), "ctag-3")

    cached = ctx.integration |> rows() |> Enum.map(& &1.uid)
    assert length(cached) == 2
    offset = DateTime.new!(ctx.monday, ~T[10:00:00], @berlin)
    wall = NaiveDateTime.new!(far, ~T[14:00:00])

    key =
      wall
      |> NaiveDateTime.add(-offset.utc_offset - offset.std_offset)
      |> NaiveDateTime.to_iso8601(:basic)

    assert ctx |> colours() |> Map.keys() |> Enum.sort() ==
             Enum.sort(["#{@uid}_#{key}" | cached])
  end

  test "a date deleted or moved on the dashboard is refused, and nothing is written", ctx do
    assert :ok = sync(ctx.integration, document([weekly(ctx.first, "100000")]))
    row = row_on(ctx.integration, ctx.monday)

    assert {:error, _refused} = Changes.delete_event(ctx.user.id, row)

    assert {:error, _refused} =
             Changes.update_event(
               ctx.user.id,
               row,
               %{
                 start_at: DateTime.add(row.start_at, 1, :hour),
                 end_at: DateTime.add(row.end_at, 1, :hour)
               },
               recurrence_scope: :this_only
             )

    refute_received {:written, _method}
    assert at_hour?(Repo.reload!(row), ctx.monday, ~T[10:00:00])
  end

  # --- The calendar ---

  defp sync(integration, document, ctag \\ "ctag-2") do
    test_pid = self()

    account = %{
      calendars: [@path],
      resources: %{@path => [{@href, document}]},
      tokens: %{@path => ctag}
    }

    ReqTest.stub(:tymeslot_http, fn conn ->
      if conn.method in ["PUT", "DELETE"] do
        send(test_pid, {:written, conn.method})
        Conn.send_resp(conn, 201, "")
      else
        CalDAVAccountStub.serve(conn, account)
      end
    end)

    perform_job(SyncCalDavCalendarWorker, %{"calendar_integration_id" => integration.id})
  end

  # The rows of the document as they were cached while a series in such a zone was
  # counted in UTC from its start: those of the document written in UTC, but for
  # the `RECURRENCE-ID`, whose hour was taken as it stands. `offset` gives the
  # offset a time was read by, in seconds.
  defp cache_as_counted_in_utc(integration, document, offset \\ &berlin_offset/1) do
    {:ok, raws} =
      document
      |> String.replace("RECURRENCE-ID;#{@tzid}:", "RECURRENCE-ID:")
      |> then(
        &Regex.replace(~r/;#{@tzid}:([\dT,]+)/, &1, fn _all, times ->
          ":" <>
            (times |> String.split(",") |> Enum.map_join(",", fn at -> in_utc(at, offset) end))
        end)
      )
      |> EventProcessor.parse_ical_events()

    context = %{
      calendar_integration_id: integration.id,
      provider_calendar_id: @path,
      synced_at: DateTime.utc_now(:microsecond)
    }

    {:ok, events} =
      raws
      |> Enum.map(&Map.put(&1, :href, @href))
      |> ICalNormaliser.normalise_events(context, :caldav)

    assert {:ok, _count} = Sync.upsert_cache(integration, events)
  end

  defp in_utc(written, offset) do
    {:ok, wall} = ICal.parse_ical_datetime(written)
    (wall |> NaiveDateTime.add(-offset.(wall)) |> NaiveDateTime.to_iso8601(:basic)) <> "Z"
  end

  defp berlin_offset(wall) do
    at = DateTime.from_naive!(wall, @berlin)
    at.utc_offset + at.std_offset
  end

  # Berlin's rules after a `STANDARD` part of the past. Only the first part was
  # read, and one without a rule gave its offset all year.
  defp with_past_part(document, offset \\ "+0100") do
    String.replace(
      document,
      "BEGIN:DAYLIGHT",
      "BEGIN:STANDARD\r\nTZOFFSETFROM:+0200\r\nTZOFFSETTO:#{offset}\r\n" <>
        "DTSTART:19451118T030000\r\nEND:STANDARD\r\nBEGIN:DAYLIGHT"
    )
  end

  # A Monday of last summer, or of this one once it is over.
  defp summer_monday do
    {_winter, summer} = ICalSeriesFixtures.winter_and_summer_mondays()
    if Date.after?(summer, Date.utc_today()), do: Date.add(summer, -52 * 7), else: summer
  end

  defp document(events) do
    ICalSeriesFixtures.calendar(
      ICalSeriesFixtures.custom_vtimezone() <>
        Enum.map_join(events, &(Enum.join(&1, "\n") <> "\n"))
    )
  end

  defp weekly(first, time, rule \\ "", lines \\ []) do
    [
      "BEGIN:VEVENT",
      "UID:#{@uid}",
      "DTSTART;#{@tzid}:#{on(first)}T#{time}",
      "DURATION:PT1H",
      "RRULE:FREQ=WEEKLY#{rule}",
      "SUMMARY:Weekly"
    ] ++ lines ++ ["END:VEVENT"]
  end

  defp changed(date) do
    [
      "BEGIN:VEVENT",
      "UID:#{@uid}",
      "RECURRENCE-ID;#{@tzid}:#{on(date)}T100000",
      "DTSTART;#{@tzid}:#{on(date)}T150000",
      "DURATION:PT1H",
      "SUMMARY:Changed",
      "END:VEVENT"
    ]
  end

  defp before_the_change(monday),
    do: monday |> Stream.iterate(&Date.add(&1, -7)) |> other_side(monday)

  # The first of `dates` when the clocks in Berlin differ from those on `date`.
  defp other_side(dates, date) do
    offset = &(&1 |> DateTime.new!(~T[12:00:00], @berlin) |> Map.fetch!(:std_offset))

    Enum.find(dates, &(offset.(&1) != offset.(date)))
  end

  # --- What is kept on a date ---

  defp colour(ctx, uid, colour),
    do:
      {:ok, _set} =
        ColourOverrideQueries.set_external(ctx.user.id, ctx.integration.id, uid, colour)

  defp colours(ctx) do
    ColourOverride
    |> where([o], o.calendar_integration_id == ^ctx.integration.id)
    |> Repo.all()
    |> Map.new(&{&1.provider_uid, &1.colour})
  end

  defp kept_elsewhere(%{user: user, integration: integration}, uid) do
    {:ok, room} =
      EventVideoRoomQueries.insert(%{
        user_id: user.id,
        video_integration_id: insert(:video_integration, user: user).id,
        provider: "nextcloud_talk",
        calendar_integration_id: integration.id,
        event_uid: uid,
        room_id: "room",
        lobby_opens_at: DateTime.utc_now(:second)
      })

    link = "https://talk.example.com/call/room"
    room = room |> Changeset.change(join_link: link) |> Repo.update!()

    Repo.insert!(%UndeliveredUpdateSchema{
      calendar_integration_id: integration.id,
      event_uid: uid,
      email: "ada@example.com",
      failed_at: DateTime.utc_now(:second)
    })

    Repo.insert!(%SeriesEntrySchema{
      calendar_integration_id: integration.id,
      series_address: "series",
      entry_uid: uid,
      sent_sequence: 1
    })

    room
  end

  defp booking(integration, date) do
    start_time = date |> DateTime.new!(~T[10:00:00], @berlin) |> DateTime.shift_zone!("Etc/UTC")

    insert(:meeting,
      calendar_integration_id: integration.id,
      organizer_user_id: integration.user_id,
      calendar_uid: @uid,
      provider_event_id: nil,
      calendar_path: @path,
      status: :confirmed,
      start_time: start_time,
      end_time: DateTime.add(start_time, 1, :hour)
    )
  end

  defp assert_untouched(meeting) do
    now = Repo.reload!(meeting)
    assert {now.status, now.start_time} == {:confirmed, meeting.start_time}
    refute_enqueued(worker: EmailWorker)
    refute_received {:email, _email}
  end

  # --- The cache ---

  defp row_on(integration, date) do
    assert [row] = rows_on(integration, date)
    row
  end

  defp rows_on(integration, date) do
    integration
    |> rows()
    |> Enum.filter(&(&1.start_at |> DateTime.shift_zone!(@berlin) |> DateTime.to_date() == date))
  end

  defp same_week?(row, monday) do
    date = row.start_at |> DateTime.shift_zone!(@berlin) |> DateTime.to_date()
    Date.beginning_of_week(date) == monday
  end

  defp uids(integration), do: integration |> rows() |> Enum.map(&{&1.id, &1.uid})

  defp rows(integration) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^integration.id)
    |> order_by([e], e.id)
    |> Repo.all()
  end

  defp at_hour?(row, date, time),
    do: DateTime.compare(row.start_at, DateTime.new!(date, time, @berlin)) == :eq

  defp on(date), do: Date.to_iso8601(date, :basic)
end
