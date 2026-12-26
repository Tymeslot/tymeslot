defmodule Tymeslot.Integrations.Calendar.Google.BookedEvent do
  @moduledoc """
  Finds the Google event of a booking that is not, or no longer, in the
  calendar it was written to.

  Google keeps an event's id when it moves to another calendar of the account
  (`events.move`), and may leave a cancelled event under the same id behind.
  So the event is asked for by its id in every calendar the account can write
  to (`Google.WritableCalendars`), and a cancelled one counts as none.

  ## Whose copy

  The copies of a meeting in its guests' calendars have the event's id too, and
  the account may well be able to write to the calendar of a guest: a
  colleague's, or another of the host's own. Such a copy goes with the
  booking's event and is not it. Google names as an event's `organizer` the
  calendar holding its main copy, which a move changes to the calendar moved
  into, so an event found elsewhere is the booking's own only when
  `organizer.self` says that this calendar is it.
  """

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Google.WritableCalendars
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck

  @type failure :: {:error, atom(), String.t()} | {:error, term()}

  @doc """
  The live event `event_id` in `calendar_id`, the calendar it was booked into:
  `{:error, :not_found}` when it has none.
  """
  @spec in_calendar(CalendarIntegrationSchema.t(), String.t(), String.t()) ::
          {:ok, map()} | failure()
  def in_calendar(integration, calendar_id, event_id) do
    case Config.google_calendar_api_module().get_event(integration, calendar_id, event_id) do
      {:ok, %{"status" => "cancelled"}} -> {:error, :not_found}
      {:error, type, _message} when type in [:not_found, :gone] -> {:error, :not_found}
      answer -> answer
    end
  end

  @doc """
  The booking's own event `event_id` in one of `calendars`, other than those
  named in `asked`, with the id of that calendar. `calendars` are entries of
  `WritableCalendars.list/1`.

  `{:error, :not_found}` only when every one of them says that it has none. A
  calendar that refuses to say is remembered while the others are asked, and
  the first failure that may pass ends the search, which has to be made again.
  """
  @spec elsewhere(CalendarIntegrationSchema.t(), [map()], String.t(), [String.t()]) ::
          {:ok, {map(), String.t()}} | failure()
  def elsewhere(integration, calendars, event_id, asked) do
    calendars
    |> WritableCalendars.ids_except(asked)
    |> Enum.reduce_while({:error, :not_found}, fn calendar_id, missing ->
      case in_calendar(integration, calendar_id, event_id) do
        {:ok, event} ->
          if own?(event), do: {:halt, {:ok, {event, calendar_id}}}, else: {:cont, missing}

        {:error, :not_found} ->
          {:cont, missing}

        failure ->
          if passing?(failure), do: {:halt, failure}, else: {:cont, failure}
      end
    end)
  end

  @doc "Whether a lookup that failed so may succeed when made again later."
  @spec passing?(failure()) :: boolean()
  def passing?({:error, type, _message}), do: CancellationCheck.passing_failure?(type)
  def passing?({:error, reason}), do: CancellationCheck.passing_failure?(reason)

  # Only an event that names another organiser is taken for a guest's copy.
  defp own?(%{"organizer" => %{} = organizer}), do: organizer["self"] == true
  defp own?(_event), do: true
end
