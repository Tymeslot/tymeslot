defmodule Tymeslot.Integrations.Calendar.Outlook.CalendarFeedsSyncTest do
  @moduledoc """
  An Outlook refresh of the calendars an account selects besides its
  default, down to HTTP: each is read through a delta feed of its own, its
  events cached under its id, and a calendar no longer selected loses its
  rows and its feed.

  Only the HTTP client is stubbed, with Graph as this account sees it: the
  default calendar's feed has nothing new, and every other calendar answers
  its own `calendarView/delta`.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration
  @moduletag sync: :mox_global

  import Mox

  alias Ecto.Changeset
  alias Tymeslot.CalendarGrid
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.SyncCycle
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.EmailWorker

  # The circuit breaker runs the reads in its own process.
  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub_with(OutlookCalendarAPIMock, OutlookCalendarAPI)
    :ok
  end

  @graph "https://graph.microsoft.com/v1.0"
  @default_link @graph <> "/me/calendarView/delta?$deltatoken=default"

  # The account's default calendar, a second calendar of its own, a calendar
  # Pat shares with it, and one Jo shares that it does not select.
  @calendar_list [
    %{"id" => "own-default", "name" => "Calendar", "primary" => true, "selected" => true},
    %{"id" => "own-projects", "name" => "Projects", "selected" => true},
    %{
      "id" => "pat-cal",
      "name" => "Calendar",
      "selected" => true,
      "owner_name" => "Pat Principal",
      "owner_address" => "pat@example.com"
    },
    %{
      "id" => "jo-cal",
      "name" => "Calendar",
      "owner_name" => "Jo",
      "owner_address" => "jo@example.com"
    }
  ]

  defp outlook(attrs \\ []) do
    inserted =
      insert(
        :calendar_integration,
        [
          provider: "outlook",
          provider_account_email: "host@example.com",
          oauth_scope: "Calendars.ReadWrite Calendars.ReadWrite.Shared",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          refresh_token_encrypted: Encryption.encrypt("refresh_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600),
          calendar_list: @calendar_list,
          graph_delta_link: @default_link,
          last_full_sync_at: DateTime.utc_now(:second)
        ] ++ attrs
      )

    reload(inserted)
  end

  defp reload(integration) do
    {:ok, loaded} = CalendarIntegrationQueries.get(integration.id)
    loaded
  end

  # Graph as this account sees it, recording every request. `feeds` maps a
  # calendar's first delta read (`{:start, calendar_id}`) or a delta link's
  # token (`{:link, token}`) to the page it answers, and `events` an event
  # path to the event. The default calendar's feed is always empty, and an
  # event in another person's calendar is not found by id from the
  # account's own mailbox.
  defp graph(feeds, events \\ %{}) do
    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :request, fn :get, url, _body, _headers, _opts ->
      send(test_pid, {:graph, url})
      %URI{path: "/v1.0" <> path, query: query} = URI.parse(url)
      token = query && URI.decode_query(query)["$deltatoken"]

      cond do
        token == "default" ->
          page([], "default")

        token ->
          Map.fetch!(feeds, {:link, token})

        String.ends_with?(path, "/calendarView/delta") ->
          Map.fetch!(feeds, {:start, calendar(path)})

        true ->
          Map.get(events, path, not_found())
      end
    end)
  end

  defp calendar(path), do: path |> String.split("/") |> Enum.at(3)

  defp requested do
    receive do
      {:graph, url} -> [url | requested()]
    after
      0 -> []
    end
  end

  defp page(events, token),
    do:
      {:ok,
       %Req.Response{
         status: 200,
         body:
           Jason.encode!(%{
             "value" => events,
             "@odata.deltaLink" => "#{@graph}/me/calendarView/delta?$deltatoken=#{token}"
           })
       }}

  defp forbidden,
    do:
      {:ok,
       %Req.Response{
         status: 403,
         body: ~s({"error":{"code":"ErrorAccessDenied","message":"Access is denied."}})
       }}

  defp not_found,
    do: {:ok, %Req.Response{status: 404, body: ~s({"error":{"code":"ErrorItemNotFound"}})}}

  defp event(id, subject, from, to, extra \\ %{}),
    do:
      Map.merge(
        %{
          "id" => id,
          "iCalUId" => "ical-" <> id,
          "type" => "singleInstance",
          "subject" => subject,
          "showAs" => "busy",
          "isAllDay" => false,
          "isCancelled" => false,
          "start" => %{"dateTime" => from, "timeZone" => "UTC"},
          "end" => %{"dateTime" => to, "timeZone" => "UTC"}
        },
        extra
      )

  defp grid(integration) do
    [integration.id]
    |> CalendarGrid.list_events_for_range(~U[2030-06-01 00:00:00Z], ~U[2030-06-30 00:00:00Z])
    |> Map.new(&{&1.summary, &1.provider_calendar_id})
  end

  defp feed(integration, calendar_id),
    do: Map.get(reload(integration).graph_calendar_feeds || %{}, calendar_id)

  describe "the first sync of a secondary and a shared calendar" do
    setup do
      graph(%{
        {:start, "own-projects"} =>
          page(
            [event("proj-1", "Roadmap", "2030-06-03T09:00:00", "2030-06-03T10:00:00")],
            "proj-1"
          ),
        {:start, "pat-cal"} =>
          page(
            [event("pat-1", "Pat's review", "2030-06-04T11:00:00", "2030-06-04T12:00:00")],
            "pat-1"
          )
      })

      %{integration: outlook()}
    end

    test "puts each one's events on the grid, filed under its calendar", %{
      integration: integration
    } do
      assert :ok = SyncCycle.run(integration)

      assert grid(integration) == %{"Roadmap" => "own-projects", "Pat's review" => "pat-cal"}
    end

    test "stores each one's delta link, and never reads a calendar left unselected", %{
      integration: integration
    } do
      assert :ok = SyncCycle.run(integration)

      assert feed(integration, "own-projects")["delta_link"] =~ "$deltatoken=proj-1"
      assert feed(integration, "pat-cal")["delta_link"] =~ "$deltatoken=pat-1"
      assert feed(integration, "jo-cal") == nil
      refute Enum.any?(requested(), &(&1 =~ "jo-cal"))
    end

    # A change notification for one of the account's own calendars caches
    # its event under the booking calendar, not knowing which holds it.
    test "files an event cached earlier under another calendar under its own", %{
      integration: integration
    } do
      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "outlook",
        provider_calendar_id: "own-default",
        provider_event_id: "proj-1",
        uid: "ical-proj-1",
        summary: "Roadmap",
        start_at: ~U[2030-06-03 09:00:00Z],
        end_at: ~U[2030-06-03 10:00:00Z]
      )

      assert :ok = SyncCycle.run(integration)

      assert grid(integration)["Roadmap"] == "own-projects"
    end
  end

  describe "a later sync" do
    test "follows each calendar's own delta link", %{} do
      graph(%{
        {:link, "pat-1"} =>
          page(
            [
              %{"id" => "pat-1", "@removed" => %{"reason" => "deleted"}},
              event("pat-2", "Pat's planning", "2030-06-05T11:00:00", "2030-06-05T12:00:00")
            ],
            "pat-2"
          )
      })

      integration =
        outlook(
          calendar_list: List.delete_at(@calendar_list, 1),
          graph_calendar_feeds: %{
            "pat-cal" => %{
              "delta_link" => "#{@graph}/me/calendarView/delta?$deltatoken=pat-1",
              "bootstrapped_at" => DateTime.to_iso8601(DateTime.utc_now(:second))
            }
          }
        )

      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "outlook",
        provider_calendar_id: "pat-cal",
        provider_event_id: "pat-1",
        uid: "ical-pat-1",
        summary: "Pat's review",
        start_at: ~U[2030-06-04 11:00:00Z],
        end_at: ~U[2030-06-04 12:00:00Z]
      )

      assert :ok = SyncCycle.run(integration)

      assert grid(integration) == %{"Pat's planning" => "pat-cal"}
      assert feed(integration, "pat-cal")["delta_link"] =~ "$deltatoken=pat-2"
    end
  end

  describe "an occurrence in a shared calendar" do
    test "is completed from its master, read through that calendar" do
      stub_occurrence = %{
        "id" => "pat-occ-1",
        "type" => "occurrence",
        "seriesMasterId" => "pat-master",
        "start" => %{"dateTime" => "2030-06-06T08:00:00", "timeZone" => "UTC"},
        "end" => %{"dateTime" => "2030-06-06T09:00:00", "timeZone" => "UTC"}
      }

      master =
        event("pat-master", "Pat's weekly", "2030-06-06T08:00:00", "2030-06-06T09:00:00", %{
          "type" => "seriesMaster"
        })

      graph(
        %{{:start, "pat-cal"} => page([stub_occurrence], "pat-1")},
        %{
          "/me/calendars/pat-cal/events/pat-master" =>
            {:ok, %Req.Response{status: 200, body: Jason.encode!(master)}}
        }
      )

      integration = outlook(calendar_list: List.delete_at(@calendar_list, 1))

      assert :ok = SyncCycle.run(integration)

      assert grid(integration) == %{"Pat's weekly" => "pat-cal"}
      refute Enum.any?(requested(), &(&1 =~ "/me/events/"))
    end
  end

  describe "a booking in a shared calendar" do
    setup do
      graph(%{
        {:start, "pat-cal"} =>
          page([event("pat-1", "Booking", "2030-06-04T15:00:00", "2030-06-04T16:00:00")], "pat-1")
      })

      integration = outlook(calendar_list: List.delete_at(@calendar_list, 1))

      # Booked for 11:00, and since moved to 15:00 in Pat's calendar.
      meeting =
        insert(:meeting,
          organizer_user_id: integration.user_id,
          calendar_integration_id: integration.id,
          provider_event_id: "pat-1",
          start_time: ~U[2030-06-04 11:00:00Z],
          end_time: ~U[2030-06-04 12:00:00Z]
        )

      %{integration: integration, meeting: meeting}
    end

    test "is left alone by the calendar's first sync", %{
      integration: integration,
      meeting: meeting
    } do
      assert :ok = SyncCycle.run(integration)

      assert grid(integration) == %{"Booking" => "pat-cal"}
      assert {:ok, %{calendar_sync_status: nil}} = MeetingQueries.get_meeting(meeting.id)
      refute_enqueued(worker: EmailWorker)
    end

    test "is reconciled when a feed Graph stopped honouring is read again", %{
      integration: integration,
      meeting: meeting
    } do
      integration =
        outlook_feeds(integration, %{
          "pat-cal" => %{"delta_link" => nil, "bootstrapped_at" => "2030-05-20T00:00:00Z"}
        })

      assert :ok = SyncCycle.run(integration)

      assert {:ok, %{calendar_sync_status: :externally_modified}} =
               MeetingQueries.get_meeting(meeting.id)
    end
  end

  describe "a calendar deselected since its last sync" do
    test "loses its rows and its delta link, and the others keep theirs" do
      graph(%{
        {:link, "pat-1"} => page([], "pat-1")
      })

      calendar_list =
        Enum.map(@calendar_list, fn
          %{"id" => "own-projects"} = projects -> Map.put(projects, "selected", false)
          calendar -> calendar
        end)

      linked = fn token ->
        %{
          "delta_link" => "#{@graph}/me/calendarView/delta?$deltatoken=#{token}",
          "bootstrapped_at" => DateTime.to_iso8601(DateTime.utc_now(:second))
        }
      end

      integration =
        outlook(
          calendar_list: calendar_list,
          graph_calendar_feeds: %{
            "own-projects" => linked.("proj-1"),
            "pat-cal" => linked.("pat-1")
          }
        )

      for {id, calendar} <- [{"proj-1", "own-projects"}, {"pat-1", "pat-cal"}] do
        insert(:provider_calendar_event,
          calendar_integration: integration,
          provider: "outlook",
          provider_calendar_id: calendar,
          provider_event_id: id,
          uid: "ical-" <> id,
          summary: id,
          start_at: ~U[2030-06-04 11:00:00Z],
          end_at: ~U[2030-06-04 12:00:00Z]
        )
      end

      assert :ok = SyncCycle.run(integration)

      assert ProviderCalendarEventQueries.get_by_uid(integration.id, "ical-proj-1") ==
               {:error, :not_found}

      assert {:ok, _kept} = ProviderCalendarEventQueries.get_by_uid(integration.id, "ical-pat-1")
      assert Map.keys(reload(integration).graph_calendar_feeds) == ["pat-cal"]
    end
  end

  describe "a calendar whose read is refused" do
    test "is left unread without failing the account's sync" do
      graph(%{
        {:start, "own-projects"} =>
          page(
            [event("proj-1", "Roadmap", "2030-06-03T09:00:00", "2030-06-03T10:00:00")],
            "proj-1"
          ),
        {:start, "pat-cal"} => forbidden()
      })

      integration = outlook()

      assert :ok = SyncCycle.run(integration)

      assert grid(integration) == %{"Roadmap" => "own-projects"}

      # Never read, so its first read that succeeds stays silent.
      loaded = reload(integration)
      refute CalendarFeed.cached?(loaded, "pat-cal")
      assert CalendarFeed.first_read?(loaded, {:calendar, "pat-cal"})
    end
  end

  defp outlook_feeds(integration, feeds) do
    integration
    |> Changeset.change(graph_calendar_feeds: feeds)
    |> Repo.update!()
    |> reload()
  end
end
