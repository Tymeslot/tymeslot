defmodule Tymeslot.Integrations.Calendar.CalDAV.TierDetector do
  @moduledoc """
  Probes a CalDAV server to determine which sync extension it supports.

  Returns `{:ok, 1 | 2 | 3}` where:

  - **1** – Server supports `DAV:sync-token` (RFC 6578 delta sync)
  - **2** – Server supports `cs:getctag` (Apple/Sabre CTag extension)
  - **3** – Fallback: no extensions detected

  A probe the server did not answer (a timeout, a connection failure, a 502,
  503 or 504, a rate limit, or the host's open circuit breaker) is
  `{:error, reason}` rather than a fallback tier: nothing was learnt about the
  server, so there is no tier to store. A 500 is an answer, as it is for
  `Errors.unsupported_request?/1`: some servers give one to every request that
  names an extension they lack, and would otherwise be probed every cycle.

  The probe asks the first calendar that does not answer 403. The tier is the
  whole integration's, so one calendar whose share was withdrawn must neither
  end the sync of the others nor cost them their delta.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.Breaker
  alias Tymeslot.Integrations.Calendar.CalDAV.Http, as: CalDAVHttp
  alias Tymeslot.Integrations.Calendar.CalDAV.UrlBuilder
  alias Tymeslot.Integrations.Calendar.CalDAV.XmlHandler

  @unanswered [:timeout, :network_error, :service_unavailable, :rate_limited, :circuit_open]

  @type unanswered ::
          :timeout | :network_error | :service_unavailable | :rate_limited | :circuit_open

  @doc """
  Probes the server and returns `{:ok, tier}` or `{:error, reason}`,
  `{:error, :forbidden}` only when every calendar path refuses the probe.

  When no calendar path is configured, defaults to Tier 3 without making any
  HTTP requests.
  """
  @spec detect(integration :: map(), client :: map()) ::
          {:ok, 1 | 2 | 3} | {:error, :unauthorized | :forbidden | unanswered()}
  def detect(integration, client) do
    probe_paths(client, &probe_sync_token(integration, &1, client))
  end

  @doc false
  @spec xml_contains_sync_token?(binary() | any()) :: boolean()
  def xml_contains_sync_token?(xml_body) when is_binary(xml_body) do
    Regex.match?(~r/<[^>]*sync-token[^>]*>/i, xml_body) or
      Regex.match?(~r/<[^>]*sync-collection[^>]*>/i, xml_body)
  end

  def xml_contains_sync_token?(_other), do: false

  @doc false
  @spec xml_contains_ctag?(binary() | any()) :: boolean()
  def xml_contains_ctag?(xml_body) when is_binary(xml_body) do
    String.contains?(xml_body, "getctag")
  end

  def xml_contains_ctag?(_other), do: false

  @doc """
  Picks the best tier for a server that cannot serve `sync-collection`, even
  though its property list said it could.

  Costs the one CTag PROPFIND that `detect/2` would have made anyway had the
  advertisement been absent, and answers 2 when the server supports `getctag`
  and 3 otherwise. Worth asking rather than dropping straight to 3: tier 2
  skips the event fetch entirely while the calendar is unchanged, and a server
  being demoted here is one already struggling to answer.
  """
  @spec detect_without_sync_collection(struct(), map()) ::
          {:ok, 2 | 3} | {:error, unanswered()}
  def detect_without_sync_collection(_integration, client) do
    client
    |> probe_paths(&probe_ctag(&1, client))
    |> tier_without_ctag()
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # The answer of the first path that gives one other than 403.
  defp probe_paths(client, probe) do
    client
    |> Map.get(:calendar_paths, [])
    |> Enum.reduce_while({:ok, 3}, fn path, _refusals ->
      case probe.(UrlBuilder.build_calendar_url(client.base_url, path)) do
        {:error, :forbidden} = refused -> {:cont, refused}
        answer -> {:halt, answer}
      end
    end)
  end

  # Only the property was refused, which leaves the full fetch.
  defp tier_without_ctag({:error, :forbidden}), do: {:ok, 3}
  defp tier_without_ctag(answer), do: answer

  defp probe_sync_token(integration, calendar_url, client) do
    body = XmlHandler.build_propfind_request(properties: [:supported_report_set, :sync_token])

    response =
      Breaker.run(client, [quiet: true], fn ->
        CalDAVHttp.propfind(calendar_url, client.username, client.password,
          body: body,
          depth: "0"
        )
      end)

    case response do
      {:ok, %Req.Response{body: xml}} ->
        determine_tier_from_response(xml, calendar_url, client)

      {:error, reason} when reason in [:unauthorized, :forbidden | @unanswered] ->
        {:error, reason}

      {:error, reason} ->
        Logger.debug("CalDAV tier detection PROPFIND refused, defaulting to Tier 3",
          calendar_integration_id: integration.id,
          reason: LogFormat.reason(reason)
        )

        {:ok, 3}
    end
  end

  defp determine_tier_from_response(xml_body, calendar_url, client) do
    if xml_contains_sync_token?(xml_body) do
      {:ok, 1}
    else
      calendar_url |> probe_ctag(client) |> tier_without_ctag()
    end
  end

  defp probe_ctag(calendar_url, client) do
    response =
      Breaker.run(client, [quiet: true], fn ->
        CalDAVHttp.propfind_ctag(calendar_url, client.username, client.password)
      end)

    case response do
      {:ok, %Req.Response{body: ctag_xml}} ->
        if xml_contains_ctag?(ctag_xml), do: {:ok, 2}, else: {:ok, 3}

      {:error, reason} when reason in [:forbidden | @unanswered] ->
        {:error, reason}

      {:error, _reason} ->
        {:ok, 3}
    end
  end
end
