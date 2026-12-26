defmodule Tymeslot.Integrations.Calendar.WriteRefusalQueries do
  @moduledoc """
  Writes to a calendar integration's refused booking write
  (`Tymeslot.Integrations.Calendar.WriteRefusal`).
  `CalendarIntegrationQueries.flag_needs_reauth/3` records it, in the statement
  that raises the flag.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Repo

  @doc """
  Flags the integration for its refused write, with `message`, whatever was
  diagnosed since, if the stored row still records one.
  """
  @spec uphold(CalendarIntegrationSchema.t(), String.t()) :: :upheld | :none
  def uphold(%CalendarIntegrationSchema{id: id}, message) do
    refused =
      where(CalendarIntegrationSchema, [c], c.id == ^id and not is_nil(c.writes_refused_at))

    flag = [
      needs_reauth: true,
      reauth_cause: :write_unauthorized,
      sync_error: message,
      updated_at: DateTime.truncate(Clock.utc_now(), :second)
    ]

    case Repo.update_all(refused, set: flag) do
      {1, _rows} -> :upheld
      {0, _rows} -> :none
    end
  end

  @doc """
  The `{user_id, integration_id}` of every integration whose refused write
  still stands.
  """
  @spec list_standing() :: [{pos_integer(), pos_integer()}]
  def list_standing do
    Repo.all(
      from(c in CalendarIntegrationSchema,
        where: not is_nil(c.writes_refused_at),
        order_by: c.id,
        select: {c.user_id, c.id}
      )
    )
  end

  @doc """
  Forgets the refused write of `integration`, and clears the flag when that
  is what it was raised for; a flag raised for anything else since stays.

  `integration` is the row as read under its lock
  (`CalendarSelectionQueries`), so the cause it carries is the current one.
  """
  @spec lift(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Changeset.t()}
  def lift(%CalendarIntegrationSchema{writes_refused_at: nil} = integration),
    do: {:ok, integration}

  def lift(%CalendarIntegrationSchema{reauth_cause: :write_unauthorized} = integration) do
    integration
    |> Changeset.change(
      writes_refused_at: nil,
      writes_refused_calendar_id: nil,
      needs_reauth: false,
      reauth_cause: nil,
      sync_error: nil
    )
    |> Repo.update()
  end

  def lift(%CalendarIntegrationSchema{} = integration) do
    integration
    |> Changeset.change(writes_refused_at: nil, writes_refused_calendar_id: nil)
    |> Repo.update()
  end
end
