defmodule Tymeslot.MeetingTypes.Telemetry do
  @moduledoc """
  Telemetry events for how hosts shape their meeting types: what they make,
  copy, switch on and off and remove, and when an account's total stops them.
  """

  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  @type action :: :created | :duplicated | :seeded | :activated | :deactivated | :deleted

  @typedoc """
  What kind of meeting a type offers: `:one_off` an event held once,
  `:fixed_dates` dates its host listed, booked one at a time or as a package,
  `:series` several sessions booked together, `:group` several people on one
  time, else `:one_to_one`.
  """
  @type shape :: :one_to_one | :group | :series | :fixed_dates | :one_off

  @doc """
  Emits `[:tymeslot, :meeting_type, :changed]` for a change to a meeting
  type, with the type's `shape` as it stood after the change. `:seeded` is
  the default type the onboarding makes for a host who has none; every other
  action is the host's own.
  """
  @spec changed(action(), map()) :: :ok
  def changed(action, meeting_type)
      when action in [:created, :duplicated, :seeded, :activated, :deactivated, :deleted] do
    :telemetry.execute([:tymeslot, :meeting_type, :changed], %{count: 1}, %{
      action: action,
      shape: shape(meeting_type)
    })
  end

  @doc """
  Emits `[:tymeslot, :meeting_type, :limit_reached]` for a type a host could
  not make, as `action` (`:created`, `:duplicated` or `:seeded`), because the
  account already holds the most meeting types it may.
  """
  @spec limit_reached(:created | :duplicated | :seeded) :: :ok
  def limit_reached(action) when action in [:created, :duplicated, :seeded] do
    :telemetry.execute([:tymeslot, :meeting_type, :limit_reached], %{count: 1}, %{action: action})
  end

  defp shape(%{one_off: true}), do: :one_off
  defp shape(%{fixed_dates: true}), do: :fixed_dates
  defp shape(%{series_mode: mode}) when mode in [:recurring, :flexible, :package], do: :series

  defp shape(meeting_type) do
    if MeetingTypeSchema.group?(meeting_type), do: :group, else: :one_to_one
  end
end
