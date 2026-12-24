defmodule Tymeslot.Integrations.Calendar.Exchange.WriteRequests do
  @moduledoc """
  Builders for the EWS request bodies that change a mailbox: `CreateItem`,
  `UpdateItem` and `DeleteItem`. `Exchange.Requests` builds the reads.

  Each function returns the operation element only; wrapping it in a SOAP
  envelope is `Exchange.Soap.envelope/1`'s job.

  ## The write path addresses items by id, never by uid

  EWS assigns a calendar item's iCalendar `UID` itself, and a `t:UID` sent on
  `CreateItem` is ignored; that was verified against a live server. So a write
  cannot choose the handle it will use later. `create_item/2` answers the
  server's `ItemId`, which the provider hands back as the created event's `id`
  and which `Meetings.CalendarEventSync` persists as `provider_event_id`;
  `update_item/2` and `delete_item/1` take that id back.

  The change key is deliberately never sent. `UpdateItem` and `DeleteItem`
  naming an `ItemId` with no `ChangeKey` act on the item's current version,
  and the id itself survives an update unchanged, both verified against a live
  server. Threading a version stamp through would cost a `GetItem` before every
  write to refresh it, and buy a conflict check no caller here can act on: a
  booking write-back is the authority on the meeting it describes.

  ## Writes never invite anyone

  Every write carries `SendMeetingInvitations="SendToNone"` (or the
  cancellation equivalent) and no attendee elements at all. Tymeslot sends its
  own invitation and cancellation emails, so an item carrying attendees would
  have the Exchange server mail the same people a second time. This is the same
  trap `CalendarEventBuilder` documents for CalDAV, where the defence is
  `SCHEDULE-AGENT=CLIENT` on the `ORGANIZER` line; here it is an item with no
  attendees on it. The attendee's name and address still reach the organiser's
  diary, in the description `CalendarEventBuilder` assembles.
  """

  alias Tymeslot.Integrations.Calendar.Exchange.Requests
  alias Tymeslot.Integrations.Calendar.Utils.XmlEscape

  @typedoc """
  The item a write describes, in this provider's own terms.

  `start_time`/`end_time` are `DateTime`s for a timed item and `Date`s for an
  all-day one, and both bounds must be the same shape. An all-day `end_time`
  is **exclusive**, as it is for every other provider and in EWS itself: a
  one-day event ends on the day after the one it falls on.

  Every optional key is meaningful when absent and when `nil`, and the two mean
  different things on an update: a key the caller omitted is left alone on the
  server, and one carrying `nil` is cleared. `create_item/2` cannot tell them
  apart, because an absent field on a new item is an empty one either way.

  `creation_key` marks the item a create writes, so that `Exchange.KeyedCreate`
  can find it again. An update never writes it.
  """
  @type item_spec :: %{
          optional(:summary) => String.t() | nil,
          required(:start_time) => DateTime.t() | Date.t(),
          required(:end_time) => DateTime.t() | Date.t(),
          optional(:description) => String.t() | nil,
          optional(:location) => String.t() | nil,
          optional(:transparency) => :opaque | :transparent,
          optional(:reminder_minutes) => non_neg_integer() | nil,
          optional(:creation_key) => String.t(),
          optional(:recurrence) => %{
            required(:freq) => :daily,
            required(:interval) => pos_integer(),
            required(:count) => pos_integer()
          }
        }

  @typedoc """
  The fields of an `t:item_spec/0` an update writes. Any may be left out, the
  timing too, which is written only when both bounds are given.
  """
  @type item_changes :: %{
          optional(:summary) => String.t() | nil,
          optional(:start_time) => DateTime.t() | Date.t(),
          optional(:end_time) => DateTime.t() | Date.t(),
          optional(:description) => String.t() | nil,
          optional(:location) => String.t() | nil,
          optional(:transparency) => :opaque | :transparent,
          optional(:reminder_minutes) => non_neg_integer() | nil
        }

  @doc """
  Creates one calendar item in a folder.

  `folder` is either `:calendar` (the mailbox's default calendar) or an EWS
  folder id string, exactly as `Exchange.Requests.find_item/3` takes it.

  Child order is the EWS schema's own sequence for `t:CalendarItem`, which is
  validated: an element out of order is answered with a schema fault rather
  than ignored. The reminder pair belongs to `t:Item` and therefore precedes
  `t:Start`, which belongs to `t:CalendarItem`; that ordering was verified
  against a live server. The extended property is the last of `t:Item`'s
  elements sent here. Keep additions in schema order.
  """
  @spec create_item(item_spec(), :calendar | String.t()) :: String.t()
  def create_item(spec, folder) when is_map(spec) do
    """
    <m:CreateItem SendMeetingInvitations="SendToNone">
      <m:SavedItemFolderId>#{Requests.folder_element(folder)}</m:SavedItemFolderId>
      <m:Items>
        <t:CalendarItem>
          #{element("t:Subject", spec[:summary])}
          #{body_element(spec[:description])}
          #{reminder_elements(spec)}
          #{creation_key_element(spec[:creation_key])}
          #{timing_elements(spec)}
          <t:LegacyFreeBusyStatus>#{free_busy_status(spec[:transparency])}</t:LegacyFreeBusyStatus>
          #{element("t:Location", spec[:location])}
          #{recurrence_element(spec[:recurrence], spec[:start_time])}
        </t:CalendarItem>
      </m:Items>
    </m:CreateItem>
    """
  end

  @doc """
  Rewrites the fields of one existing item.

  `ConflictResolution="AlwaysOverwrite"` with no change key sent: see the
  moduledoc for why this provider does not carry a version stamp.

  A key the spec omits is not mentioned in the request at all, so the server
  leaves that field as it stands. A key carrying `nil` becomes a
  `t:DeleteItemField`, which is the only way to clear a field: a
  `t:SetItemField` carrying an empty element is a schema violation, and
  omitting the field silently leaves the old value in the organiser's diary.
  A meeting that loses its location on a reschedule would otherwise keep
  showing the old room.

  The timing bounds are the exception: they are written as a pair or not at
  all, because an all-day item's `t:IsAllDayEvent` has to move with them.
  """
  @spec update_item(String.t(), item_spec() | item_changes()) :: String.t()
  def update_item(item_id, spec) when is_binary(item_id) and is_map(spec),
    do: update_request(item_id, updates(spec))

  @doc "Replaces the HTML form of one item's notes; see `Exchange.Writes.update_item/3`."
  @spec update_item_html(String.t(), String.t()) :: String.t()
  def update_item_html(item_id, html) when is_binary(item_id) and is_binary(html) do
    body = ~s(<t:Body BodyType="HTML">#{XmlEscape.escape(html)}</t:Body>)
    update_request(item_id, set_item_field("item:Body", body))
  end

  defp update_request(item_id, updates) do
    """
    <m:UpdateItem ConflictResolution="AlwaysOverwrite"
                  SendMeetingInvitationsOrCancellations="SendToNone">
      <m:ItemChanges>
        <t:ItemChange>
          <t:ItemId Id="#{XmlEscape.escape(item_id)}"/>
          <t:Updates>#{updates}</t:Updates>
        </t:ItemChange>
      </m:ItemChanges>
    </m:UpdateItem>
    """
  end

  @doc """
  Removes one item.

  `HardDelete` rather than `MoveToDeletedItems`: an item in Deleted Items is
  still in the mailbox, so a later read of the whole mailbox would find every
  cancelled booking still sitting there.
  """
  @spec delete_item(String.t()) :: String.t()
  def delete_item(item_id) when is_binary(item_id) do
    """
    <m:DeleteItem DeleteType="HardDelete" SendMeetingCancellations="SendToNone">
      <m:ItemIds><t:ItemId Id="#{XmlEscape.escape(item_id)}"/></m:ItemIds>
    </m:DeleteItem>
    """
  end

  # --- Write-body fragments ---

  # The order the fragments are emitted in does not matter to the server here:
  # `t:Updates` is a repeating choice rather than a sequence, so unlike the
  # `t:CalendarItem` body above it imposes no schema order on its children.
  defp updates(spec) do
    Enum.map_join(
      [
        field_update(spec, :summary, "item:Subject", &subject_value/1),
        body_update(spec),
        field_update(spec, :location, "calendar:Location", &location_value/1),
        field_update(spec, :transparency, "calendar:LegacyFreeBusyStatus", &status_value/1),
        reminder_update(spec),
        timing_update(spec)
      ],
      "\n",
      & &1
    )
  end

  # `Map.fetch/2` rather than `spec[key]`: an absent key and a `nil` one are
  # different instructions here, and only `fetch` tells them apart.
  defp field_update(spec, key, field_uri, value_fun) do
    case Map.fetch(spec, key) do
      :error -> ""
      {:ok, nil} -> delete_item_field(field_uri)
      {:ok, value} -> set_item_field(field_uri, value_fun.(value))
    end
  end

  defp subject_value(value), do: element("t:Subject", value)
  defp location_value(value), do: element("t:Location", value)

  # Cleared by writing an empty body: grommunio answers `NoError` to a
  # `t:DeleteItemField` of `item:Body` and keeps the notes.
  defp body_update(%{description: description}),
    do: set_item_field("item:Body", body_element(description || ""))

  defp body_update(_spec), do: ""

  defp status_value(value),
    do: "<t:LegacyFreeBusyStatus>#{free_busy_status(value)}</t:LegacyFreeBusyStatus>"

  # Written as a pair so `t:IsAllDayEvent` can never disagree with the bounds
  # it describes: an all-day meeting rescheduled to a timed one would
  # otherwise keep the flag and be read back as covering whole days.
  defp timing_update(%{start_time: _start, end_time: _end} = spec) do
    Enum.map_join(timing_pairs(spec), "\n", fn {field_uri, fragment} ->
      set_item_field(field_uri, fragment)
    end)
  end

  defp timing_update(_spec), do: ""

  defp timing_pairs(spec) do
    {from, to} = timing_bounds(spec)

    [
      {"calendar:Start", "<t:Start>#{from}</t:Start>"},
      {"calendar:End", "<t:End>#{to}</t:End>"},
      {"calendar:IsAllDayEvent", "<t:IsAllDayEvent>#{all_day?(spec)}</t:IsAllDayEvent>"}
    ]
  end

  defp reminder_update(spec) do
    case Map.fetch(spec, :reminder_minutes) do
      :error ->
        ""

      {:ok, nil} ->
        set_item_field("item:ReminderIsSet", "<t:ReminderIsSet>false</t:ReminderIsSet>")

      {:ok, minutes} ->
        Enum.join(
          [
            set_item_field("item:ReminderIsSet", "<t:ReminderIsSet>true</t:ReminderIsSet>"),
            set_item_field(
              "item:ReminderMinutesBeforeStart",
              "<t:ReminderMinutesBeforeStart>#{minutes}</t:ReminderMinutesBeforeStart>"
            )
          ],
          "\n"
        )
    end
  end

  defp set_item_field(field_uri, fragment) do
    """
    <t:SetItemField>
      <t:FieldURI FieldURI="#{field_uri}"/>
      <t:CalendarItem>#{fragment}</t:CalendarItem>
    </t:SetItemField>
    """
  end

  defp delete_item_field(field_uri) do
    ~s(<t:DeleteItemField><t:FieldURI FieldURI="#{field_uri}"/></t:DeleteItemField>)
  end

  defp reminder_elements(spec) do
    case spec[:reminder_minutes] do
      nil ->
        ""

      minutes ->
        """
        <t:ReminderIsSet>true</t:ReminderIsSet>
        <t:ReminderMinutesBeforeStart>#{minutes}</t:ReminderMinutesBeforeStart>
        """
    end
  end

  defp creation_key_element(nil), do: ""

  defp creation_key_element(key) do
    """
    <t:ExtendedProperty>
      #{Requests.creation_key_uri()}
      <t:Value>#{XmlEscape.escape(key)}</t:Value>
    </t:ExtendedProperty>
    """
  end

  defp timing_elements(spec) do
    {from, to} = timing_bounds(spec)

    """
    <t:Start>#{from}</t:Start>
    <t:End>#{to}</t:End>
    <t:IsAllDayEvent>#{all_day?(spec)}</t:IsAllDayEvent>
    """
  end

  # An all-day item's bounds are still sent as instants, with the exclusive end
  # EWS shares with iCalendar: a one-day event ends at the next midnight.
  defp timing_bounds(%{start_time: %Date{} = from, end_time: %Date{} = to}),
    do: {midnight_utc(from), midnight_utc(to)}

  defp timing_bounds(%{start_time: %DateTime{} = from, end_time: %DateTime{} = to}),
    do: {Requests.utc_instant(from), Requests.utc_instant(to)}

  defp all_day?(%{start_time: %Date{}}), do: true
  defp all_day?(_spec), do: false

  # `Free` is the only value that leaves the organiser bookable, which is what
  # `Exchange.EventNormaliser.map_transparency/1` reads back.
  defp free_busy_status(:transparent), do: "Free"
  defp free_busy_status(_other), do: "Busy"

  defp recurrence_element(nil, _start_time), do: ""

  defp recurrence_element(%{freq: :daily, interval: interval, count: count}, start_time) do
    """
    <t:Recurrence>
      <t:DailyRecurrence><t:Interval>#{interval}</t:Interval></t:DailyRecurrence>
      <t:NumberedRecurrence>
        <t:StartDate>#{Date.to_iso8601(series_start_date(start_time))}</t:StartDate>
        <t:NumberOfOccurrences>#{count}</t:NumberOfOccurrences>
      </t:NumberedRecurrence>
    </t:Recurrence>
    """
  end

  defp body_element(nil), do: ""

  defp body_element(description),
    do: ~s(<t:Body BodyType="Text">#{XmlEscape.escape(description)}</t:Body>)

  defp element(_name, nil), do: ""
  defp element(name, value), do: "<#{name}>#{XmlEscape.escape(value)}</#{name}>"

  # The recurrence range is bounded by a calendar day, whichever shape the
  # spec's start carries: a timed series starts on the day its first
  # occurrence falls on.
  defp series_start_date(%Date{} = date), do: date
  defp series_start_date(%DateTime{} = datetime), do: DateTime.to_date(datetime)

  defp midnight_utc(%Date{} = date),
    do: date |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> DateTime.to_iso8601()
end
