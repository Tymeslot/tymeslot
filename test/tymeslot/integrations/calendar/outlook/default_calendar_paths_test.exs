defmodule Tymeslot.Integrations.Calendar.Outlook.DefaultCalendarPathsTest do
  # `"primary"` stands for the account's default calendar where no Graph id
  # is known; Graph has no calendar of that id, so every call naming it must
  # reach the default calendar under `/me` instead.
  use Tymeslot.DataCase, async: true
  @moduletag :integrations

  import Tymeslot.Factory
  import Mox

  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI
  alias Tymeslot.Security.Encryption

  setup :verify_on_exit!

  setup do
    integration =
      insert(:calendar_integration,
        provider: "outlook",
        access_token_encrypted: Encryption.encrypt("valid_token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      )

    %{integration: integration}
  end

  defp expect_path(method, path, response_body) do
    expect(Tymeslot.HTTPClientMock, :request, fn ^method, url, _body, _headers, _opts ->
      assert URI.parse(url).path == "/v1.0" <> path
      {:ok, %Req.Response{status: 200, body: Jason.encode!(response_body)}}
    end)
  end

  defp event_data do
    now = DateTime.utc_now()
    %{summary: "Standup", start_time: now, end_time: DateTime.add(now, 1800), timezone: "UTC"}
  end

  describe "the default calendar named \"primary\"" do
    test "list_events/4 reads its calendar view", %{integration: integration} do
      expect_path(:get, "/me/calendarView", %{"value" => []})
      now = DateTime.utc_now()

      assert {:ok, []} = CalendarAPI.list_events(integration, "primary", now, now)
    end

    test "insert_event/3 creates the event there", %{integration: integration} do
      expect_path(:post, "/me/events", %{"id" => "new-1"})

      assert {:ok, %{"id" => "new-1"}} =
               CalendarAPI.insert_event(integration, "primary", %{"subject" => "Standup"})
    end
  end

  describe "a calendar named by its Graph id" do
    test "list_events/4 reads that calendar's view", %{integration: integration} do
      expect_path(:get, "/me/calendars/cal-2/calendarView", %{"value" => []})
      now = DateTime.utc_now()

      assert {:ok, []} = CalendarAPI.list_events(integration, "cal-2", now, now)
    end

    test "create_event/3 creates the event in that calendar", %{integration: integration} do
      expect_path(:post, "/me/calendars/cal-2/events", %{"id" => "new-2"})

      assert {:ok, %{id: "new-2"}} = CalendarAPI.create_event(integration, "cal-2", event_data())
    end

    test "update_event/4 patches the event in that calendar", %{integration: integration} do
      expect_path(:patch, "/me/calendars/cal-2/events/evt-2", %{"id" => "evt-2"})

      assert {:ok, %{id: "evt-2"}} =
               CalendarAPI.update_event(integration, "cal-2", "evt-2", %{summary: "Moved"})
    end
  end
end
