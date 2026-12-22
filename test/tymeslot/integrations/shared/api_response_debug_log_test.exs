defmodule Tymeslot.Integrations.Shared.ApiResponseDebugLogTest do
  @moduledoc """
  The debug line that carries a provider's whole error body. Kept apart from
  `ApiResponseTest` because it lowers the Logger level, which is global.
  """

  use ExUnit.Case, async: false

  @moduletag :calendar
  @moduletag :integrations
  @moduletag sync: :logger

  alias Tymeslot.Integrations.Shared.ApiResponse
  alias Tymeslot.Test.LogCapture

  test "keeps the reason and domain of a Google scope error" do
    body =
      Jason.encode!(%{
        error: %{
          code: 403,
          message: "Request had insufficient authentication scopes.",
          details: [%{reason: "ACCESS_TOKEN_SCOPE_INSUFFICIENT", domain: "googleapis.com"}]
        }
      })

    LogCapture.attach(scope: :test, logger_level: :debug)

    ApiResponse.handle_tagged({:ok, %{status: 403, body: body}}, label: "Google Calendar")

    event = LogCapture.await_log("Provider API error body")
    assert Jason.decode!(event.meta.body) == Jason.decode!(body)
  end
end
