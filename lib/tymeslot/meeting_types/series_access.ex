defmodule Tymeslot.MeetingTypes.SeriesAccess do
  @moduledoc """
  Whether bookers are offered a meeting type's series right now, as
  `Tymeslot.MeetingTypes.GroupAccess` answers for group seats.

  Offering a series can be a gated feature (`:recurring_bookings_allowed`,
  answered by the configured `Tymeslot.Features` checker), checked when the
  host switches it on (`Tymeslot.MeetingTypes.FormValidation`) and again
  here when a booker books, so a host who loses access keeps the series they
  set up but their type books single sessions.

  A type the series rules (`Tymeslot.MeetingTypes.SeriesSettings.conflicts/1`)
  refuse a series, but which was saved with one before the rule existed, is
  not offered it either and books single sessions: one that asks bookers to
  confirm their email, which a series would skip, and a paid group type,
  whose seats are paid per session.
  """

  alias Tymeslot.Features
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  require Logger

  @feature :recurring_bookings_allowed

  @doc "The feature atom the gate checks."
  @spec feature() :: atom()
  def feature, do: @feature

  @doc """
  Whether bookers are offered the series right now: it is configured, no
  rule saved before it refuses it, and the host has the feature. A checker
  failure counts as not offered.
  """
  @spec offered?(MeetingTypeSchema.t()) :: boolean()
  def offered?(%{series_mode: nil}), do: false
  def offered?(%{requires_email_verification: true}), do: false

  def offered?(%{payment_required: true, max_participants: max_participants})
      when is_integer(max_participants) and max_participants > 1,
      do: false

  def offered?(%{user_id: user_id}) do
    case Features.check_access(user_id, @feature) do
      :ok ->
        true

      {:error, :feature_access_checker_failed} ->
        Logger.warning("Recurring bookings access check failed; offering single sessions",
          user_id: user_id
        )

        false

      {:error, _denied} ->
        false
    end
  end

  @doc "Whether a booker may book one session instead of a series."
  @spec single_allowed?(MeetingTypeSchema.t()) :: boolean()
  def single_allowed?(meeting_type), do: offer(meeting_type).single_allowed?

  @doc """
  `offered?/1` and `single_allowed?/1` together, for a caller that needs both
  (the booking page): the feature is checked once.
  """
  @spec offer(MeetingTypeSchema.t()) :: %{offered?: boolean(), single_allowed?: boolean()}
  def offer(meeting_type) do
    offered = offered?(meeting_type)
    %{offered?: offered, single_allowed?: not offered or meeting_type.series_required == false}
  end
end
