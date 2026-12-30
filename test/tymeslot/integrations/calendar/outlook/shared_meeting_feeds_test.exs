defmodule Tymeslot.Integrations.Calendar.Outlook.SharedMeetingFeedsTest do
  @moduledoc """
  One meeting in several of an Outlook account's feeds, down to HTTP: the
  host's own copy and the copies in the calendars Pat and Jo share with the
  account carry the meeting's iCalendar UID, so they share one cached row.
  The row stays the copy of the feed with precedence, whichever feed reads
  or removes its copy, and a calendar deselected or a copy removed never
  takes away the row another selected feed still holds.

  Only the HTTP client is stubbed, with Graph as this account sees it.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration
  @moduletag sync: :mox_global

  import Mox

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.SyncCycle
  alias Tymeslot.Integrations.Calendar.Outlook.UncachedCalendars
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.SyncOutlookCalendarWorker

  # The circuit breaker runs the reads in its own process.
  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub_with(OutlookCalendarAPIMock, OutlookCalendarAPI)
    :ok
  end

  @graph "https://graph.microsoft.com/v1.0"
  @uid "ical-standup"

  @calendar_list [
    %{"id" => "own-default", "name" => "Calendar", "primary" => true, "selected" => true},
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
      "selected" => true,
      "owner_name" => "Jo",
      "owner_address" => "jo@example.com"
    }
  ]

  defp outlook do
    inserted =
      insert(:calendar_integration,
        provider: "outlook",
        provider_account_email: "host@example.com",
        oauth_scope: "Calendars.ReadWrite Calendars.ReadWrite.Shared",
        access_token_encrypted: Encryption.encrypt("valid_token"),
        refresh_token_encrypted: Encryption.encrypt("refresh_token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600),
        calendar_list: @calendar_list,
        graph_delta_link: link("d0"),
        last_full_sync_at: DateTime.utc_now(:second)
      )

    reload(inserted)
  end

  defp reload(integration) do
    {:ok, loaded} = CalendarIntegrationQueries.get(integration.id)
    loaded
  end

  defp link(token), do: "#{@graph}/me/calendarView/delta?$deltatoken=#{token}"

  # Graph as this account sees it, recording every request: `feeds` maps a
  # delta link's token (`{:link, token}`) or a calendar's first delta read
  # (`{:start, calendar_id}`) to its answer, or to a function answering it
  # (for something to happen while Graph is read), and `events` an event path to
  # the event, or the answer Graph gives for it. Anything else is not found.
  defp graph(feeds, events \\ %{}) do
    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :request, fn :get, url, _body, _headers, _opts ->
      send(test_pid, {:graph, url})
      %URI{path: "/v1.0" <> path, query: query} = URI.parse(url)
      token = query && URI.decode_query(query)["$deltatoken"]

      cond do
        token ->
          feeds |> Map.fetch!({:link, token}) |> answer()

        String.ends_with?(path, "/calendarView/delta") ->
          feeds |> Map.fetch!({:start, path |> String.split("/") |> Enum.at(3)}) |> answer()

        true ->
          case Map.fetch(events, path) do
            {:ok, {:ok, %Req.Response{}} = answer} -> answer
            {:ok, event} -> {:ok, %Req.Response{status: 200, body: Jason.encode!(event)}}
            :error -> refusal(404, "ErrorItemNotFound")
          end
      end
    end)
  end

  defp answer(fun) when is_function(fun, 0), do: fun.()
  defp answer(response), do: response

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
         body: Jason.encode!(%{"value" => events, "@odata.deltaLink" => link(token)})
       }}

  defp refusal(status, code),
    do:
      {:ok,
       %Req.Response{
         status: status,
         body: Jason.encode!(%{"error" => %{"code" => code, "message" => "Refused."}})
       }}

  # A copy of the stand-up: each attendee's is an event of its own, with the
  # meeting's UID.
  defp copy(id, subject \\ "Stand-up"),
    do: %{
      "id" => id,
      "iCalUId" => @uid,
      "type" => "singleInstance",
      "subject" => subject,
      "showAs" => "busy",
      "isAllDay" => false,
      "isCancelled" => false,
      "start" => %{"dateTime" => "2030-06-03T09:00:00.0000000", "timeZone" => "UTC"},
      "end" => %{"dateTime" => "2030-06-03T09:30:00.0000000", "timeZone" => "UTC"}
    }

  defp removed(id), do: %{"id" => id, "@removed" => %{"reason" => "deleted"}}

  # The weeks a weekly meeting falls in the read window.
  @weeks 1..30

  # The weekly meeting's occurrence in `owner`'s calendar in `week`: Graph
  # gives each occurrence a UID of its own, so each is a row.
  defp occurrence(owner, week, subject \\ "Weekly") do
    start = Date.add(~D[2030-06-03], 7 * (week - 1))

    %{
      "id" => "#{owner}-weekly-#{week}",
      "iCalUId" => "ical-weekly-#{week}",
      "type" => "occurrence",
      "seriesMasterId" => "#{owner}-weekly",
      "subject" => subject,
      "showAs" => "busy",
      "isAllDay" => false,
      "isCancelled" => false,
      "start" => %{"dateTime" => "#{start}T09:00:00.0000000", "timeZone" => "UTC"},
      "end" => %{"dateTime" => "#{start}T09:30:00.0000000", "timeZone" => "UTC"}
    }
  end

  defp row(integration) do
    case ProviderCalendarEventQueries.get_by_uid(integration.id, @uid) do
      {:ok, row} -> {row.provider_calendar_id, row.provider_event_id, row.summary}
      {:error, :not_found} -> nil
    end
  end

  defp sync(integration) do
    assert :ok = integration |> reload() |> SyncCycle.run()
  end

  # The first sync of an account invited to the stand-up that Pat attends too.
  defp first_sync(integration) do
    graph(%{
      {:link, "d0"} => page([copy("host-standup")], "d1"),
      {:start, "pat-cal"} => page([copy("pat-standup")], "p1"),
      {:start, "jo-cal"} => page([], "j1")
    })

    sync(integration)
  end

  describe "a meeting the host and a colleague both attend" do
    test "keeps the host's own copy, filed under the host's calendar" do
      integration = outlook()
      first_sync(integration)

      assert row(integration) == {"own-default", "host-standup", "Stand-up"}
    end

    test "keeps the host's copy when the colleague's copy changes" do
      integration = outlook()
      first_sync(integration)

      graph(%{
        {:link, "d1"} => page([], "d2"),
        {:link, "p1"} => page([copy("pat-standup", "Stand-up (Pat's notes)")], "p2"),
        {:link, "j1"} => page([], "j2")
      })

      sync(integration)

      assert row(integration) == {"own-default", "host-standup", "Stand-up"}
    end

    test "takes the row from the colleague's calendar once the host is invited" do
      integration = outlook()

      graph(%{
        {:link, "d0"} => page([], "d1"),
        {:start, "pat-cal"} => page([copy("pat-standup")], "p1"),
        {:start, "jo-cal"} => page([], "j1")
      })

      sync(integration)
      assert row(integration) == {"pat-cal", "pat-standup", "Stand-up"}

      graph(%{
        {:link, "d1"} => page([copy("host-standup")], "d2"),
        {:link, "p1"} => page([copy("pat-standup")], "p2"),
        {:link, "j1"} => page([], "j2")
      })

      sync(integration)
      assert row(integration) == {"own-default", "host-standup", "Stand-up"}
    end

    # Pat's feed lists an unchanged date without the UID that tells it is the
    # host's meeting too.
    test "shows a date once when the colleague's copy of it turns out to be the same meeting" do
      integration = outlook()

      unchanged =
        "pat-standup"
        |> copy()
        |> Map.take(["id", "start", "end"])
        |> Map.merge(%{"type" => "occurrence", "seriesMasterId" => "pat-series"})

      graph(%{
        {:link, "d0"} => page([copy("host-standup")], "d1"),
        {:start, "pat-cal"} => page([unchanged], "p1"),
        {:start, "jo-cal"} => page([], "j1")
      })

      sync(integration)

      graph(%{
        {:link, "d1"} => page([], "d2"),
        {:link, "p1"} => page([copy("pat-standup", "Stand-up (moved)")], "p2"),
        {:link, "j1"} => page([], "j2")
      })

      sync(integration)

      assert row(integration) == {"own-default", "host-standup", "Stand-up"}

      assert {:error, :not_found} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "pat-standup")
    end

    test "keeps the host's row when the colleague removes their copy" do
      integration = outlook()
      first_sync(integration)

      graph(%{
        {:link, "d1"} => page([], "d2"),
        {:link, "p1"} => page([removed("pat-standup")], "p2"),
        {:link, "j1"} => page([], "j2")
      })

      sync(integration)

      assert row(integration) == {"own-default", "host-standup", "Stand-up"}
    end

    test "hands the row to the colleague's copy when the host removes theirs" do
      integration = outlook()
      first_sync(integration)

      graph(
        %{
          {:link, "d1"} => page([removed("host-standup")], "d2"),
          {:link, "p1"} => page([], "p2"),
          {:link, "j1"} => page([], "j2")
        },
        %{"/me/calendars/pat-cal/events/pat-standup" => copy("pat-standup", "Pat's stand-up")}
      )

      sync(integration)

      assert row(integration) == {"pat-cal", "pat-standup", "Pat's stand-up"}
    end

    test "tries the next colleague's copy when the first one is gone" do
      integration = outlook()

      graph(%{
        {:link, "d0"} => page([copy("host-standup")], "d1"),
        {:start, "pat-cal"} => page([copy("pat-standup")], "p1"),
        {:start, "jo-cal"} => page([copy("jo-standup")], "j1")
      })

      sync(integration)

      graph(
        %{
          {:link, "d1"} => page([removed("host-standup")], "d2"),
          {:link, "p1"} => page([], "p2"),
          {:link, "j1"} => page([], "j2")
        },
        %{"/me/calendars/jo-cal/events/jo-standup" => copy("jo-standup", "Jo's stand-up")}
      )

      sync(integration)

      assert row(integration) == {"jo-cal", "jo-standup", "Jo's stand-up"}
    end

    test "keeps the row, filed as the colleague's copy, when that copy cannot be read for now" do
      integration = outlook()
      first_sync(integration)

      graph(
        %{
          {:link, "d1"} => page([removed("host-standup")], "d2"),
          {:link, "p1"} => page([], "p2"),
          {:link, "j1"} => page([], "j2")
        },
        %{"/me/calendars/pat-cal/events/pat-standup" => refusal(503, "ServiceUnavailable")}
      )

      sync(integration)

      assert row(integration) == {"pat-cal", "pat-standup", "Stand-up"}

      # Pat's removal of the copy the row now is still reaches it.
      graph(%{
        {:link, "d2"} => page([], "d3"),
        {:link, "p2"} => page([removed("pat-standup")], "p3"),
        {:link, "j2"} => page([], "j3")
      })

      sync(integration)
      assert row(integration) == nil
    end

    test "deletes the row once no selected calendar holds a copy" do
      integration = outlook()
      first_sync(integration)

      graph(%{
        {:link, "d1"} => page([removed("host-standup")], "d2"),
        {:link, "p1"} => page([removed("pat-standup")], "p2"),
        {:link, "j1"} => page([], "j2")
      })

      sync(integration)

      assert row(integration) == nil
    end

    test "keeps the host's row when the colleague's calendar is deselected" do
      integration = outlook()
      first_sync(integration)

      integration
      |> reload()
      |> Changeset.change(calendar_list: deselect(@calendar_list, "pat-cal"))
      |> Repo.update!()

      graph(%{{:link, "d1"} => page([], "d2"), {:link, "j1"} => page([], "j2")})
      sync(integration)

      assert row(integration) == {"own-default", "host-standup", "Stand-up"}
    end
  end

  describe "a weekly meeting the host and a colleague both attend" do
    test "is handed to the colleague's copies with a bounded number of reads when the host removes theirs" do
      integration = outlook()

      graph(%{
        {:link, "d0"} => page(Enum.map(@weeks, &occurrence("host", &1)), "d1"),
        {:start, "pat-cal"} => page(Enum.map(@weeks, &occurrence("pat", &1)), "p1"),
        {:start, "jo-cal"} => page([], "j1")
      })

      sync(integration)

      graph(
        %{
          {:link, "d1"} => page(Enum.map(@weeks, &removed("host-weekly-#{&1}")), "d2"),
          {:link, "p1"} => page([], "p2"),
          {:link, "j1"} => page([], "j2")
        },
        Map.new(@weeks, fn week ->
          {"/me/calendars/pat-cal/events/pat-weekly-#{week}",
           occurrence("pat", week, "Weekly (Pat)")}
        end)
      )

      sync(integration)

      assert Enum.count(requested(), &(&1 =~ "/events/pat-weekly-")) == 20

      rows =
        for week <- @weeks,
            {:ok, row} =
              ProviderCalendarEventQueries.get_by_uid(integration.id, "ical-weekly-#{week}"),
            do: {row.provider_calendar_id, row.provider_event_id, row.summary}

      # Every occurrence is Pat's copy now; those read again show it.
      assert Enum.reject(rows, &match?({"pat-cal", "pat-weekly-" <> _week, _summary}, &1)) == []
      assert Enum.count(rows, &match?({_calendar, _id, "Weekly (Pat)"}, &1)) == 20
      assert Enum.count(rows, &match?({_calendar, _id, "Weekly"}, &1)) == 10

      assert reload(integration).graph_calendar_feeds["pat-cal"]["yielded"] == %{}
    end
  end

  describe "a meeting two colleagues attend" do
    setup do
      integration = outlook()

      graph(%{
        {:link, "d0"} => page([], "d1"),
        {:start, "pat-cal"} => page([copy("pat-standup")], "p1"),
        {:start, "jo-cal"} => page([copy("jo-standup")], "j1")
      })

      sync(integration)
      %{integration: integration}
    end

    test "stays with the calendar that read it first", %{integration: integration} do
      assert row(integration) == {"pat-cal", "pat-standup", "Stand-up"}

      graph(%{
        {:link, "d1"} => page([], "d2"),
        {:link, "p1"} => page([], "p2"),
        {:link, "j1"} => page([copy("jo-standup", "Jo's stand-up")], "j2")
      })

      sync(integration)
      assert row(integration) == {"pat-cal", "pat-standup", "Stand-up"}
    end

    test "is handed to the other's copy when its calendar is deselected", %{
      integration: integration
    } do
      integration
      |> reload()
      |> Changeset.change(calendar_list: deselect(@calendar_list, "pat-cal"))
      |> Repo.update!()

      graph(
        %{{:link, "d1"} => page([], "d2"), {:link, "j1"} => page([], "j2")},
        %{"/me/calendars/jo-cal/events/jo-standup" => copy("jo-standup", "Jo's stand-up")}
      )

      sync(integration)

      assert row(integration) == {"jo-cal", "jo-standup", "Jo's stand-up"}
    end
  end

  describe "a change notification for the host's copy" do
    test "takes the row from a calendar another person shares" do
      integration = outlook()

      graph(%{
        {:link, "d0"} => page([], "d1"),
        {:start, "pat-cal"} => page([copy("pat-standup")], "p1"),
        {:start, "jo-cal"} => page([], "j1")
      })

      sync(integration)

      graph(%{}, %{"/me/events/host-standup" => copy("host-standup")})

      assert :ok =
               perform_job(SyncOutlookCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "graph_resource_id" => "host-standup"
               })

      assert row(integration) == {"own-default", "host-standup", "Stand-up"}

      # Pat's copy is still Pat's: the host removing theirs hands it back.
      graph(
        %{
          {:link, "d1"} => page([removed("host-standup")], "d2"),
          {:link, "p1"} => page([], "p2"),
          {:link, "j1"} => page([], "j2")
        },
        %{"/me/calendars/pat-cal/events/pat-standup" => copy("pat-standup")}
      )

      sync(integration)
      assert row(integration) == {"pat-cal", "pat-standup", "Stand-up"}
    end
  end

  describe "a calendar whose delta read Graph refuses" do
    setup do
      LogCapture.attach(scope: :test)
      :ok
    end

    for {status, code} <- [{501, "NotImplemented"}, {400, "ErrorInvalidRequest"}] do
      test "is read once a sync, logged once, and read live meanwhile (#{status})" do
        integration = outlook()

        graph(%{
          {:link, "d0"} => page([], "d1"),
          {:start, "pat-cal"} => refusal(unquote(status), unquote(code)),
          {:start, "jo-cal"} => page([], "j1")
        })

        sync(integration)

        assert pat_reads() == 1
        assert [failure] = feed_logs()
        assert LogCapture.dump(failure) =~ "HTTP #{unquote(status)} #{unquote(code)}"
        assert "pat-cal" in uncached(integration)

        graph(%{
          {:link, "d1"} => page([], "d2"),
          {:start, "pat-cal"} => refusal(unquote(status), unquote(code)),
          {:link, "j1"} => page([], "j2")
        })

        sync(integration)
        assert pat_reads() == 1
        assert length(feed_logs()) == 1
      end
    end

    for {status, code} <- [{404, "ErrorItemNotFound"}, {403, "ErrorAccessDenied"}] do
      test "logs what Graph answered when a delta read fails (#{status})" do
        integration = outlook()
        first_sync(integration)
        LogCapture.drain()

        graph(%{
          {:link, "d1"} => page([], "d2"),
          {:link, "p1"} => refusal(unquote(status), unquote(code)),
          {:link, "j1"} => page([], "j2")
        })

        sync(integration)

        assert [failure] =
                 Enum.filter(
                   feed_logs(),
                   &(LogCapture.dump(&1) =~ "Outlook calendar feed failed")
                 )

        assert LogCapture.dump(failure) =~ "HTTP #{unquote(status)} #{unquote(code)}"
      end
    end

    test "is read live from a refused delta read until a read succeeds" do
      integration = outlook()
      first_sync(integration)
      requested()
      refute "pat-cal" in uncached(integration)

      graph(%{
        {:link, "d1"} => page([], "d2"),
        {:link, "p1"} => refusal(501, "NotImplemented"),
        {:link, "j1"} => page([], "j2")
      })

      sync(integration)
      assert pat_reads() == 1
      assert "pat-cal" in uncached(integration)

      graph(%{
        {:link, "d2"} => page([], "d3"),
        {:link, "p1"} => page([], "p2"),
        {:link, "j2"} => page([], "j3")
      })

      sync(integration)
      refute "pat-cal" in uncached(integration)
    end
  end

  describe "a calendar deselected and dropped while its first read is under way" do
    test "is read afresh, silently, once selected again" do
      integration = outlook()

      # The owner deselects Pat's calendar, and another sync drops its feed,
      # while this sync is still reading it for the first time.
      graph(%{
        {:link, "d0"} => page([], "d1"),
        {:start, "pat-cal"} => fn ->
          deselected =
            integration
            |> reload()
            |> Changeset.change(calendar_list: deselect(@calendar_list, "pat-cal"))
            |> Repo.update!()

          CalendarIntegrationWebhookQueries.drop_calendar_feeds(deselected, ["pat-cal"])
          page([copy("pat-standup")], "p1")
        end,
        {:start, "jo-cal"} => page([], "j1")
      })

      sync(integration)

      reloaded = reload(integration)
      assert CalendarFeed.link(reloaded, {:calendar, "pat-cal"}) == nil
      assert CalendarFeed.first_read?(reloaded, {:calendar, "pat-cal"})
    end
  end

  describe "a calendar dropped while its delta read is under way" do
    test "is read afresh, silently, rather than from the link that read ended with" do
      integration = outlook()
      first_sync(integration)

      graph(%{
        {:link, "d1"} => page([], "d2"),
        {:link, "p1"} => fn ->
          CalendarIntegrationWebhookQueries.drop_calendar_feeds(integration, ["pat-cal"])
          page([], "p2")
        end,
        {:link, "j1"} => page([], "j2")
      })

      sync(integration)

      reloaded = reload(integration)
      assert CalendarFeed.link(reloaded, {:calendar, "pat-cal"}) == nil
      assert CalendarFeed.first_read?(reloaded, {:calendar, "pat-cal"})
    end
  end

  defp deselect(calendar_list, calendar_id) do
    Enum.map(calendar_list, fn
      %{"id" => ^calendar_id} = calendar -> Map.put(calendar, "selected", false)
      calendar -> calendar
    end)
  end

  # Of its feed, not the listing the booking page would be given.
  defp pat_reads,
    do: Enum.count(requested(), &(&1 =~ "pat-cal/calendarView/delta" or &1 =~ "deltatoken=p"))

  defp feed_logs do
    for %{level: level} = event <- LogCapture.drain(),
        level in [:warning, :error],
        do: event
  end

  defp uncached(integration),
    do: integration |> reload() |> UncachedCalendars.calendars() |> Enum.map(& &1.id)
end
