defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.CalendarCopiesTest do
  @moduledoc """
  One meeting held by two calendars of a CalDAV account the host shows: whose
  copy the one cached row is, and what becomes of it when a calendar loses its
  copy. New bookings are written to `path1/0`, so its copy comes first.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import Tymeslot.CalDAVMissingBookingHelpers
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.FreeBusy
  alias Tymeslot.Integrations.Calendar.BookabilityOverrideQueries
  alias Tymeslot.Integrations.Calendar.BookabilityOverrideSchema
  alias Tymeslot.Integrations.Calendar.CalDAV.Base
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Test.CalDAVAccountStub

  @meeting "planning@test"
  @third unselected()

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    :ok
  end

  describe "a meeting two calendars hold" do
    for order <- [[path1(), path2()], [path2(), path1()]] do
      test "is shown as the booking calendar's copy, read in the order #{inspect(order)}" do
        integration =
          integration(3, calendar_paths: unquote(order), default_booking_calendar_id: path1())

        serve(%{resources: %{path1() => [copy(path1())], path2() => [copy(path2())]}})

        for _run <- 1..2 do
          assert :ok = sync(integration)
          assert filed(integration) == {path1(), href(path1())}
        end
      end
    end

    test "is shown as the host's own copy before a colleague's" do
      integration = three_calendars(&if(&1.id == path2(), do: colleagues(&1), else: &1))
      serve(%{resources: %{path2() => [copy(path2())], @third => [copy(@third)]}})

      assert :ok = sync(integration)
      assert filed(integration) == {@third, href(@third)}
    end

    test "stays the booking calendar's when a delta brings a change of the other copy" do
      integration = integration(1)
      row = cached(integration, path1())
      serve(%{deltas: %{path2() => %{changed: [copy(path2())]}}})

      assert :ok = sync(integration)
      assert %{summary: "Cached " <> _uid} = Repo.reload!(row)
      assert filed(integration) == {path1(), href(path1())}
    end

    # The feed tells a row's calendar by its address, which the last to write
    # the row gave it.
    for {read_last, others} <- [{path2(), [path1(), @third]}, {@third, [path1(), path2()]}] do
      test "is published as busy when the calendar that blocks holds it too, #{read_last} read last" do
        integration =
          three_calendars(
            &if(&1.id == path2(), do: Map.put(&1, :blocks_availability, false), else: &1),
            unquote(others ++ [read_last])
          )

        insert(:profile, user: Repo.get!(UserSchema, integration.user_id))
        resources = %{path2() => [copy(path2())], @third => [copy(@third)]}
        serve(%{resources: resources})
        assert :ok = sync(integration)
        assert length(published(integration)) == 1

        # Only the calendar set to show alone has it now.
        serve(%{resources: Map.delete(resources, @third)})
        assert :ok = sync(integration)
        assert filed(integration) == {path2(), href(path2())}
        assert published(integration) == []
      end
    end
  end

  describe "a calendar that loses its copy" do
    test "leaves the meeting to the other one that holds it, with what the host chose for it" do
      integration = integration(1)
      row = cached(integration, path1())

      row
      |> Changeset.change(video_link: "https://meet.example.com/room")
      |> Repo.update!()

      {:ok, _override} =
        BookabilityOverrideQueries.upsert(integration.user_id, integration.id, @meeting, false)

      serve(%{
        resources: %{path2() => [copy(path2())]},
        deltas: %{path1() => %{deleted: [href(path1())]}}
      })

      assert :ok = sync(integration)

      assert filed(integration) == {path2(), href(path2())}

      assert %{summary: @meeting, video_link: "https://meet.example.com/room"} =
               Repo.reload!(row)

      assert [%{busy: false}] = Repo.all(BookabilityOverrideSchema)
      assert tokens(integration) == %{path1() => "new", path2() => "new"}
    end

    test "takes nothing from the calendar whose copy is shown" do
      integration = integration(1)
      cached(integration, path1())
      serve(%{deltas: %{path2() => %{deleted: [href(path2())]}}})

      assert :ok = sync(integration)
      assert filed(integration) == {path1(), href(path1())}
    end

    test "takes the meeting with it when no other calendar shown holds it" do
      integration = integration(1)
      cached(integration, path1())

      serve(%{
        resources: %{@third => [copy(@third)]},
        deltas: %{path1() => %{deleted: [href(path1())]}}
      })

      assert :ok = sync(integration)
      assert filed(integration) == nil
    end

    test "keeps it while the other does not answer, and not for ever" do
      integration = integration(1)
      cached(integration, path1())
      deltas = %{path1() => %{deleted: [href(path1())]}}
      copies = %{path2() => [copy(path2())]}

      serve(%{resources: copies, deltas: deltas, failing: %{path2() => 503}})
      assert {:snooze, wait} = sync(integration)
      assert filed(integration) == {path1(), href(path1())}
      assert tokens(integration)[path1()] == "old"

      later(wait)
      serve(%{resources: copies, deltas: deltas})
      assert :ok = sync(integration)
      assert filed(integration) == {path2(), href(path2())}

      # Lost there too, and nobody to say whether the first has it again.
      serve(%{
        deltas: %{path2() => %{deleted: [href(path2())]}},
        failing: %{path1() => 503}
      })

      assert {:snooze, wait} = sync(integration)
      later(wait)
      assert :ok = sync(integration)
      assert filed(integration) == nil
    end

    test "takes the meeting with it when the other may not be read" do
      integration = integration(1)
      cached(integration, path1())

      serve(%{deltas: %{path1() => %{deleted: [href(path1())]}}, failing: %{path2() => 403}})

      assert :ok = sync(integration)
      assert filed(integration) == nil
    end

    for {answer, body} <- [
          {"larger than is read", quote(do: String.duplicate(" ", Base.max_report_bytes() + 1))},
          {"that cannot be parsed", "<D:multistatus"}
        ] do
      test "keeps many events for one more sync while the other's answer is one #{answer}" do
        integration = integration(1)
        uids = for n <- 1..25, do: "planning-#{n}@test"
        insert_confirmed_events(integration, path1(), uids)
        cached = cached_uids(integration)

        account =
          account(%{deltas: %{path1() => %{deleted: Enum.map(uids, &"#{path1()}#{&1}.ics")}}})

        path2 = path2()

        ReqTest.stub(:tymeslot_http, fn conn ->
          {:ok, body, _conn} = Conn.read_body(conn)

          if conn.request_path == path2 and body =~ "calendar-query",
            do: Conn.send_resp(conn, 207, unquote(body)),
            else: CalDAVAccountStub.serve(conn, account)
        end)

        assert {:snooze, wait} = sync(integration)
        assert cached_uids(integration) == cached
        assert tokens(integration)[path1()] == "old"

        later(wait)
        assert :ok = sync(integration)
        assert cached_uids(integration) == cached -- uids
        assert tokens(integration)[path1()] == "new"
      end
    end

    test "has the other listed once for many lost events" do
      integration = integration(1)
      uids = for n <- 1..25, do: "planning-#{n}@test"
      insert_confirmed_events(integration, path1(), uids)

      serve(%{
        resources: %{path2() => Enum.map(uids, &resource(path2(), &1))},
        deltas: %{path1() => %{deleted: Enum.map(uids, &"#{path1()}#{&1}.ics")}}
      })

      assert :ok = sync(integration)

      assert Enum.reject(uids, &(cached_href(integration, &1) == "#{path2()}#{&1}.ics")) == []
      assert searches() == []
    end

    test "gives up a queued change to the lost copy with it" do
      integration = integration(1)
      row = cached(integration, path1())
      row |> Changeset.change(sync_state: "failed", sync_attempts: 99) |> Repo.update!()

      serve(%{
        resources: %{path2() => [copy(path2())]},
        deltas: %{path1() => %{deleted: [href(path1())]}}
      })

      assert :ok = sync(integration)
      assert filed(integration) == {path2(), href(path2())}
      assert %{sync_state: "synced", summary: @meeting} = row(integration)
    end
  end

  describe "an event moved to another calendar" do
    for {tier, read} <- [{3, "listings"}, {1, "deltas"}],
        {from, to} <- [{path1(), path2()}, {path2(), path1()}] do
      test "follows it from #{from} to #{to}, read as #{read}" do
        integration = integration(unquote(tier))
        cached(integration, unquote(from))
        moved = {"#{unquote(to)}moved.ics", future_ical(@meeting)}

        serve(%{
          resources: %{unquote(to) => [moved]},
          deltas: %{
            unquote(from) => %{deleted: [href(unquote(from))]},
            unquote(to) => %{changed: [moved]}
          }
        })

        assert :ok = sync(integration)
        assert filed(integration) == {unquote(to), "#{unquote(to)}moved.ics"}
      end
    end

    # The lower calendar is read first, and the higher one is empty after it.
    test "is no sign of a failed read, when it was the only one in its calendar" do
      integration = integration(3, calendar_paths: [path2(), path1()])
      Repo.delete_all(from e in ProviderCalendarEventSchema, where: e.uid == ^"stays-#{path1()}")
      cached(integration, path1())
      serve(%{resources: %{path1() => [], path2() => [copy(path2())]}})

      assert :ok = sync(integration)
      assert filed(integration) == {path2(), href(path2())}
    end

    test "is no sign of a failed read, when it was a series and nothing else" do
      integration = integration(3, calendar_paths: [path2(), path1()])
      start_at = DateTime.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:second)
      series = series_ical(@meeting, start_at, "FREQ=WEEKLY;COUNT=6")
      first = occurrence_uid(@meeting, start_at)

      serve(%{resources: %{path1() => [{href(path1()), series}]}})
      assert :ok = sync(integration)
      assert cached_href(integration, first) == href(path1())

      Repo.delete_all(from e in ProviderCalendarEventSchema, where: e.uid == ^"stays-#{path1()}")
      serve(%{resources: %{path1() => [], path2() => [{href(path2()), series}]}})
      assert :ok = sync(integration)
      assert cached_href(integration, first) == href(path2())
    end

    test "is filed where it is now, when its old calendar is no longer shown" do
      integration = integration(1, calendar_paths: [path1()])
      cached(integration, @third)
      serve(%{deltas: %{path1() => %{changed: [copy(path1())]}}})

      assert :ok = sync(integration)
      assert filed(integration) == {path1(), href(path1())}
    end
  end

  # Rows whose label is of the calendar first read, and whose address is of the
  # one read last.
  describe "a row filed under another calendar than the one it was read from" do
    for {label, address} <- [{path1(), path2()}, {path2(), path1()}] do
      test "labelled #{label}, addressed in #{address}, is filed right by a full fetch" do
        integration = integration(1)

        integration
        |> cached(unquote(address))
        |> Changeset.change(provider_calendar_id: unquote(label))
        |> Repo.update!()

        serve(%{resources: %{unquote(address) => [copy(unquote(address))]}})

        assert :ok = sync(integration, %{"force_full_fetch" => true})
        assert filed(integration) == {unquote(address), href(unquote(address))}
      end
    end
  end

  describe "a series two calendars hold" do
    setup do
      start_at = DateTime.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:second)
      weeks = for n <- 0..2, do: DateTime.add(start_at, 7 * n, :day)
      exdate = "EXDATE:#{Calendar.strftime(Enum.at(weeks, 1), "%Y%m%dT%H%M%SZ")}"

      %{
        occurrences: Enum.map(weeks, &occurrence_uid(@meeting, &1)),
        whole: series_ical(@meeting, start_at, "FREQ=WEEKLY;COUNT=3"),
        cut: series_ical(@meeting, start_at, "FREQ=WEEKLY;COUNT=3", [exdate])
      }
    end

    test "is shown on the dates of one of them alone, and handed over whole", ctx do
      [first, second, third] = ctx.occurrences
      integration = integration(3)
      whole = {href(path2()), ctx.whole}

      serve(%{resources: %{path1() => [{href(path1()), ctx.cut}], path2() => [whole]}})
      assert :ok = sync(integration)

      assert Enum.map(ctx.occurrences, &cached_href(integration, &1)) ==
               [href(path1()), nil, href(path1())]

      serve(%{resources: %{path2() => [whole]}})
      assert :ok = sync(integration)

      assert Enum.reject(
               [first, second, third],
               &(cached_href(integration, &1) == href(path2()))
             ) == []

      # The higher calendar has it again, without the date taken out.
      serve(%{resources: %{path1() => [{href(path1()), ctx.cut}], path2() => [whole]}})
      assert :ok = sync(integration)

      assert Enum.map(ctx.occurrences, &cached_href(integration, &1)) ==
               [href(path1()), nil, href(path1())]
    end
  end

  describe "a booking whose event a colleague's calendar has a copy of" do
    # The account can only read that calendar, so it is not asked for the
    # booking's event, and its copy does not keep the booking.
    test "is cancelled when the host deletes the event, though the copy ranks higher" do
      [first, second, third] = listed([path1(), path2(), @third])
      colleagues = Map.merge(first, %{read_only: true, owner_name: "Grace"})

      integration =
        integration(3,
          calendar_paths: [path2(), path1()],
          calendar_list: [colleagues, Map.put(second, :blocks_availability, false), third],
          default_booking_calendar_id: @third
        )

      meeting = booking(integration, path2())
      event = ical_of(meeting)
      theirs = {"#{path1()}theirs.ics", event}
      mine = {"#{path2()}#{booking_uid()}.ics", event}

      serve(%{read_only: [path1()], resources: %{path1() => [theirs], path2() => [mine]}})
      assert :ok = sync(integration)
      assert cached_href(integration, booking_uid()) == elem(mine, 0)

      serve(%{read_only: [path1()], resources: %{path1() => [theirs]}})
      assert {:snooze, wait} = sync(integration)
      assert_kept(meeting, path2())
      later(wait)
      assert :ok = sync(integration)

      assert_cancelled(meeting)
      assert cached_href(integration, booking_uid()) == elem(theirs, 0)
    end

    test "is not compared with the time of the colleague's copy" do
      integration = integration(3, calendar_list: with_colleague(path2()))
      meeting = booking(integration, path1())
      moved = %{meeting | start_time: DateTime.add(meeting.start_time, 2, :hour)}

      serve(%{
        resources: %{
          path1() => [{"#{path1()}#{booking_uid()}.ics", ical_of(meeting)}],
          path2() => [moved_to(path2(), moved)]
        }
      })

      assert :ok = sync(integration)
      assert_kept(meeting, path1())
    end
  end

  defp copy(path), do: {href(path), future_ical(@meeting)}
  defp href(path), do: "#{path}#{@meeting}.ics"

  # Bookings go to the first; `change` alters the list entries of the others.
  defp three_calendars(change, paths \\ [path1(), path2(), @third]) do
    list =
      for entry <- listed([path1(), path2(), @third]),
          do: change.(%{entry | selected: true})

    integration(3,
      calendar_paths: paths,
      calendar_list: list,
      default_booking_calendar_id: path1()
    )
  end

  defp colleagues(entry), do: Map.put(entry, :owner_name, "Grace")

  defp cached(integration, path) do
    insert_confirmed_events(integration, path, [@meeting])
    row(integration)
  end

  defp row(integration) do
    Repo.one(
      from e in ProviderCalendarEventSchema,
        where: e.calendar_integration_id == ^integration.id and e.uid == @meeting
    )
  end

  # The calendar the meeting's row is filed under, and its address.
  defp filed(integration) do
    with %{} = row <- row(integration), do: {row.provider_calendar_id, row.provider_event_id}
  end

  # The meeting's busy times as the free/busy feed publishes them; the events
  # that keep the calendars from being empty are at the same hour, so they go.
  defp published(integration) do
    Repo.delete_all(from e in ProviderCalendarEventSchema, where: like(e.uid, "stays-%"))

    profile = Repo.get_by!(ProfileSchema, user_id: integration.user_id)
    now = DateTime.utc_now()
    FreeBusy.busy_intervals(profile, now, DateTime.add(now, 60, :day))
  end
end
