defmodule Tymeslot.Integrations.Shared.OAuth.ClientRefusalTest do
  @moduledoc """
  A provider refusing this deployment's own OAuth app is the operator's to
  fix, so each provider's refusal is recorded as one error, however many
  accounts meet it.
  """

  # async: false: ErrorTracker's `enabled` switch is global.
  use Tymeslot.DataCase, async: false

  @moduletag :integrations
  @moduletag sync: :app_env

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias ErrorTracker.Error
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Shared.OAuth.TokenEndpoint
  alias Tymeslot.Repo

  setup do
    with_config(:error_tracker, enabled: true)
    :ok
  end

  defp refuse(host, status, code) do
    stub(HTTPClientMock, :request, fn :post, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: status, body: Jason.encode!(%{"error" => code})}}
    end)

    assert {:error, {:http_error, ^status, _body}} =
             TokenEndpoint.refresh("https://#{host}/token", %{refresh_token: "rt"})
  end

  defp errors, do: Repo.all(from(e in Error, preload: :occurrences))

  test "each provider's refusals are one error naming its host, for the operator" do
    refuse("microsoft.example", 401, "invalid_client")
    refuse("microsoft.example", 401, "invalid_client")
    refuse("zoom.example", 400, "invalid_client")

    assert [microsoft, zoom] = Enum.sort_by(errors(), & &1.id)
    assert length(microsoft.occurrences) == 2
    assert [%{context: context}] = zoom.occurrences
    assert context["provider_host"] == "zoom.example"
    assert context["error_code"] == "invalid_client"
  end

  test "a refused grant or a provider's outage records nothing" do
    refuse("microsoft.example", 400, "invalid_grant")
    refuse("microsoft.example", 503, "temporarily_unavailable")

    assert errors() == []
  end
end
