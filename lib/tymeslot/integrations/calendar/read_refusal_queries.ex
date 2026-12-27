defmodule Tymeslot.Integrations.Calendar.ReadRefusalQueries do
  @moduledoc """
  Writes to the calendar an integration's server will not let be read, and to
  whether its host has been emailed about it
  (`Tymeslot.Integrations.Calendar.ReadRefusal`).
  """

  import Ecto.Query

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Repo

  @doc """
  Records `calendar_id` as refused on the integration, and says whether its
  host is still to be told of this refusal (`:untold`) or was (`:told`).
  A calendar recorded already keeps its answer; another starts untold.
  """
  @spec record(pos_integer(), String.t()) :: :untold | :told
  def record(integration_id, calendar_id) do
    integration_id
    |> by_id()
    |> where(
      [c],
      is_nil(c.reads_refused_calendar_id) or c.reads_refused_calendar_id != ^calendar_id
    )
    |> Repo.update_all(set: [reads_refused_calendar_id: calendar_id, reads_refused_told_at: nil])

    told? =
      integration_id
      |> refused(calendar_id)
      |> where([c], not is_nil(c.reads_refused_told_at))
      |> Repo.exists?()

    if told?, do: :told, else: :untold
  end

  @doc """
  Records that the host was told of the refusal of `calendar_id`. Nothing is
  written once that refusal is over.
  """
  @spec mark_told(pos_integer(), String.t(), DateTime.t()) :: :ok
  def mark_told(integration_id, calendar_id, now) do
    integration_id
    |> refused(calendar_id)
    |> Repo.update_all(set: [reads_refused_told_at: DateTime.truncate(now, :second)])

    :ok
  end

  @doc "Forgets the refused calendar of the integration."
  @spec clear(pos_integer()) :: :ok
  def clear(integration_id) do
    integration_id
    |> by_id()
    |> where([c], not is_nil(c.reads_refused_calendar_id))
    |> Repo.update_all(set: [reads_refused_calendar_id: nil, reads_refused_told_at: nil])

    :ok
  end

  defp by_id(integration_id), do: where(CalendarIntegrationSchema, [c], c.id == ^integration_id)

  defp refused(integration_id, calendar_id),
    do: integration_id |> by_id() |> where([c], c.reads_refused_calendar_id == ^calendar_id)
end
