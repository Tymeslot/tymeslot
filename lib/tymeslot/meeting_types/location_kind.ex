defmodule Tymeslot.MeetingTypes.LocationKind do
  @moduledoc """
  The kinds of location a meeting type can offer, and so the kinds a
  meeting's `location_kind` can record.

  Both `Tymeslot.MeetingTypes.LocationOption` and
  `Tymeslot.Meetings.MeetingSchema` read the list while they compile, to
  declare their `Ecto.Enum` fields. This module depends on nothing else in
  the application, so those compile-time reads pull in nothing beyond it.
  """

  # The `meetings_location_kind_must_be_known` CHECK constraint spells this
  # list out in SQL, so a new kind needs a migration widening it; stored
  # `locations` with an unknown kind are repaired by
  # `RepairUnknownMeetingTypeLocationKinds`.
  @kinds [:video, :in_person, :phone, :custom]
  @kinds_by_name Map.new(@kinds, &{Atom.to_string(&1), &1})

  @typedoc "What a location option does at booking time."
  @type t :: :video | :in_person | :phone | :custom

  @doc "All known location kinds."
  @spec all() :: [t()]
  def all, do: @kinds

  @doc """
  The kind `value` names, or `:error`. For raw form input, which carries the
  kind as a string; a cast `kind` field is an atom already.
  """
  @spec parse(term()) :: {:ok, t()} | :error
  def parse(kind) when kind in @kinds, do: {:ok, kind}
  def parse(kind) when is_binary(kind), do: Map.fetch(@kinds_by_name, kind)
  def parse(_kind), do: :error
end
