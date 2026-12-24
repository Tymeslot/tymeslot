defmodule Tymeslot.Integrations.Calendar.Outlook.TymeslotFingerprint do
  @moduledoc """
  Single source for the Microsoft Graph MAPI extended properties Tymeslot
  stamps onto (and later recognises on) events it created.

  `{00020329-0000-0000-C000-000000000046}` is the well-known MAPI property
  set GUID for `PidTagCreatorName` (`createdBy`); Tymeslot repurposes its
  `String` named-property slot to carry the `"tymeslot"` fingerprint value.
  `EventMapper` writes it, `EventNormaliser` reads it back to detect
  Tymeslot-origin events, and `CalendarAPI` filters Graph queries down to
  events carrying it — all three must agree on the exact id string.

  A second property of the same set, `tymeslotCreation`, names the create that
  wrote the event (`creation_mark/1`). By it an event is found whose create
  lost its answer, so that Tymeslot never learnt its id
  (`CalendarAPI.find_created_events/2`). Graph's own `transactionId` only
  answers a repeated create, and is not documented as something events can be
  filtered by.
  """

  @property_id "String {00020329-0000-0000-C000-000000000046} Name createdBy"

  @creation_property_id "String {00020329-0000-0000-C000-000000000046} Name tymeslotCreation"

  @doc "The MAPI extended-property id used to fingerprint Tymeslot-created events."
  @spec property_id() :: String.t()
  def property_id, do: @property_id

  @doc "The extended property an event carries its creation mark in."
  @spec creation_property_id() :: String.t()
  def creation_property_id, do: @creation_property_id

  @doc """
  The mark of the create named by `creation_key`
  (`Tymeslot.Meetings.CalendarEventMapping.with_creation_key/2`): a digest,
  since whoever can read the event can read its properties.
  """
  @spec creation_mark(String.t()) :: String.t()
  def creation_mark(creation_key),
    do: :sha256 |> :crypto.hash(creation_key) |> Base.encode16(case: :lower)

  @doc """
  Whether the raw Graph `event`, read with its creation mark, carries that of
  the create named by `creation_key`. The mark is told by its value alone, as
  Graph need not spell a property's id the way it was given it.
  """
  @spec created_by?(map(), String.t()) :: boolean()
  def created_by?(event, creation_key) do
    mark = creation_mark(creation_key)
    Enum.any?(event["singleValueExtendedProperties"] || [], &(&1["value"] == mark))
  end
end
