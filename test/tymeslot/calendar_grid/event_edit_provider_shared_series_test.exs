defmodule Tymeslot.CalendarGrid.EventEditProviderSharedSeriesTest do
  @moduledoc """
  An edit of every occurrence, or of one and every following one, of an
  Outlook series in a calendar another person shares with the account, from
  the grid down to the wire.

  Graph does not find an event in another person's calendar by id from the
  account's own mailbox (`/me/events/{id}` answers 404 for it), so every
  request about the series goes through the shared calendar. Only the HTTP
  client is mocked, and every request is recorded in the order it was made.
  """
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookAPI
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Security.Encryption

  setup :verify_on_exit!

  @graph "https://graph.microsoft.com/v1.0"
  @series @graph <> "/me/calendars/pat-cal/events/master-1"

  @master %{
    "id" => "master-1",
    "iCalUId" => "040000008200E00074C5B7101A82E008",
    "type" => "seriesMaster",
    "subject" => "Weekly sync",
    "isAllDay" => false,
    "isOnlineMeeting" => false,
    "start" => %{"dateTime" => "2026-06-01T07:00:00.0000000", "timeZone" => "UTC"},
    "end" => %{"dateTime" => "2026-06-01T08:00:00.0000000", "timeZone" => "UTC"},
    "originalStartTimeZone" => "W. Europe Standard Time",
    "recurrence" => %{
      "pattern" => %{"type" => "weekly", "interval" => 1, "daysOfWeek" => ["monday"]},
      "range" => %{"type" => "numbered", "startDate" => "2026-06-01", "numberOfOccurrences" => 30}
    }
  }

  setup do
    with_scoped_config(:tymeslot, :calendar_module, Operations)
    with_scoped_config(:tymeslot, :outlook_calendar_api_module, OutlookAPI)

    user = insert(:user)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        provider_account_email: "host@example.com",
        oauth_scope: "Calendars.ReadWrite Calendars.ReadWrite.Shared",
        access_token_encrypted: Encryption.encrypt("valid_token"),
        refresh_token_encrypted: Encryption.encrypt("refresh_token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600),
        calendar_list: [
          %{"id" => "own-default", "name" => "Calendar", "primary" => true, "selected" => true},
          %{
            "id" => "pat-cal",
            "name" => "Calendar",
            "selected" => true,
            "owner_name" => "Pat Principal",
            "owner_address" => "pat@example.com"
          }
        ]
      )

    # The occurrence of Monday 2 November, as Pat's calendar's feed caches it.
    occurrence =
      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "outlook",
        provider_calendar_id: "pat-cal",
        summary: "Weekly sync",
        all_day: false,
        timezone: "Europe/Berlin",
        recurring_event_id: "master-1",
        provider_metadata: %{"type" => "occurrence"},
        sync_state: "synced",
        uid: "weekly_20261102T080000Z",
        provider_event_id: "master-1_20261102T080000Z",
        start_at: ~U[2026-11-02 08:00:00.000000Z],
        end_at: ~U[2026-11-02 09:00:00.000000Z]
      )

    %{user: user, occurrence: occurrence}
  end

  # Graph as the account sees it: the series and its tail through Pat's
  # calendar, nothing at all by id from its own mailbox.
  # The series' occurrence of 9 November was cancelled on its own, and the
  # tail's is found among its instances.
  defp serve(patch_status \\ 200) do
    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, _body, _headers, _opts ->
      send(test_pid, {:request, method, url})

      {status, reply} =
        cond do
          url =~ "/me/events/" ->
            {404, %{"error" => %{"code" => "ErrorItemNotFound"}}}

          url =~ "expand=exceptionOccurrences" ->
            {200, Map.put(@master, "cancelledOccurrences", ["OID.master-1.2026-11-09"])}

          url =~ "/instances" ->
            {200,
             %{"value" => [%{"id" => "tail-occ-2", "originalStart" => "2026-11-09T08:00:00Z"}]}}

          method == :post ->
            {201, %{"id" => "tail-1", "iCalUId" => "tail-uid"}}

          method == :patch ->
            {patch_status, if(patch_status == 200, do: @master, else: %{})}

          method == :delete ->
            {204, nil}

          true ->
            {200, @master}
        end

      body = if reply, do: Jason.encode!(reply), else: ""
      {:ok, %Req.Response{status: status, body: body}}
    end)
  end

  defp requests do
    receive do
      {:request, method, url} -> [{method, url |> String.split("?") |> hd()} | requests()]
    after
      0 -> []
    end
  end

  defp an_hour_later,
    do: %{start_at: ~U[2026-11-02 09:00:00.000000Z], end_at: ~U[2026-11-02 10:00:00.000000Z]}

  test "an edit of every occurrence patches the master through the shared calendar", %{
    user: user,
    occurrence: occurrence
  } do
    serve()

    assert {:ok, _updated} =
             Changes.update_event(user.id, occurrence, an_hour_later(), recurrence_scope: :all)

    assert requests() == [{:get, @series}, {:patch, @series}]
  end

  test "a split creates the tail in the shared calendar and ends the master there", %{
    user: user,
    occurrence: occurrence
  } do
    serve()

    assert {:ok, _updated} =
             Changes.update_event(user.id, occurrence, %{summary: "Standup"},
               recurrence_scope: :following
             )

    assert Enum.take(requests(), 5) == [
             {:get, @series},
             {:get, @series},
             {:get, @series},
             {:post, @graph <> "/me/calendars/pat-cal/events"},
             {:patch, @series}
           ]
  end

  test "a split carries a cancelled occurrence to the tail through the shared calendar", %{
    user: user,
    occurrence: occurrence
  } do
    serve()

    assert {:ok, _updated} =
             Changes.update_event(user.id, occurrence, %{summary: "Standup"},
               recurrence_scope: :following
             )

    assert Enum.take(requests(), -2) == [
             {:get, @graph <> "/me/calendars/pat-cal/events/tail-1/instances"},
             {:delete, @graph <> "/me/calendars/pat-cal/events/tail-occ-2"}
           ]
  end

  test "a split whose master cannot be ended deletes the tail from the shared calendar", %{
    user: user,
    occurrence: occurrence
  } do
    serve(500)

    assert {:error, %{retry: :not_queued}} =
             Changes.update_event(user.id, occurrence, %{summary: "Standup"},
               recurrence_scope: :following
             )

    assert List.last(requests()) == {:delete, @graph <> "/me/calendars/pat-cal/events/tail-1"}
  end
end
