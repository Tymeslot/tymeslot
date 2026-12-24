defmodule Tymeslot.MeetingTypes.BookingCalendar do
  @moduledoc """
  The calendar a meeting type books into must block availability, so a
  meeting-type write that names one makes it block first, in the same
  transaction and before the meeting type's own row is written: the
  integration's row is locked ahead of the meeting type's, the order
  `Tymeslot.Integrations.Calendar.Blocking` documents.
  """

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.MeetingTypes.MeetingTypeQueries

  @doc """
  Makes the booking calendar `changeset` names block, when the write changes
  which calendar that is. Call it inside the meeting type's transaction,
  before the write. `{:ok, :promoted | :unchanged}`, or `{:error, reason}`
  to roll the write back.
  """
  @spec promote(Changeset.t()) :: {:ok, :promoted | :unchanged} | {:error, term()}
  def promote(%Changeset{} = changeset) do
    user_id = Changeset.get_field(changeset, :user_id)
    integration_id = Changeset.get_field(changeset, :calendar_integration_id)
    calendar_id = Changeset.get_field(changeset, :target_calendar_id)

    retargeted? =
      Changeset.changed?(changeset, :calendar_integration_id) or
        Changeset.changed?(changeset, :target_calendar_id)

    if retargeted? and is_integer(user_id) and is_integer(integration_id) and
         is_binary(calendar_id) do
      Blocking.promote_booking_target(
        user_id,
        integration_id,
        calendar_id,
        moved_from(changeset.data, integration_id)
      )
    else
      {:ok, :unchanged}
    end
  end

  # Where the stored meeting type books into on the integration, as
  # `Blocking.promote_booking_target/4` takes it. One naming no integration
  # books into the default calendar of whichever takes those bookings.
  defp moved_from(%{id: nil}, _integration_id), do: nil
  defp moved_from(%{calendar_integration_id: nil}, _integration_id), do: :default

  defp moved_from(%{calendar_integration_id: id, target_calendar_id: calendar_id}, id),
    do: calendar_id || :default

  defp moved_from(_books_elsewhere, _integration_id), do: nil

  @doc """
  The calendars of the user's integration `calendar_integration_id` that
  their meeting types name as the calendar they book into.
  """
  @spec ids(integer(), integer()) :: [String.t()]
  def ids(user_id, calendar_integration_id),
    do: MeetingTypeQueries.target_calendar_ids(user_id, calendar_integration_id)

  @doc """
  The names of the user's meeting types that book into one of `calendar_ids`
  of their integration `calendar_integration_id`; archived ones, which take
  no bookings, are left out.
  """
  @spec meeting_types_booking_into(integer(), integer(), [String.t()]) :: [String.t()]
  def meeting_types_booking_into(user_id, calendar_integration_id, calendar_ids),
    do: MeetingTypeQueries.names_targeting(user_id, calendar_integration_id, calendar_ids)

  @doc """
  How many of the user's unarchived meeting types book into each calendar
  they name, as `{calendar_integration_id, target_calendar_id, count}`;
  `{nil, nil, count}` counts those that name no calendar, which book into
  the user's default booking calendar.
  """
  @spec destination_counts(integer()) :: [{integer() | nil, String.t() | nil, pos_integer()}]
  def destination_counts(user_id), do: MeetingTypeQueries.booking_destination_counts(user_id)

  @doc """
  `ids/2` for every integration of the user at once, keyed by integration id.
  """
  @spec ids_by_integration(integer()) :: %{integer() => [String.t()]}
  def ids_by_integration(user_id) do
    user_id
    |> MeetingTypeQueries.calendar_targets()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end
end
