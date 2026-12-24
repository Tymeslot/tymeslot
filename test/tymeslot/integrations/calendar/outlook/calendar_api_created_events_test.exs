defmodule Tymeslot.Integrations.Calendar.Outlook.CalendarAPICreatedEventsTest do
  @moduledoc """
  The mark an Outlook create puts on its event, and the search for the event
  by it. Graph documents the filter for the mailbox as a whole and not for a
  single calendar, which may refuse it, and what comes back is judged again.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.TymeslotFingerprint
  alias Tymeslot.Security.Encryption

  setup :verify_on_exit!

  setup do
    integration =
      insert(:calendar_integration,
        user: insert(:user),
        provider: "outlook",
        access_token_encrypted: Encryption.encrypt("valid_token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      )

    %{integration: integration}
  end

  test "a create marks its event with a digest of its key, beside the fingerprint", ctx do
    assert [fingerprint, mark] = created_properties(ctx.integration, %{creation_key: "meeting:1"})

    assert fingerprint["value"] == "tymeslot"
    assert mark == property("meeting:1")
    refute mark["value"] =~ "meeting"
  end

  test "a create without a key leaves no mark", ctx do
    assert [%{"value" => "tymeslot"}] = created_properties(ctx.integration, %{})
  end

  test "only events that carry the mark are found, whatever the filter let through", ctx do
    stub_graph(fn "/v1.0/me/events", query ->
      id = TymeslotFingerprint.creation_property_id()
      mark = TymeslotFingerprint.creation_mark("meeting:1")

      assert query["$filter"] ==
               "singleValueExtendedProperties/Any(ep: ep/id eq '#{id}' and ep/value eq '#{mark}')"

      assert query["$expand"] == "singleValueExtendedProperties($filter=id eq '#{id}')"

      json(200, %{
        "value" => [marked("ours", 1), marked("another", 2), %{"id" => "the-hosts-own"}]
      })
    end)

    assert {:ok, [%{"id" => "ours"}]} =
             CalendarAPI.find_created_events(ctx.integration, "meeting:1")
  end

  test "an event the mailbox does not show is looked for in each calendar", ctx do
    stub_graph(fn
      "/v1.0/me/events", _query ->
        json(200, %{"value" => []})

      "/v1.0/me/calendars", _query ->
        json(200, %{
          "value" => [
            %{"id" => "refuses", "canEdit" => true},
            %{"id" => "cal-1", "canEdit" => true}
          ]
        })

      "/v1.0/me/calendars/refuses/events", _query ->
        json(400, %{"error" => %{"code" => "ErrorInvalidRestriction"}})

      "/v1.0/me/calendars/cal-1/events", _query ->
        json(200, %{"value" => [marked("ours", 1)]})
    end)

    assert {:ok, [%{"id" => "ours", "calendarId" => "cal-1"}]} =
             CalendarAPI.find_created_events(ctx.integration, "meeting:1")
  end

  defp stub_graph(answer) do
    stub(Tymeslot.HTTPClientMock, :request, fn :get, url, _body, _headers, _opts ->
      uri = URI.parse(url)
      answer.(uri.path, URI.decode_query(uri.query || ""))
    end)
  end

  defp marked(id, key),
    do: %{"id" => id, "singleValueExtendedProperties" => [property("meeting:#{key}")]}

  defp created_properties(integration, extra) do
    test_pid = self()

    expect(Tymeslot.HTTPClientMock, :request, fn :post, _url, body, _headers, _opts ->
      send(test_pid, {:sent, Jason.decode!(body)})
      json(201, %{"id" => "event-1"})
    end)

    now = DateTime.utc_now()

    assert {:ok, _created} =
             CalendarAPI.create_event(
               integration,
               Map.merge(
                 %{
                   summary: "Consultation",
                   start_time: now,
                   end_time: DateTime.add(now, 1800),
                   timezone: "UTC"
                 },
                 extra
               )
             )

    assert_received {:sent, sent}
    sent["singleValueExtendedProperties"]
  end

  defp property(creation_key) do
    %{
      "id" => TymeslotFingerprint.creation_property_id(),
      "value" => TymeslotFingerprint.creation_mark(creation_key)
    }
  end

  defp json(status, body), do: {:ok, %Req.Response{status: status, body: Jason.encode!(body)}}
end
