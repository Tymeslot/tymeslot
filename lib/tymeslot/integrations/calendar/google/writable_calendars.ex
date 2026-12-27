defmodule Tymeslot.Integrations.Calendar.Google.WritableCalendars do
  @moduledoc """
  The calendars of a Google account its owner can write to: the only ones an
  event can have been moved into. A calendar that can only be read answers a
  request for one event with a 403, which would leave the event's absence
  unproven for ever, so it is not asked.
  """

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Google.CalendarAPIBehaviour

  @doc "The entries of the account's calendar list it can write to."
  @spec list(CalendarIntegrationSchema.t()) ::
          {:ok, [map()]} | CalendarAPIBehaviour.api_error() | {:error, term()}
  def list(integration) do
    with {:ok, calendars} <- Config.google_calendar_api_module().list_calendars(integration) do
      {:ok, Enum.reject(calendars, &(read_only?(&1["accessRole"]) or &1["id"] in [nil, ""]))}
    end
  end

  @doc "The ids of `calendars` but for those named in `asked`."
  @spec ids_except([map()], [String.t()]) :: [String.t()]
  def ids_except(calendars, asked) do
    for %{"id" => id} = calendar <- calendars, not Enum.any?(asked, &names?(calendar, &1)), do: id
  end

  @doc "Whether `calendar_id` names one of `calendars`."
  @spec any_named?([map()], String.t()) :: boolean()
  def any_named?(calendars, calendar_id), do: Enum.any?(calendars, &names?(&1, calendar_id))

  # The calendar list names the primary calendar by its address, never by
  # the "primary" alias an event may have been recorded under.
  defp names?(%{"id" => calendar_id}, calendar_id), do: true
  defp names?(%{"primary" => true}, "primary"), do: true
  defp names?(_calendar, _calendar_id), do: false

  @doc """
  Whether Google's `accessRole` lets the account read a calendar only. An
  "owner" and a "writer" can create events in it.
  """
  @spec read_only?(String.t() | nil) :: boolean()
  def read_only?(role), do: role in ["reader", "freeBusyReader"]
end
