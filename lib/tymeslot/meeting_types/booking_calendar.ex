defmodule Tymeslot.MeetingTypes.BookingCalendar do
  @moduledoc """
  The calendar a meeting type books into must block availability, so a
  meeting-type write that names one makes it block first, in the same
  transaction and before the meeting type's own row is written: the
  integration's row is locked ahead of the meeting type's, the order
  `Tymeslot.Integrations.Calendar.Blocking` documents.

  An archived meeting type takes no bookings, so it holds no calendar: the
  host may deselect the one it names or set it to show only. A type that
  comes back from the archive therefore makes it block again (`promote/1`,
  `hold/1`).
  """

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.MeetingTypes.MeetingTypeQueries
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Utils.UriUtils

  @doc """
  Makes the booking calendar `changeset` names block, when the write changes
  which calendar that is or brings the type back from the archive. Call it
  inside the meeting type's transaction, before the write. `{:ok, :promoted | :unchanged}`, or `{:error, reason}`
  to roll the write back.
  """
  @spec promote(Changeset.t()) :: {:ok, :promoted | :unchanged} | {:error, term()}
  def promote(%Changeset{} = changeset) do
    starts_booking? =
      Changeset.changed?(changeset, :calendar_integration_id) or
        Changeset.changed?(changeset, :target_calendar_id) or
        Changeset.changed?(changeset, :is_archived, to: false)

    if starts_booking? do
      written = Changeset.apply_changes(changeset)
      hold(written, moved_from(changeset.data, written.calendar_integration_id))
    else
      {:ok, :unchanged}
    end
  end

  @doc """
  Makes the booking calendar `meeting_type` names block, for a type about to
  come back from the archive without a changeset. Call it as `promote/1`.
  """
  @spec hold(MeetingTypeSchema.t()) :: {:ok, :promoted | :unchanged} | {:error, term()}
  def hold(meeting_type), do: hold(meeting_type, nil)

  defp hold(
         %{user_id: user_id, calendar_integration_id: integration_id, target_calendar_id: id},
         moved_from
       )
       when is_integer(user_id) and is_integer(integration_id) and is_binary(id),
       do: Blocking.promote_booking_target(user_id, integration_id, id, moved_from)

  defp hold(_names_no_calendar, _moved_from), do: {:ok, :unchanged}

  # Where the stored meeting type books into on the integration, as
  # `Blocking.promote_booking_target/4` takes it. An archived one books
  # nowhere, and one naming no integration books into the default calendar of
  # whichever takes those bookings.
  defp moved_from(%{id: nil}, _integration_id), do: nil
  defp moved_from(%{is_archived: true}, _integration_id), do: nil
  defp moved_from(%{calendar_integration_id: nil}, _integration_id), do: :default

  defp moved_from(%{calendar_integration_id: id, target_calendar_id: calendar_id}, id),
    do: calendar_id || :default

  defp moved_from(_books_elsewhere, _integration_id), do: nil

  @doc """
  The calendars of the user's integration `calendar_integration_id` that
  their unarchived meeting types name as the calendar they book into.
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
  `meeting_types_booking_into/3` for the one calendar `calendar_id` of
  `integration`, however the meeting types spell its address.
  """
  @spec meeting_types_booking_into(CalendarIntegrationSchema.t(), String.t()) :: [String.t()]
  def meeting_types_booking_into(%{id: id, user_id: user_id}, calendar_id) do
    spellings = Enum.filter(ids(user_id, id), &UriUtils.uri_safe_match?(&1, calendar_id))
    meeting_types_booking_into(user_id, id, spellings)
  end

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
