defmodule Tymeslot.Integrations.Calendar.Outlook.FeedSweepTest do
  @moduledoc """
  What an Outlook refresh does with an event deleted while no delta link was
  tracking its calendar: Graph no longer honours the stored link, and the full
  read that follows returns only what exists.

  Only the HTTP client is stubbed, with Graph as this account sees it
  (`Tymeslot.Test.OutlookCalendarFeeds`).
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration
  @moduletag sync: :mox_global

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.OutlookCalendarFeeds

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.FeedSweep
  alias Tymeslot.Integrations.Calendar.Outlook.SyncCycle
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Workers.CheckOutlookBookingWorker
  alias Tymeslot.Workers.EmailWorker

  # The circuit breaker runs the reads in its own process.
  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub_with(OutlookCalendarAPIMock, OutlookCalendarAPI)
    with_scoped_config(:tymeslot, :calendar_module, Operations)

    start = DateTime.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:second)

    %{
      start: start,
      integration:
        outlook(
          calendar_list: Enum.take(calendar_list(), 2),
          graph_calendar_feeds: %{
            "own-projects" => %{
              "delta_link" => delta_link("projects"),
              "bootstrapped_at" => DateTime.to_iso8601(DateTime.utc_now(:second))
            }
          }
        )
    }
  end

  describe "an event deleted while the link had expired" do
    test "leaves the calendar with the full read, and only that one", ctx do
      for id <- ~w(gone stands), do: cache(ctx, id)
      relist(ctx, ["stands"])

      assert :ok = SyncCycle.run(ctx.integration)

      assert cached(ctx) == %{"stands" => "own-default"}
      assert checks() == []
    end

    test "leaves a calendar other than the default too", ctx do
      cache(ctx, "gone", "own-projects")

      graph(%{
        {:link, "projects"} => expired(),
        {:start, "own-projects"} => page([listed(ctx, "stands")], "projects")
      })

      assert :ok = SyncCycle.run(ctx.integration)

      assert cached(ctx) == %{"stands" => "own-projects"}
    end

    test "cancels its booking and tells the guest, once no calendar has it", ctx do
      meeting = booked(ctx, "booked")
      relist(ctx, [], searches([], []))

      assert :ok = SyncCycle.run(ctx.integration)

      # The absence proves nothing yet.
      assert_kept(meeting, "booked")
      assert cached(ctx) == %{"booked" => "own-default"}

      assert :ok = check()

      assert %{status: :cancelled, calendar_sync_status: :externally_deleted} =
               Repo.reload!(meeting)

      assert_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_cancellation_emails", "meeting_id" => meeting.id}
      )

      assert cached(ctx) == %{}
    end

    test "is noticed by the weekly full read as well", ctx do
      cache(ctx, "gone")

      integration =
        ctx.integration
        |> Changeset.change(last_full_sync_at: DateTime.add(DateTime.utc_now(:second), -8, :day))
        |> Repo.update!()
        |> reload()

      graph(%{
        {:start, "own-default"} => page([], "default"),
        {:link, "projects"} => page([], "projects")
      })

      assert :ok = SyncCycle.run(integration)

      assert cached(ctx) == %{}
    end
  end

  describe "an event moved to another calendar while the link had expired" do
    test "keeps its booking, which follows it", ctx do
      meeting = booked(ctx, "booked")
      moved = listed(ctx, "moved", %{"iCalUId" => "ical-booked"})
      relist(ctx, [], searches([], [moved]))

      assert :ok = SyncCycle.run(ctx.integration)
      assert :ok = check()

      assert_kept(meeting, "moved")
      assert Repo.reload!(meeting).calendar_path == "own-projects"
    end

    test "is shown throughout, and once", ctx do
      cache(ctx, "old")
      test_pid = self()

      moved =
        page([listed(ctx, "new", %{"iCalUId" => "ical-old"})], "projects")

      graph(
        %{
          {:link, "default"} => expired(),
          {:start, "own-default"} => page([], "default"),
          {:link, "projects"} => fn ->
            send(test_pid, {:shown_meanwhile, cached(ctx)})
            moved
          end
        },
        %{"/me/events/new" => json(listed(ctx, "new", %{"iCalUId" => "ical-old"}))}
      )

      assert :ok = SyncCycle.run(ctx.integration)

      assert_received {:shown_meanwhile, %{"old" => "own-default"}}
      assert cached(ctx) == %{"new" => "own-projects"}
    end
  end

  describe "meetings another calendar holds copies of, deleted from the default one" do
    # More than one removal reads again, so some rows are handed over unread.
    test "are all shown from there, though that calendar is swept in the same cycle", ctx do
      ids = for n <- 1..25, do: "shared-#{n}"
      for id <- ids, do: cache(ctx, id)

      copies = for id <- ids, do: listed(ctx, "copy-#{id}", %{"iCalUId" => "ical-#{id}"})

      graph(
        %{
          {:link, "default"} => expired(),
          {:start, "own-default"} => page([], "default"),
          {:link, "projects"} => expired(),
          {:start, "own-projects"} => page(copies, "projects")
        },
        Map.new(copies, &{"/me/events/#{&1["id"]}", json(&1)})
      )

      assert :ok = SyncCycle.run(ctx.integration)

      assert cached(ctx) == Map.new(ids, &{"copy-#{&1}", "own-projects"})
    end
  end

  describe "rows filed under the name the default calendar has before discovery" do
    test "are swept with it, though the same cycle files them under its id", ctx do
      for id <- ~w(gone stands), do: cache(ctx, id, "primary")
      relist(ctx, ["stands"])

      assert :ok = SyncCycle.run(ctx.integration)

      assert cached(ctx) == %{"stands" => "own-default"}
    end
  end

  describe "while another calendar cannot be read" do
    test "an event moved there is shown until it can, then once", ctx do
      cache(ctx, "old")
      relist(ctx, [], %{}, forbidden())
      assert :ok = SyncCycle.run(ctx.integration)
      assert cached(ctx) == %{"old" => "own-default"}

      moved = listed(ctx, "new", %{"iCalUId" => "ical-old"})

      graph(%{{:link, "projects"} => page([moved], "projects")}, %{
        "/me/events/new" => json(moved)
      })

      assert :ok = SyncCycle.run(reload(ctx.integration))

      assert cached(ctx) == %{"new" => "own-projects"}
    end

    test "a deleted event goes with the first cycle that reads them all, once", ctx do
      cache(ctx, "gone")
      relist(ctx, [], %{}, forbidden())
      assert :ok = SyncCycle.run(ctx.integration)
      assert cached(ctx) == %{"gone" => "own-default"}

      graph(%{{:link, "projects"} => page([], "projects")})
      assert :ok = SyncCycle.run(reload(ctx.integration))
      assert cached(ctx) == %{}

      # No sweep is owed any more, and no later cycle makes one.
      cache(ctx, "later")
      written_days_ago(ctx, 1)
      assert :ok = SyncCycle.run(reload(ctx.integration))
      assert cached(ctx) == %{"later" => "own-default"}
    end

    test "nor is it taken to be read while it waits to be tried again", ctx do
      cache(ctx, "gone")

      integration =
        put_feed(ctx.integration, "own-projects", %{
          "failures" => 5,
          "failed_at" => DateTime.to_iso8601(DateTime.utc_now(:second))
        })

      relist(ctx, [])
      assert :ok = SyncCycle.run(integration)

      assert cached(ctx) == %{"gone" => "own-default"}
    end

    test "a booking's deleted event is looked for at once, and its guest told", ctx do
      meeting = booked(ctx, "booked")
      relist(ctx, [], searches([], []), forbidden())

      assert :ok = SyncCycle.run(ctx.integration)
      assert :ok = check()

      assert %{status: :cancelled} = Repo.reload!(meeting)
      assert cached(ctx) == %{}
    end

    test "for days on end, the others are swept without it", ctx do
      owing(ctx, 2)
      graph(%{{:link, "projects"} => forbidden()})
      assert :ok = SyncCycle.run(reload(ctx.integration))
      assert cached(ctx) == %{"gone" => "own-default"}

      owing(ctx, 3)
      assert :ok = SyncCycle.run(reload(ctx.integration))
      assert cached(ctx) == %{}
    end

    test "the default one is waited for, however long", ctx do
      cache(ctx, "gone", "own-projects")
      owing(ctx, 10, "own-projects")

      graph(%{
        {:link, "default"} => {:ok, %Req.Response{status: 503, body: "{}"}},
        {:link, "projects"} => page([], "projects")
      })

      assert {:error, _reason} = SyncCycle.run(reload(ctx.integration))
      assert cached(ctx) == %{"gone" => "own-projects"}
    end
  end

  describe "a booking whose event the full read does not return" do
    test "stands while Graph cannot say, and is asked about again", ctx do
      meeting = booked(ctx, "booked")
      failing = {:ok, %Req.Response{status: 503, body: "{}"}}
      relist(ctx, [], %{"/me/calendars" => failing})

      assert :ok = SyncCycle.run(ctx.integration)
      assert {:snooze, _seconds} = check()

      assert_kept(meeting, "booked")
      assert cached(ctx) == %{"booked" => "own-default"}
    end

    test "is left alone, and nobody told, when nothing had seen the event stand", ctx do
      meeting = booked(ctx, "booked", seen_calendar_event_id: nil)
      relist(ctx, [])

      assert :ok = SyncCycle.run(ctx.integration)

      assert checks() == []
      assert_kept(meeting, "booked")
    end

    test "is checked once an earlier full read had found the event", ctx do
      booked(ctx, "booked", seen_calendar_event_id: nil)
      relist(ctx, ["booked"])
      assert :ok = SyncCycle.run(ctx.integration)

      relist(ctx, [])
      assert :ok = SyncCycle.run(reload(ctx.integration))

      assert [%{args: %{"event_id" => "booked", "uid" => "ical-booked"}}] = checks()
    end

    test "stays marked as deleted by Tymeslot when a read had still found it", ctx do
      meeting =
        booked(ctx, "booked",
          seen_calendar_event_id: nil,
          deleted_calendar_event_id: "booked"
        )

      relist(ctx, ["booked"])
      assert :ok = SyncCycle.run(ctx.integration)

      assert %{deleted_calendar_event_id: "booked", seen_calendar_event_id: nil} =
               Repo.reload!(meeting)
    end
  end

  describe "a cached event the full read does not return" do
    test "is kept while a change to it waits to be sent", ctx do
      cache(ctx, "edited", "own-default", sync_state: "locally_modified")
      relist(ctx, [])

      assert :ok = SyncCycle.run(ctx.integration)

      assert cached(ctx) == %{"edited" => "own-default"}
    end

    test "is kept when it lies outside the window that was read", ctx do
      far = DateTime.add(ctx.start, 365, :day)
      cache(ctx, "far", "own-default", start_at: far, end_at: DateTime.add(far, 1, :hour))
      relist(ctx, [])

      assert :ok = SyncCycle.run(ctx.integration)

      assert cached(ctx) == %{"far" => "own-default"}
    end

    test "is kept when it was returned in a form that cannot be read", ctx do
      cache(ctx, "garbled")

      graph(%{
        {:link, "default"} => expired(),
        {:start, "own-default"} =>
          page([Map.drop(listed(ctx, "garbled"), ["start", "end"])], "default"),
        {:link, "projects"} => page([], "projects")
      })

      assert :ok = SyncCycle.run(ctx.integration)

      assert cached(ctx) == %{"garbled" => "own-default"}
    end

    test "goes without the row its event was written to since", ctx do
      cache(ctx, "edited", "own-default", uid: "edited")
      written_days_ago(ctx, 1)
      read_at = DateTime.utc_now(:microsecond)
      cache(ctx, "edited")

      assert :ok = FeedSweep.sweep(ctx.integration, [:default], [], read_at)

      assert [%{uid: "ical-edited"}] = Repo.all(ProviderCalendarEventSchema)
    end

    test "is kept at the first full read of the account", ctx do
      cache(ctx, "written-by-tymeslot")

      integration =
        ctx.integration
        |> Changeset.change(graph_delta_link: nil, last_full_sync_at: nil)
        |> Repo.update!()
        |> reload()

      relist(ctx, [])

      assert :ok = SyncCycle.run(integration)

      assert cached(ctx) == %{"written-by-tymeslot" => "own-default"}
    end
  end

  # --- The account -----------------------------------------------------------

  # The default calendar's link has expired, and the full read finds `ids`.
  defp relist(ctx, ids, events \\ %{}, projects \\ page([], "projects")) do
    graph(
      %{
        {:link, "default"} => expired(),
        {:start, "own-default"} => page(Enum.map(ids, &listed(ctx, &1)), "default"),
        {:link, "projects"} => projects
      },
      events
    )
  end

  # A sweep of `calendar_id`, whose event "gone" a read made `days` ago missed.
  defp owing(ctx, days, calendar_id \\ "own-default") do
    if cached(ctx) == %{}, do: cache(ctx, "gone", calendar_id)
    written_days_ago(ctx, days + 1)
    read_at = DateTime.add(DateTime.utc_now(:microsecond), -days, :day)

    feeds =
      Map.update(
        reload(ctx.integration).graph_calendar_feeds,
        calendar_id,
        %{"unswept_since" => read_at},
        &Map.put(&1, "unswept_since", read_at)
      )

    outlook_feeds(ctx.integration, feeds)
  end

  defp written_days_ago(ctx, days) do
    Repo.update_all(
      from(e in ProviderCalendarEventSchema,
        where: e.calendar_integration_id == ^ctx.integration.id
      ),
      set: [updated_at: DateTime.add(DateTime.utc_now(:microsecond), -days, :day)]
    )
  end

  # What a search of each calendar by UID finds.
  defp searches(default, projects) do
    calendars =
      for id <- ["own-default", "own-projects"], do: %{"id" => id, "canEdit" => true}

    by_id = for event <- default ++ projects, do: {"/me/events/#{event["id"]}", json(event)}

    Map.merge(Map.new(by_id), %{
      "/me/calendars" => json(%{"value" => calendars}),
      "/me/calendars/own-default/events" => json(%{"value" => default}),
      "/me/calendars/own-projects/events" => json(%{"value" => projects})
    })
  end

  defp json(body), do: {:ok, %Req.Response{status: 200, body: Jason.encode!(body)}}

  defp listed(ctx, id, extra \\ %{}) do
    to = DateTime.add(ctx.start, 1, :hour)
    event(id, id, DateTime.to_iso8601(ctx.start), DateTime.to_iso8601(to), extra)
  end

  defp cache(ctx, id, calendar_id \\ "own-default", attrs \\ []) do
    insert(
      :provider_calendar_event,
      Keyword.merge(
        [
          calendar_integration: ctx.integration,
          provider: "outlook",
          provider_calendar_id: calendar_id,
          provider_event_id: id,
          uid: "ical-#{id}",
          start_at: ctx.start,
          end_at: DateTime.add(ctx.start, 1, :hour)
        ],
        attrs
      )
    )
  end

  defp booked(ctx, id, attrs \\ []) do
    cache(ctx, id)

    insert(
      :meeting,
      Keyword.merge(
        [
          organizer_user_id: ctx.integration.user_id,
          calendar_integration_id: ctx.integration.id,
          provider_event_id: id,
          seen_calendar_event_id: id,
          calendar_path: "own-default",
          status: :confirmed,
          start_time: ctx.start,
          end_time: DateTime.add(ctx.start, 1, :hour)
        ],
        attrs
      )
    )
  end

  defp checks, do: all_enqueued(worker: CheckOutlookBookingWorker)

  defp check do
    assert [job] = checks()
    perform_job(CheckOutlookBookingWorker, job.args)
  end

  # --- What it left ----------------------------------------------------------

  # The calendar each cached event is filed under, by its id.
  defp cached(ctx) do
    ProviderCalendarEventSchema
    |> Repo.all_by(calendar_integration_id: ctx.integration.id)
    |> Map.new(&{&1.provider_event_id, &1.provider_calendar_id})
  end

  defp assert_kept(meeting, event_id) do
    assert %{status: :confirmed, calendar_sync_status: nil, provider_event_id: ^event_id} =
             Repo.reload!(meeting)

    refute_enqueued(worker: EmailWorker)
  end
end
