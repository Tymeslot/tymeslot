defmodule Tymeslot.Integrations.Video.Providers.TeamsProvider.MovedEvent do
  @moduledoc """
  Finds the calendar event of a Teams meeting whose Graph id is no longer
  known.

  Graph gives an event another id when it moves to another calendar, so a 404
  for the id does not say that the meeting is gone: its owner may have filed
  it elsewhere, with its join link working as before. The iCalendar UID goes
  with the event, and is what it is looked for by, in every calendar of the
  mailbox the account can write to.

  Only a search that every calendar answered says the event is gone. An event
  its owner cancelled counts as gone too.
  """

  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Integrations.Calendar.HTTP
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarOwner
  alias Tymeslot.Integrations.Calendar.Outlook.Paging

  # A mailbox may hold many calendars, each asked on its own. The search stops
  # after this long, to be tried again.
  @search_ms 30_000

  # The errors that say Graph could not answer now, by the names
  # `BreakerOutcome` and the video workers' error policy know them.
  @passing [:rate_limited, :server_error, :network_error, :timeout, :malformed_response]

  @typedoc "Where an event is: its calendar's id and its own."
  @type address :: %{calendar_id: String.t(), event_id: String.t()}

  @doc """
  The event with the iCalendar UID `ical_uid`.

    * `{:error, :meeting_not_found}`: no calendar holds it;
    * `{:error, :meeting_unaccounted_for}`: it cannot be said whether it
      exists, for want of a UID to look for, or because a calendar shared
      with the account, which may hold it, refuses to be read;
    * any other error: the search failed, and may be tried again.
  """
  @spec find(String.t(), String.t() | nil) :: {:ok, address()} | {:error, term()}
  def find(_token, ical_uid) when ical_uid in [nil, ""], do: {:error, :meeting_unaccounted_for}

  def find(token, ical_uid) do
    deadline = System.monotonic_time(:millisecond) + @search_ms

    case Paging.list_all(token, "/me/calendars", %{
           "$select" => "id,canEdit,isDefaultCalendar,owner"
         }) do
      {:ok, calendars} ->
        calendars
        |> CalendarOwner.owners(nil)
        |> Enum.reject(fn {calendar, _owner} -> calendar["canEdit"] == false end)
        |> Enum.reduce_while({:error, :meeting_not_found}, fn {calendar, owner}, missing ->
          token
          |> search(calendar["id"], ical_uid, deadline)
          |> settle(owner, missing)
        end)

      {:error, type, _message} ->
        {:error, failure(type)}
    end
  end

  @doc "The longest `find/2` takes, give or take a page of a long list."
  @spec budget_ms() :: pos_integer()
  def budget_ms, do: @search_ms + HTTPClient.request_budget_ms(:get)

  defp search(token, calendar_id, ical_uid, deadline) do
    if System.monotonic_time(:millisecond) > deadline,
      do: {:error, :timeout},
      else: search(token, calendar_id, ical_uid)
  end

  defp search(token, calendar_id, ical_uid) do
    params = %{
      "$filter" => "iCalUId eq '#{String.replace(ical_uid, "'", "''")}'",
      "$select" => "id,isCancelled"
    }

    with {:ok, events} <-
           Paging.list_all(token, "/me/calendars/#{HTTP.segment(calendar_id)}/events", params) do
      case Enum.reject(events, &(&1["isCancelled"] == true)) do
        [%{"id" => event_id} | _rest] -> {:ok, %{calendar_id: calendar_id, event_id: event_id}}
        [] -> :none
      end
    end
  end

  # A calendar of someone else's that refuses to be read does not hide an
  # event found in another one.
  defp settle({:ok, _address} = found, _owner, _missing), do: {:halt, found}
  defp settle(:none, _owner, missing), do: {:cont, missing}
  defp settle({:error, :timeout} = error, _owner, _missing), do: {:halt, error}

  defp settle({:error, type, _message}, owner, _missing)
       when is_nil(owner) or type in @passing,
       do: {:halt, {:error, failure(type)}}

  defp settle({:error, _refused, _message}, _owner, _missing),
    do: {:cont, {:error, :meeting_unaccounted_for}}

  defp failure(type) when type in @passing, do: type
  defp failure(type), do: {:event_lookup_refused, type}
end
