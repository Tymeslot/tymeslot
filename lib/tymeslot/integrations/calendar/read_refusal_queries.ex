defmodule Tymeslot.Integrations.Calendar.ReadRefusalQueries do
  @moduledoc """
  Writes to the calendar an integration's server will not let be read
  (`Tymeslot.Integrations.Calendar.ReadRefusal`).
  """

  import Ecto.Query

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Repo

  @doc """
  Records `calendar_id` as refused on the integration: `:recorded`, or
  `:standing` when it is recorded already, so of two syncs that meet the same
  refusal one is told it is new.
  """
  @spec record(pos_integer(), String.t()) :: :recorded | :standing
  def record(integration_id, calendar_id) do
    newly_refused =
      CalendarIntegrationSchema
      |> where([c], c.id == ^integration_id)
      |> where(
        [c],
        is_nil(c.reads_refused_calendar_id) or c.reads_refused_calendar_id != ^calendar_id
      )

    case Repo.update_all(newly_refused, set: [reads_refused_calendar_id: calendar_id]) do
      {1, _rows} -> :recorded
      {0, _rows} -> :standing
    end
  end

  @doc "Forgets the refused calendar of the integration."
  @spec clear(pos_integer()) :: :ok
  def clear(integration_id) do
    CalendarIntegrationSchema
    |> where([c], c.id == ^integration_id and not is_nil(c.reads_refused_calendar_id))
    |> Repo.update_all(set: [reads_refused_calendar_id: nil])

    :ok
  end
end
