defmodule Tymeslot.Integrations.Calendar.Outlook.SharedDateCopiesTest do
  @moduledoc """
  One date of a weekly meeting that both the account and Pat, who shares a
  calendar with it, attend. Graph lists the date without its iCalendar UID until
  it is changed on its own, so each copy starts with a row of its own; the change
  gives both the same UID, and one row. What was chosen or is waiting for one
  copy never reaches the other: they are two events, in two calendars.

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
  alias Tymeslot.Integrations.Calendar.Outlook.SyncCycle
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema

  @uid "ical-date-1"

  # The circuit breaker runs the reads in its own process.
  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub_with(OutlookCalendarAPIMock, OutlookCalendarAPI)
    [own, _projects, pat, _jo] = calendar_list()
    integration = outlook(calendar_list: [own, pat])

    sync(integration, %{
      {:link, "default"} => page([master("host"), unchanged("host")], "default"),
      {:start, "pat-cal"} => page([master("pat"), unchanged("pat"), other_date("pat")], "p1")
    })

    %{integration: integration}
  end

  describe "the account's copy keeps the row when both are changed" do
    test "without the colour, video or last told of Pat's", %{integration: integration} do
      keep(integration, "pat-occ", "sage", "https://video.example/pat")

      change_both(integration)

      assert [%{uid: @uid, provider_event_id: "host-occ"} = row] = date_rows(integration)
      assert %{video_link: nil, video_integration_id: nil, ical_sequence: 0} = row
      assert row.last_notified_state == %{}
      refute Repo.get_by(ColourOverride, provider_uid: @uid)
    end

    test "without the free choice made for Pat's", %{integration: integration} do
      :ok = Bookability.set(integration.user_id, integration.id, "pat-occ", false)

      change_both(integration)

      assert [%{provider_event_id: "host-occ"}] = date_rows(integration)
      refute Map.has_key?(choices(integration), {integration.id, @uid})
    end

    test "with its own colour and video", %{integration: integration} do
      keep(integration, "host-occ", "sage", "https://video.example/host")

      change_both(integration)

      assert [%{video_link: "https://video.example/host"}] = date_rows(integration)
      assert %{colour: "sage"} = Repo.get_by(ColourOverride, provider_uid: @uid)
    end

    for scope <- [:occurrence, :series] do
      test "a waiting delete of Pat's #{scope} leaves the account's alone", ctx do
        %{integration: integration} = ctx
        pat = row(integration, "pat-occ")
        {:ok, token} = Changes.schedule_delete(integration.user_id, pat, unquote(scope), [])

        change_both(integration)
        deleted = run_delete(integration, token)

        assert Enum.reject(deleted, &String.starts_with?(&1, "pat-")) == []
        assert [%{provider_event_id: "host-occ"}] = date_rows(integration)
      end
    end
  end

  describe "the account's copy takes the row Pat's had first" do
    setup %{integration: integration} do
      sync(integration, %{{:link, "p1"} => page([changed("pat")], "p2")})
      assert row(integration, @uid).provider_event_id == "pat-occ"
      :ok
    end

    test "with its own colour and video, not Pat's", %{integration: integration} do
      keep(integration, "host-occ", "sage", "https://video.example/host")
      keep(integration, @uid, "grape", "https://video.example/pat")

      change_host(integration)

      assert [%{uid: @uid, provider_event_id: "host-occ"} = row] = date_rows(integration)
      assert row.video_link == "https://video.example/host"
      assert row.last_notified_state == %{"title" => "Told of host-occ"}
      assert [%{provider_uid: @uid, colour: "sage"}] = Repo.all(ColourOverride)
    end

    test "without the colour or free choice made for Pat's", %{integration: integration} do
      keep(integration, @uid, "grape", "https://video.example/pat")
      :ok = Bookability.set(integration.user_id, integration.id, @uid, false)

      change_host(integration)

      assert [%{provider_event_id: "host-occ"}] = date_rows(integration)
      assert Repo.all(ColourOverride) == []
      assert choices(integration) == %{}
    end

    for scope <- [:occurrence, :series] do
      test "and a waiting delete of Pat's #{scope} leaves it alone", ctx do
        %{integration: integration} = ctx
        pat = row(integration, @uid)
        {:ok, token} = Changes.schedule_delete(integration.user_id, pat, unquote(scope), [])

        change_host(integration)

        # Pat's is still there, so nothing says it was deleted.
        assert {[], {:failed, :another_copy}} = run_delete_outcome(integration, token)
        assert [%{provider_event_id: "host-occ"}] = date_rows(integration)
      end

      test "and a waiting delete of Pat's #{scope}, gone by itself, is done", ctx do
        %{integration: integration} = ctx
        pat = row(integration, @uid)
        {:ok, token} = Changes.schedule_delete(integration.user_id, pat, unquote(scope), [])

        change_host(integration)

        assert {[], :deleted} = run_delete_outcome(integration, token, {:error, :not_found})
        assert [%{provider_event_id: "host-occ"}] = date_rows(integration)
      end
    end

    test "and a waiting delete that cannot look for Pat's leaves it alone", ctx do
      %{integration: integration} = ctx
      pat = row(integration, @uid)
      {:ok, token} = Changes.schedule_delete(integration.user_id, pat, :occurrence, [])

      # As a job stored before deletes carried what they look an event up by.
      job = Repo.get!(Oban.Job, token)
      job |> Changeset.change(args: Map.delete(job.args, "lookup")) |> Repo.update!()

      change_host(integration)

      assert {[], {:failed, :another_copy}} = run_delete_outcome(integration, token)
      assert [%{provider_event_id: "host-occ"}] = date_rows(integration)
    end

    test "and keeps nothing of Pat's once Pat's calendar is no longer listed", ctx do
      %{integration: integration} = ctx
      keep(integration, @uid, "grape", "https://video.example/pat")
      :ok = Bookability.set(integration.user_id, integration.id, @uid, false)
      pat = row(integration, @uid)
      {:ok, token} = Changes.schedule_delete(integration.user_id, pat, :occurrence, [])

      stop_sharing(integration)
      sync(integration, %{{:link, "default"} => page([changed("host")], "default")})

      assert [%{provider_event_id: "host-occ"}] = date_rows(integration)
      assert Repo.all(ColourOverride) == []
      assert choices(integration) == %{}

      assert {[], {:failed, :another_copy}} = run_delete_outcome(integration, token)
      assert [%{provider_event_id: "host-occ"}] = date_rows(integration)
    end

    test "with its own waiting delete", %{integration: integration} do
      host = row(integration, "host-occ")
      {:ok, token} = Changes.schedule_delete(integration.user_id, host, :occurrence, [])

      change_host(integration)

      assert run_delete(integration, token) == ["host-occ"]
      assert date_rows(integration) == []
    end

    test "and hands it back to Pat's when the account's is removed", ctx do
      %{integration: integration} = ctx
      change_host(integration)

      sync(
        integration,
        %{
          {:link, "default"} => page([removed("host-occ")], "default"),
          {:link, "p2"} => page([], "p2")
        },
        %{"/me/calendars/pat-cal/events/pat-occ" => ok(changed("pat"))}
      )

      assert [%{uid: @uid, provider_event_id: "pat-occ"}] = date_rows(integration)
    end

    for {what, status} <- [{"read", 200}, {"not to be read for now", 503}] do
      test "and takes what was chosen for it along when removed, Pat's #{what}", ctx do
        %{integration: integration} = ctx
        change_host(integration)
        :ok = Bookability.set(integration.user_id, integration.id, @uid, false)
        {:ok, answer} = ok(changed("pat"))

        sync(
          integration,
          %{
            {:link, "default"} => page([removed("host-occ")], "default"),
            {:link, "p2"} => page([], "p2")
          },
          %{
            "/me/calendars/pat-cal/events/pat-occ" => {:ok, %{answer | status: unquote(status)}}
          }
        )

        assert [%{provider_event_id: "pat-occ"}] = date_rows(integration)
        assert choices(integration) == %{}
      end
    end
  end

  # Not a date of a series, so the account's copy and Pat's are each an event
  # that is addressed by its own id.
  describe "a one-off meeting whose row the account's copy takes from Pat's" do
    setup %{integration: integration} do
      sync(integration, %{{:link, "p1"} => page([one_off("pat")], "p2")})
      pat = row(integration, "ical-one-off")
      assert pat.provider_event_id == "pat-one-off"

      %{pat: pat}
    end

    test "loses Pat's to a waiting delete, and nothing else", %{integration: integration} = ctx do
      meeting =
        insert(:meeting,
          organizer_user_id: integration.user_id,
          calendar_integration_id: integration.id,
          calendar_uid: "ical-one-off",
          provider_event_id: "host-one-off",
          status: "confirmed"
        )

      {:ok, token} = Changes.schedule_delete(integration.user_id, ctx.pat, :occurrence, [])
      take_over(integration)

      assert {["pat-one-off"], :deleted} = run_delete_outcome(integration, token)
      assert row(integration, "ical-one-off").provider_event_id == "host-one-off"
      assert Repo.reload!(meeting).status == :confirmed
    end

    for {what, event_id} <- [{"is", "pat-one-off"}, {"may be", nil}] do
      test "keeps Pat's when a booking #{what} in it", %{integration: integration} = ctx do
        meeting =
          insert(:meeting,
            organizer_user_id: integration.user_id,
            calendar_integration_id: integration.id,
            calendar_uid: "ical-one-off",
            provider_event_id: unquote(event_id),
            status: "confirmed"
          )

        {:ok, token} = Changes.schedule_delete(integration.user_id, ctx.pat, :occurrence, [])
        take_over(integration)

        assert {[], {:failed, :another_copy}} = run_delete_outcome(integration, token)
        assert Repo.reload!(meeting).status == :confirmed
      end
    end

    test "says so when Pat's is no longer at its address", %{integration: integration} = ctx do
      {:ok, token} = Changes.schedule_delete(integration.user_id, ctx.pat, :occurrence, [])
      take_over(integration)

      assert {["pat-one-off"], {:failed, :another_copy}} =
               run_delete_outcome(integration, token, {:ok, %{}}, {:error, :not_found})

      assert row(integration, "ical-one-off").provider_event_id == "host-one-off"
    end

    defp take_over(integration) do
      sync(integration, %{
        {:link, "default"} => page([one_off("host")], "default"),
        {:link, "p2"} => page([], "p2")
      })

      assert row(integration, "ical-one-off").provider_event_id == "host-one-off"
    end

    defp one_off(owner) do
      "#{owner}-one-off"
      |> occurrence(owner, Date.add(day(), 1), %{
        "type" => "singleInstance",
        "iCalUId" => "ical-one-off"
      })
      |> Map.delete("seriesMasterId")
    end
  end

  # What discovery leaves of a calendar its owner stopped sharing: nothing.
  defp stop_sharing(integration) do
    integration
    |> reload()
    |> Changeset.change(
      calendar_list: Enum.reject(integration.calendar_list, &(&1.id == "pat-cal"))
    )
    |> Repo.update!()
  end

  defp sync(integration, feeds, events \\ %{}) do
    graph(feeds, events)
    assert :ok = integration |> reload() |> SyncCycle.run()
  end

  defp change_both(integration) do
    sync(integration, %{
      {:link, "default"} => page([changed("host")], "default"),
      {:link, "p1"} => page([changed("pat")], "p2")
    })
  end

  defp change_host(integration) do
    sync(integration, %{
      {:link, "default"} => page([changed("host")], "default"),
      {:link, "p2"} => page([], "p2")
    })
  end

  defp removed(id), do: %{"id" => id, "@removed" => %{"reason" => "deleted"}}

  defp ok(event), do: {:ok, %Req.Response{status: 200, body: Jason.encode!(event)}}

  defp day, do: Date.add(Date.utc_today(), 30)

  defp occurrence(id, owner, day, extra) do
    event(
      id,
      "#{owner}'s stand-up",
      "#{day}T09:00:00.0000000",
      "#{day}T09:30:00.0000000",
      Map.merge(%{"seriesMasterId" => "#{owner}-series", "originalStartTimeZone" => "UTC"}, extra)
    )
  end

  defp master(owner) do
    "#{owner}-series"
    |> occurrence(owner, day(), %{
      "type" => "seriesMaster",
      "recurrence" => %{
        "pattern" => %{"type" => "daily", "interval" => 7},
        "range" => %{
          "type" => "numbered",
          "numberOfOccurrences" => 2,
          "startDate" => Date.to_iso8601(day())
        }
      }
    })
    |> Map.delete("seriesMasterId")
  end

  defp unchanged(owner, id \\ "occ", day \\ day()) do
    "#{owner}-#{id}"
    |> occurrence(owner, day, %{"type" => "occurrence"})
    |> Map.take(["id", "type", "seriesMasterId", "start", "end"])
  end

  defp other_date(owner), do: unchanged(owner, "occ-2", Date.add(day(), 7))

  defp changed(owner) do
    occurrence("#{owner}-occ", owner, day(), %{
      "type" => "exception",
      "iCalUId" => @uid,
      "subject" => "Changed",
      "originalStart" => "#{day()}T09:00:00Z"
    })
  end

  defp row(integration, uid),
    do:
      Repo.get_by!(ProviderCalendarEventSchema, calendar_integration_id: integration.id, uid: uid)

  # The rows of the date both attend.
  defp date_rows(integration) do
    ProviderCalendarEventSchema
    |> Repo.all_by(calendar_integration_id: integration.id)
    |> Enum.filter(&(DateTime.to_date(&1.start_at) == day()))
  end

  defp keep(integration, uid, colour, link) do
    video = insert(:video_integration, user: Repo.preload(integration, :user).user)
    row = row(integration, uid)

    {:ok, _set} =
      ColourOverrideQueries.set_external(integration.user_id, integration.id, uid, colour)

    row
    |> Changeset.change(
      video_link: link,
      video_integration_id: video.id,
      ical_sequence: 4,
      last_notified_state: %{"title" => "Told of #{row.provider_event_id}"}
    )
    |> Repo.update!()
  end

  defp choices(integration), do: Bookability.for_user(integration.user_id)

  # Runs the delete `token` and answers the ids of the events, or of the series,
  # it had the provider delete.
  defp run_delete(integration, token), do: elem(run_delete_outcome(integration, token), 0)

  # `found` is what a look for the event answers, and `answer` the delete.
  defp run_delete_outcome(integration, token, found \\ {:ok, %{}}, answer \\ :ok) do
    test_pid = self()
    stub(Tymeslot.CalendarMock, :fetch_event, fn _ref, _context -> found end)

    stub(Tymeslot.CalendarMock, :delete_event, fn _uid, _context, opts ->
      send(test_pid, {:deleted, opts[:provider_event_id]})
      answer
    end)

    Phoenix.PubSub.subscribe(Tymeslot.PubSub, "calendar_events:#{integration.user_id}")
    Oban.drain_queue(queue: :calendar_events, with_scheduled: true)
    assert_receive {:calendar_delete_result, _user_id, ^token, outcome}
    {deleted_ids(), outcome}
  end

  defp deleted_ids do
    receive do
      {:deleted, id} -> [id | deleted_ids()]
    after
      0 -> []
    end
  end
end
