defmodule Tymeslot.Meetings.AttendeeNotifications.SeriesEntrySchema do
  @moduledoc """
  An entry in a guest's calendar that an attendee email about an event, or an
  occurrence of a recurring series, put there
  (`Tymeslot.Meetings.AttendeeNotifications.SeriesEntries`).

  `series_address` is how the provider addresses the series as a whole
  (`master:<id>` or `resource:<decoded path>`, from
  `Tymeslot.Integrations.Calendar.Recurrence.Occurrence.series_address/1`), a
  single event the same way, or `event:<id>` where its provider has no such
  address (Exchange) or its id is not known, `entry_uid` the UID
  the guest holds the entry under, and `sent_sequence` what it was last
  sent at, and the timing that of the last email or, when later, of the last
  write to its whole series, which its guests need not have been told of:
  `start_at`/`end_at` for a timed entry, `start_date`/`end_date` (end
  exclusive) for an all-day one. `filed_uid` is
  the UID the event is filed under
  (`Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity.filed_uid/1`),
  where it is another than `entry_uid`; nil otherwise, and on a row of
  v1.66.0 or older nil whichever it is, until
  `Tymeslot.Meetings.AttendeeNotifications.UnfiledEntries` finds it out.
  `held_by` lists the addresses, trimmed and lower-cased, of the guests who
  hold the entry: none for one every guest it was sent to has been removed
  from, and nil where that was never recorded, so any guest of the event may.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema

  @type t :: %__MODULE__{
          id: integer() | nil,
          calendar_integration_id: integer() | nil,
          series_address: String.t() | nil,
          entry_uid: String.t() | nil,
          filed_uid: String.t() | nil,
          held_by: [String.t()] | nil,
          start_at: DateTime.t() | nil,
          end_at: DateTime.t() | nil,
          start_date: Date.t() | nil,
          end_date: Date.t() | nil,
          sent_sequence: non_neg_integer()
        }

  schema "attendee_series_entries" do
    field(:series_address, :string)
    field(:entry_uid, :string)
    field(:filed_uid, :string)
    field(:held_by, {:array, :string})
    field(:start_at, :utc_datetime_usec)
    field(:end_at, :utc_datetime_usec)
    field(:start_date, :date)
    field(:end_date, :date)
    field(:sent_sequence, :integer, default: 0)

    belongs_to(:calendar_integration, CalendarIntegrationSchema)

    timestamps(type: :utc_datetime)
  end

  @fields [
    :calendar_integration_id,
    :series_address,
    :entry_uid,
    :filed_uid,
    :held_by,
    :start_at,
    :end_at,
    :start_date,
    :end_date,
    :sent_sequence
  ]

  @doc "The UID `attrs` files an entry under and its timing, as columns to update."
  @spec filing(map()) :: keyword()
  def filing(attrs) do
    %__MODULE__{}
    |> cast(attrs, @fields)
    |> apply_changes()
    |> Map.take([:filed_uid, :start_at, :end_at, :start_date, :end_date])
    |> Map.to_list()
  end

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(entry, attrs) do
    entry
    |> cast(attrs, @fields)
    |> validate_required([:calendar_integration_id, :series_address, :entry_uid, :sent_sequence])
    |> validate_number(:sent_sequence, greater_than_or_equal_to: 0)
    |> foreign_key_constraint(:calendar_integration_id)
    |> unique_constraint([:calendar_integration_id, :series_address, :entry_uid],
      name: :attendee_series_entries_entry_index
    )
  end
end
