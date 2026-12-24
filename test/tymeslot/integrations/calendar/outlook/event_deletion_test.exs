defmodule Tymeslot.Integrations.Calendar.Outlook.EventDeletionTest do
  @moduledoc """
  Deleting an event Graph answers 404 for: done, for a caller that only wants
  it off the calendar, or `:not_found`, for one that must know whether it was
  there (`missing: :error`).
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.EventDeletion
  alias Tymeslot.Security.Encryption

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, outlook_calendar_api_module: CalendarAPI)

    stub(Tymeslot.HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 404, body: ""}}
    end)

    integration =
      insert(:calendar_integration,
        provider: "outlook",
        access_token_encrypted: Encryption.encrypt("valid_token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      )

    %{integration: integration}
  end

  test "counts as deleted", %{integration: integration} do
    assert :ok = EventDeletion.delete(integration, nil, "event123", [])
    assert :ok = EventDeletion.delete(integration, "primary", "event123", [])
  end

  # A list Graph has none of says nothing about the event a create may have
  # written.
  test "is not done with while the search for a lost create finds nothing to ask", %{
    integration: integration
  } do
    stub(Tymeslot.HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 404, body: ""}}
    end)

    assert {:error, :event_search_refused} =
             EventDeletion.delete(integration, nil, "event123", creation_key: "meeting:1")
  end

  for calendar_id <- ["primary", nil] do
    test "is :not_found when asked to say, with calendar #{inspect(calendar_id)}", %{
      integration: integration
    } do
      assert {:error, :not_found, _message} =
               EventDeletion.delete(integration, unquote(calendar_id), "event123",
                 missing: :error
               )
    end
  end
end
