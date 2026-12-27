defmodule Tymeslot.Availability.AvailabilityScheduleQueries do
  @moduledoc """
  Data access for `Tymeslot.Availability.AvailabilityScheduleSchema`.

  Queries and Repo calls only; the business rules around defaults, duplication
  and deletion live in `Tymeslot.Availability.Schedules`.
  """

  import Ecto.Query

  alias Tymeslot.Availability.AvailabilityScheduleSchema
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Repo

  @doc """
  Lists a profile's schedules, default first, then alphabetically.
  """
  @spec list_by_profile(integer() | nil) :: [AvailabilityScheduleSchema.t()]
  def list_by_profile(nil), do: []

  def list_by_profile(profile_id) do
    AvailabilityScheduleSchema
    |> where([s], s.profile_id == ^profile_id)
    |> order_by([s], desc: s.is_default, asc: s.name)
    |> Repo.all()
  end

  @doc """
  Counts a profile's schedules, used to enforce the per-profile cap.
  """
  @spec count_by_profile(integer()) :: non_neg_integer()
  def count_by_profile(profile_id) do
    AvailabilityScheduleSchema
    |> where([s], s.profile_id == ^profile_id)
    |> Repo.aggregate(:count)
  end

  @doc """
  Fetches a schedule by id.
  """
  @spec get(integer() | nil) :: AvailabilityScheduleSchema.t() | nil
  def get(nil), do: nil
  def get(id), do: Repo.get(AvailabilityScheduleSchema, id)

  @doc """
  Fetches a schedule by id, scoped to a profile so a caller cannot read another
  account's schedule by guessing an id.
  """
  @spec get_for_profile(integer(), integer()) :: AvailabilityScheduleSchema.t() | nil
  def get_for_profile(id, profile_id) do
    Repo.get_by(AvailabilityScheduleSchema, id: id, profile_id: profile_id)
  end

  @doc """
  Fetches a profile's default schedule.
  """
  @spec get_default(integer() | nil) :: AvailabilityScheduleSchema.t() | nil
  def get_default(nil), do: nil

  def get_default(profile_id) do
    Repo.get_by(AvailabilityScheduleSchema, profile_id: profile_id, is_default: true)
  end

  @doc "Inserts a schedule."
  @spec insert(map()) ::
          {:ok, AvailabilityScheduleSchema.t()} | {:error, Ecto.Changeset.t()}
  def insert(attrs) do
    %AvailabilityScheduleSchema{}
    |> AvailabilityScheduleSchema.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Updates a schedule with the full changeset.
  """
  @spec update(AvailabilityScheduleSchema.t(), map()) ::
          {:ok, AvailabilityScheduleSchema.t()} | {:error, Ecto.Changeset.t()}
  def update(%AvailabilityScheduleSchema{} = schedule, attrs) do
    schedule
    |> AvailabilityScheduleSchema.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Updates only the three scheduling policy fields.
  """
  @spec update_policy(AvailabilityScheduleSchema.t(), map()) ::
          {:ok, AvailabilityScheduleSchema.t()} | {:error, Ecto.Changeset.t()}
  def update_policy(%AvailabilityScheduleSchema{} = schedule, attrs) do
    schedule
    |> AvailabilityScheduleSchema.policy_changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Deletes one of a profile's schedules unless its row is the default, and
  returns how many rows went. The flag is read by the delete itself, so a
  schedule made the default since the caller read it stays.

  Weekly rows, breaks and overrides cascade at the database level; meeting
  types referencing it are nilified by the foreign key.
  """
  @spec delete_unless_default(integer(), integer()) :: non_neg_integer()
  def delete_unless_default(id, profile_id) do
    {count, _rows} =
      AvailabilityScheduleSchema
      |> where([s], s.id == ^id and s.profile_id == ^profile_id and not s.is_default)
      |> Repo.delete_all()

    count
  end

  @doc """
  Clears the default flag on every schedule of a profile.

  Called inside the `set_default` transaction before flagging the new default,
  so the partial unique index is never violated mid-transaction.
  """
  @spec clear_default(integer()) :: {non_neg_integer(), nil | [term()]}
  def clear_default(profile_id) do
    AvailabilityScheduleSchema
    |> where([s], s.profile_id == ^profile_id and s.is_default == true)
    |> Repo.update_all(set: [is_default: false])
  end

  @doc """
  Flags one of a profile's schedules as the default, and returns how many rows
  were flagged: none when the schedule is gone. Used only inside the
  `set_default` transaction, after `clear_default/1`.
  """
  @spec mark_default(integer(), integer()) :: non_neg_integer()
  def mark_default(schedule_id, profile_id) do
    {count, _rows} =
      AvailabilityScheduleSchema
      |> where([s], s.id == ^schedule_id and s.profile_id == ^profile_id)
      |> Repo.update_all(set: [is_default: true])

    count
  end

  @doc """
  Names of the meeting types currently pointing at a schedule.

  Used by the delete confirmation so the user sees which meeting types fall back
  to the default.
  """
  @spec meeting_type_names(integer()) :: [String.t()]
  def meeting_type_names(schedule_id) do
    MeetingTypeSchema
    |> where([m], m.availability_schedule_id == ^schedule_id)
    |> order_by([m], asc: m.name)
    |> select([m], m.name)
    |> Repo.all()
  end
end
