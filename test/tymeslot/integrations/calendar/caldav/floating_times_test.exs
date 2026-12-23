defmodule Tymeslot.Integrations.Calendar.CalDAV.FloatingTimesTest do
  @moduledoc """
  Events on a CalDAV calendar whose times name no zone, through the sync and
  back through an edit from the grid: read on the host's clock, written on it,
  and followed when the host changes their timezone, without a booking linked
  to one being taken for moved.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :meetings
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.Integrations.Calendar.ICalBuilder.LineFolder
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Profiles
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  @path "/calendars/host/personal/"
  @unselected "/calendars/host/other/"
  @href @path <> "shift.ics"
  @uid "shift@example.com"
  @berlin "Europe/Berlin"

  setup do
    with_scoped_config(:tymeslot, :calendar_module, Operations)
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})

    user = insert(:user)
    profile = insert(:profile, user: user, timezone: @berlin)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        base_url: "https://dav.example.com",
        caldav_sync_tier: 2,
        caldav_sync_tokens: %{},
        calendar_paths: [@path],
        calendar_list: [
          %{id: @path, path: @path, selected: true},
          %{id: @unselected, path: @unselected, selected: false}
        ]
      )

    %{
      user: user,
      profile: profile,
      integration: integration,
      date: Date.add(Date.utc_today(), 30)
    }
  end

  describe "a booking linked to an event that names no zone" do
    # A row cached while such a time was read as UTC, and the booking in step
    # with it, its end included.
    test "is neither flagged nor its guests told when the event is first read on the host's clock",
         %{integration: integration, date: date} do
      cache_as_read_in_utc(integration, date)
      meeting = booking(integration, at(date, ~T[13:00:00], "Etc/UTC"))
      serve([shift(date, "130000")])

      assert :ok = sync(integration)

      assert %{timezone: @berlin} = row = row(integration)
      assert_same_time(row.start_at, at(date, ~T[13:00:00], @berlin))
      assert_same_time(row.end_at, at(date, ~T[13:30:00], @berlin))
      assert_untouched(meeting)

      serve([shift(date, "130000")], ctag: "ctag-2")
      assert :ok = sync(integration)
      assert_untouched(meeting)
    end

    test "is still flagged once the host moves the event", %{
      integration: integration,
      date: date
    } do
      cache_as_read_in_utc(integration, date)
      meeting = booking(integration, at(date, ~T[13:00:00], "Etc/UTC"))
      serve([shift(date, "130000")])
      assert :ok = sync(integration)

      serve([shift(date, "150000")], ctag: "ctag-2")
      assert :ok = sync(integration)

      assert Repo.reload!(meeting).calendar_sync_status == :externally_modified
    end

    test "is in step with an event found in a calendar that is not synced", %{
      integration: integration,
      date: date
    } do
      meeting = booking(integration, at(date, ~T[13:00:00], @berlin))
      serve([shift(date, "130000"), other(date)])
      assert :ok = sync(integration)

      {_href, document} = shift(date, "130000")

      serve([other(date)],
        ctag: "ctag-2",
        elsewhere: %{@unselected => [{@unselected <> "shift.ics", document}]}
      )

      assert :ok = sync(integration)

      assert Repo.reload!(meeting).calendar_path == @unselected
      assert_untouched(meeting)
    end
  end

  describe "a host who changes their timezone" do
    setup %{integration: integration, date: date} do
      serve([shift(date, "130000")])
      assert :ok = sync(integration)
      assert_received :listed
      :ok
    end

    test "has the event at the same hour of the new clock, though the calendar did not change", %{
      integration: integration,
      profile: profile,
      date: date
    } do
      meeting = booking(integration, at(date, ~T[13:00:00], @berlin))
      {:ok, _profile} = Profiles.update_timezone(profile, "America/New_York")

      assert :ok = sync(integration)

      assert %{timezone: "America/New_York"} = row = row(integration)
      assert_same_time(row.start_at, at(date, ~T[13:00:00], "America/New_York"))
      assert_untouched(meeting)
    end

    test "has each calendar read in full once, and only then", %{
      integration: integration,
      profile: profile
    } do
      assert :ok = sync(integration)
      refute_received :listed

      {:ok, _profile} = Profiles.update_timezone(profile, "America/New_York")
      assert :ok = sync(integration)
      assert_received :listed

      assert :ok = sync(integration)
      refute_received :listed
    end
  end

  test "a day off written from midnight to midnight stays an all-day event", %{
    integration: integration,
    date: date
  } do
    serve([
      {@href,
       document("""
       DTSTART:#{on(date)}T000000
       DTEND:#{on(Date.add(date, 1))}T000000
       """)}
    ])

    assert :ok = sync(integration)

    next_day = Date.add(date, 1)
    assert %{all_day: true, start_date: ^date, end_date: ^next_day} = row(integration)
  end

  test "a day off ending on the day it starts is cached with the day after as its end", %{
    integration: integration,
    date: date
  } do
    serve([
      {@href,
       document("""
       DTSTART;VALUE=DATE:#{on(date)}
       DTEND;VALUE=DATE:#{on(date)}
       """)}
    ])

    assert :ok = sync(integration)

    next_day = Date.add(date, 1)
    assert %{all_day: true, start_date: ^date, end_date: ^next_day} = row(integration)
  end

  describe "a series edited from the grid" do
    # Weekly at 13:00 from a summer Monday, so that every week read here is on
    # the other side of a change of the clocks, with one week moved to 15:00.
    setup %{integration: integration} do
      first = first_monday()
      weeks = for n <- 0..3, do: Date.add(first, 7 * n)
      [_first, moved | _rest] = weeks

      serve([{@href, series(moved)}])
      assert :ok = sync(integration)

      assert starts(integration, weeks) ==
               Enum.zip(weeks, [~T[13:00:00], ~T[15:00:00], ~T[13:00:00], ~T[13:00:00]])

      %{weeks: weeks}
    end

    test "has the edited occurrence alone at its new hour", ctx do
      [first, moved, third, fourth] = ctx.weeks

      assert [{@href, document}] = move(ctx, third, ~T[13:00:00], ~T[14:00:00], :this_only)
      assert "RECURRENCE-ID:#{on(third)}T130000" in LineFolder.unfold_lines(document)
      assert "DTSTART:#{on(third)}T140000" in LineFolder.unfold_lines(document)

      assert starts(ctx.integration, ctx.weeks) == [
               {first, ~T[13:00:00]},
               {moved, ~T[15:00:00]},
               {third, ~T[14:00:00]},
               {fourth, ~T[13:00:00]}
             ]
    end

    test "has an occurrence edited before at its next hour", ctx do
      [_first, moved, _third, _fourth] = ctx.weeks

      assert [{@href, document}] = move(ctx, moved, ~T[15:00:00], ~T[16:00:00], :this_only)
      assert "RECURRENCE-ID:#{on(moved)}T130000" in LineFolder.unfold_lines(document)

      assert Enum.map(starts(ctx.integration, ctx.weeks), &elem(&1, 1)) ==
               [~T[13:00:00], ~T[16:00:00], ~T[13:00:00], ~T[13:00:00]]
    end

    test "has every occurrence from the edited one on at its new hour", ctx do
      [_first, _moved, third, _fourth] = ctx.weeks

      assert [_head, _tail] = move(ctx, third, ~T[13:00:00], ~T[14:00:00], :following)

      assert Enum.map(starts(ctx.integration, ctx.weeks), &elem(&1, 1)) ==
               [~T[13:00:00], ~T[15:00:00], ~T[14:00:00], ~T[14:00:00]]
    end

    test "has every occurrence as many hours later", ctx do
      [_first, _moved, third, _fourth] = ctx.weeks

      assert [{@href, _document}] = move(ctx, third, ~T[13:00:00], ~T[14:00:00], :all)

      assert Enum.map(starts(ctx.integration, ctx.weeks), &elem(&1, 1)) ==
               [~T[14:00:00], ~T[16:00:00], ~T[14:00:00], ~T[14:00:00]]
    end
  end

  # --- The calendar ---

  # Every request is answered from `resources`; a document written is told to
  # the test. The listing is told as `:listed`.
  defp serve(resources, opts \\ []) do
    test_pid = self()

    account = %{
      calendars: [@path, @unselected],
      resources: Map.merge(%{@path => resources}, Keyword.get(opts, :elsewhere, %{})),
      tokens: %{@path => Keyword.get(opts, :ctag, "ctag-1")}
    }

    ReqTest.stub(:tymeslot_http, fn conn ->
      case conn.method do
        "PUT" ->
          {:ok, body, conn} = Conn.read_body(conn)
          send(test_pid, {:put, conn.request_path, body})
          conn |> Conn.put_resp_header("etag", "\"etag-2\"") |> Conn.send_resp(201, "")

        "REPORT" ->
          send(test_pid, :listed)
          CalDAVAccountStub.serve(conn, account)

        _discovery ->
          CalDAVAccountStub.serve(conn, account)
      end
    end)
  end

  defp shift(date, time) do
    {@href,
     document("""
     DTSTART:#{on(date)}T#{time}
     DURATION:PT30M
     """)}
  end

  defp other(date) do
    {_href, ical} = shift(date, "090000")
    {@path <> "other.ics", String.replace(ical, @uid, "other@example.com")}
  end

  defp document(timing) do
    """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VEVENT
    UID:#{@uid}
    #{String.trim(timing)}
    SUMMARY:Shift
    END:VEVENT
    END:VCALENDAR
    """
  end

  defp series(moved) do
    """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VEVENT
    UID:#{@uid}
    DTSTART:#{on(summer_monday())}T130000
    DTEND:#{on(summer_monday())}T133000
    RRULE:FREQ=WEEKLY
    SUMMARY:Shift
    END:VEVENT
    BEGIN:VEVENT
    UID:#{@uid}
    RECURRENCE-ID:#{on(moved)}T130000
    DTSTART:#{on(moved)}T150000
    DTEND:#{on(moved)}T153000
    SUMMARY:Shift
    END:VEVENT
    END:VCALENDAR
    """
  end

  defp first_monday do
    Date.utc_today() |> Date.add(7) |> Date.beginning_of_week()
  end

  # The last Monday before the change of the clocks the weeks read are after.
  defp summer_monday do
    first = first_monday()
    offset = &(&1 |> at(~T[13:00:00], @berlin) |> Map.fetch!(:std_offset))

    first
    |> Stream.iterate(&Date.add(&1, -7))
    |> Enum.find(&(offset.(&1) != offset.(first)))
  end

  # --- The host's side ---

  defp cache_as_read_in_utc(integration, date) do
    start_at = at(date, ~T[13:00:00.000000], "Etc/UTC")

    insert(:provider_calendar_event,
      calendar_integration: integration,
      uid: @uid,
      provider: "caldav",
      provider_calendar_id: @path,
      provider_event_id: @href,
      start_at: start_at,
      end_at: DateTime.add(start_at, 30, :minute),
      timezone: "Etc/UTC",
      provider_metadata: %{"floating" => true}
    )
  end

  defp booking(integration, start_time) do
    start_time = DateTime.shift_zone!(start_time, "Etc/UTC")
    end_time = DateTime.add(start_time, 30, :minute)

    insert(:meeting,
      calendar_integration_id: integration.id,
      organizer_user_id: integration.user_id,
      calendar_uid: @uid,
      provider_event_id: nil,
      calendar_path: @path,
      status: :confirmed,
      start_time: start_time,
      end_time: end_time,
      duration: 30,
      seen_calendar_end_time: end_time
    )
  end

  defp sync(integration),
    do: perform_job(SyncCalDavCalendarWorker, %{"calendar_integration_id" => integration.id})

  # Moves the occurrence of `date` from `from` to `to` in the grid, then syncs
  # what was written.
  defp move(ctx, date, from, to, scope) do
    start_at = at(date, to, @berlin)

    assert {:ok, _updated} =
             Changes.update_event(
               ctx.user.id,
               occurrence(ctx.integration, date, from),
               %{
                 start_at: DateTime.shift_zone!(start_at, "Etc/UTC"),
                 end_at: start_at |> DateTime.add(30, :minute) |> DateTime.shift_zone!("Etc/UTC")
               },
               recurrence_scope: scope
             )

    written = written()
    serve(Enum.map(written, fn {href, document} -> {href, document} end), ctag: "ctag-2")
    assert :ok = sync(ctx.integration)
    Enum.sort_by(written, fn {href, _document} -> href != @href end)
  end

  # The last document written to each resource.
  defp written(acc \\ %{}) do
    receive do
      {:put, href, document} -> written(Map.put(acc, href, document))
    after
      0 -> Map.to_list(acc)
    end
  end

  # When the series takes place on each of `dates`, on the host's clock.
  defp starts(integration, dates) do
    integration
    |> rows()
    |> Enum.map(&DateTime.shift_zone!(&1.start_at, @berlin))
    |> Enum.map(&{DateTime.to_date(&1), &1 |> DateTime.to_time() |> Time.truncate(:second)})
    |> Enum.filter(fn {date, _time} -> date in dates end)
  end

  defp occurrence(integration, date, time) do
    start_at = at(date, time, @berlin)

    assert [row] =
             Enum.filter(rows(integration), &(DateTime.compare(&1.start_at, start_at) == :eq))

    row
  end

  defp row(integration) do
    assert [row] = rows(integration)
    row
  end

  defp rows(integration) do
    Repo.all(
      from e in ProviderCalendarEventSchema,
        where: e.calendar_integration_id == ^integration.id,
        order_by: e.start_at
    )
  end

  defp assert_untouched(meeting) do
    assert %{status: :confirmed, calendar_sync_status: nil} = now = Repo.reload!(meeting)
    assert {now.start_time, now.end_time} == {meeting.start_time, meeting.end_time}
    refute_enqueued(worker: EmailWorker)
    refute_received {:email, _email}
  end

  defp assert_same_time(one, other), do: assert(DateTime.compare(one, other) == :eq)

  defp at(date, time, zone), do: DateTime.new!(date, time, zone)
  defp on(date), do: Date.to_iso8601(date, :basic)
end
