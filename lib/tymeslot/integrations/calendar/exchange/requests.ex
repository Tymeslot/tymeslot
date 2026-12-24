defmodule Tymeslot.Integrations.Calendar.Exchange.Requests do
  @moduledoc """
  Builders for the EWS request bodies this provider reads a mailbox with.
  `Exchange.WriteRequests` builds the ones that change it.

  Each function returns the operation element only; wrapping it in a SOAP
  envelope is `Exchange.Soap.envelope/1`'s job.

  ## Why the read path is two calls

  `FindItem` cannot return an item's iCalendar `UID`: the property is silently
  dropped from `AdditionalProperties` rather than faulted, which was confirmed
  against a live server. `CalendarEvent` requires a stable non-empty `uid`, so
  `FindItem` is used purely to enumerate item ids over a `CalendarView`, and a
  batched `GetItem` fetches the fields: it accepts many ids and answers one
  response message per id, so an item costs no round trip of its own.

  `IncludeMimeContent` is deliberately never requested. It returns a base64
  MIME multipart message whose `text/calendar` part is quoted-printable
  encoded, so reaching the iCalendar inside costs a MIME parse and a QP decode
  to obtain fields that `BaseShape=Default` already returns as typed XML.

  ## Busy time comes from a different operation

  `FindItem` over a `CalendarView` does not expand a recurring series on every
  server. Older grommunio versions answer one `RecurringMaster` dated to the
  series' first occurrence, and nothing at all for a window covering later
  ones, so there the item path cannot see the third week of a weekly standup.
  `get_user_availability/3` is the operation that does expand it, and
  `Exchange.FreeBusy` reads its answer; the item path feeds the dashboard grid
  rather than availability.

  ## Paging is not implemented

  `find_item/3` requests no indexed page view, so `FindItem` returns at most
  the server's `FindCountLimit` worth of items and truncates the rest, marking
  the response `IncludesLastItemInRange="false"`. The sync does not read the
  attribute, so a folder or sync window larger than that limit is silently
  short rather than an error, and the events past the cut never reach it.
  `Exchange.EventLookup`, which reads absence from the answer, refuses a view
  cut short (`ItemDiscovery.all_item_ids/1`). Paging is not implemented; it
  would need an `m:IndexedPageItemView` on `find_item/3` and a loop driven by
  that attribute.
  """

  alias Tymeslot.Integrations.Calendar.Utils.XmlEscape

  # What `get_item/1` asks for on top of the item id and change key: exactly the
  # elements `Exchange.EventNormaliser` reads.
  @item_properties ~w(
    item:Subject
    calendar:Start
    calendar:End
    calendar:IsAllDayEvent
    calendar:Location
    calendar:UID
    calendar:CalendarItemType
    calendar:LegacyFreeBusyStatus
    calendar:IsCancelled
    calendar:StartTimeZone
    item:ReminderIsSet
    item:ReminderMinutesBeforeStart
  )

  @item_properties_xml Enum.map_join(@item_properties, &~s(<t:FieldURI FieldURI="#{&1}"/>))

  # `Default` states no rights; `EffectiveRights` says which folders are writable.
  @folder_shape ~s(<m:FolderShape><t:BaseShape>Default</t:BaseShape><t:AdditionalProperties>) <>
                  ~s(<t:FieldURI FieldURI="folder:EffectiveRights"/></t:AdditionalProperties></m:FolderShape>)

  @doc "Enumerates the mailbox's folders so calendars can be picked out."
  @spec find_folder() :: String.t()
  def find_folder do
    """
    <m:FindFolder Traversal="Deep">
      #{@folder_shape}
      <m:ParentFolderIds><t:DistinguishedFolderId Id="msgfolderroot"/></m:ParentFolderIds>
    </m:FindFolder>
    """
  end

  @doc "Fetches the default calendar folder of the mailbox at `address`."
  @spec get_calendar_folder(String.t()) :: String.t()
  def get_calendar_folder(address) when is_binary(address) do
    """
    <m:GetFolder>
      #{@folder_shape}
      <m:FolderIds><t:DistinguishedFolderId Id="calendar">
        <t:Mailbox><t:EmailAddress>#{XmlEscape.escape(address)}</t:EmailAddress></t:Mailbox>
      </t:DistinguishedFolderId></m:FolderIds>
    </m:GetFolder>
    """
  end

  @doc """
  Asks the directory who is behind `address`, for the name a delegated
  mailbox's calendar is labelled with; `Exchange.MailboxNames` reads the
  answer.

  `ActiveDirectory` keeps the login's own contacts out of the search: a
  contact the login saved under a nickname is not the mailbox's name, and
  would otherwise come back as a candidate beside the directory entry.
  """
  @spec resolve_names(String.t()) :: String.t()
  def resolve_names(address) when is_binary(address) do
    """
    <m:ResolveNames ReturnFullContactData="false" SearchScope="ActiveDirectory">
      <m:UnresolvedEntry>#{XmlEscape.escape(address)}</m:UnresolvedEntry>
    </m:ResolveNames>
    """
  end

  @doc """
  Enumerates item ids in a calendar folder over a time range.

  `folder` is either `:calendar` (the mailbox's default calendar) or an EWS
  folder id string.
  """
  @spec find_item(:calendar | String.t(), DateTime.t(), DateTime.t()) :: String.t()
  def find_item(folder, %DateTime{} = from, %DateTime{} = to)
      when folder == :calendar or is_binary(folder) do
    """
    <m:FindItem Traversal="Shallow">
      <m:ItemShape><t:BaseShape>IdOnly</t:BaseShape></m:ItemShape>
      <m:CalendarView StartDate="#{utc_instant(from)}" EndDate="#{utc_instant(to)}"/>
      <m:ParentFolderIds>#{folder_element(folder)}</m:ParentFolderIds>
    </m:FindItem>
    """
  end

  @doc """
  Looks in a calendar folder for the item a create marked with `creation_key`
  (`creation_key_uri/0`), and asks for the mark back, so that the reader can
  tell the item from one a server that ignored the restriction answered with.

  There is no `CalendarView`, so the item is found whatever time it is at.
  `creation_key` marks one item, so one is all the page asks for.
  """
  @spec find_created_item(:calendar | String.t(), String.t()) :: String.t()
  def find_created_item(folder, creation_key)
      when (folder == :calendar or is_binary(folder)) and is_binary(creation_key) do
    """
    <m:FindItem Traversal="Shallow">
      <m:ItemShape>
        <t:BaseShape>IdOnly</t:BaseShape>
        <t:AdditionalProperties>#{creation_key_uri()}</t:AdditionalProperties>
      </m:ItemShape>
      <m:IndexedPageItemView MaxEntriesReturned="1" Offset="0" BasePoint="Beginning"/>
      <m:Restriction>
        <t:IsEqualTo>
          #{creation_key_uri()}
          <t:FieldURIOrConstant><t:Constant Value="#{XmlEscape.escape(creation_key)}"/></t:FieldURIOrConstant>
        </t:IsEqualTo>
      </m:Restriction>
      <m:ParentFolderIds>#{folder_element(folder)}</m:ParentFolderIds>
    </m:FindItem>
    """
  end

  @doc """
  Names the extended property a create marks its item with, a named string in
  the public property set. Shared with `Exchange.WriteRequests`.
  """
  @spec creation_key_uri() :: String.t()
  def creation_key_uri do
    ~s(<t:ExtendedFieldURI PropertySetId="00020329-0000-0000-C000-000000000046" ) <>
      ~s(PropertyName="tymeslotCreationKey" PropertyType="String"/>)
  end

  @doc """
  Fetches the given items in one request.

  Takes `{item_id, change_key}` pairs as returned by `FindItem`, and requires
  at least one. An empty batch is a caller bug rather than a degenerate case
  to render: `m:ItemIds` demands a child, so the server would answer a schema
  fault to a request that could only ever have returned nothing. Callers skip
  the operation when the window is empty, and the guard makes forgetting that
  fail here rather than a round trip later.

  The shape is `BaseShape=IdOnly` plus exactly the properties
  `Exchange.EventNormaliser` reads. `Default` would also return `t:Body`, the
  full HTML description of every event (often tens of kilobytes for a meeting
  invitation), which nothing here reads.

  A property missing from the list is not faulted but silently absent, so the
  normaliser would read `nil` for it: a lost title, all-day flag or
  cancellation with no error anywhere. The list is therefore pinned against
  the normaliser's own xpaths by a test.

  Unsupported properties are dropped from the response rather than faulted,
  which was confirmed against a live grommunio server for
  `calendar:IsCancelled` and `calendar:StartTimeZone`: it answers `NoError` and
  simply omits both, while a real Exchange server answers them. The normaliser
  treats both as optional and gains correctness wherever they arrive: the first
  stops a cancelled meeting blocking the organiser's diary, the second is the
  only exact way to recover an all-day event's own calendar day.
  """
  @spec get_item([{String.t(), String.t()}, ...]) :: String.t()
  def get_item([_pair | _rest] = ids) do
    item_ids =
      Enum.map_join(ids, "\n", fn {id, change_key} ->
        ~s(<t:ItemId Id="#{XmlEscape.escape(id)}" ChangeKey="#{XmlEscape.escape(change_key)}"/>)
      end)

    """
    <m:GetItem>
      <m:ItemShape>
        <t:BaseShape>IdOnly</t:BaseShape>
        <t:AdditionalProperties>#{@item_properties_xml}</t:AdditionalProperties>
      </m:ItemShape>
      <m:ItemIds>#{item_ids}</m:ItemIds>
    </m:GetItem>
    """
  end

  @doc """
  Fetches one item's notes, in the form the server holds them.

  A request of its own because `get_item/1` leaves `t:Body` out: the sync has
  no use for it. `t:BodyType` is left out for its default, `Best`: naming
  `Best` makes grommunio add the item's whole MIME content to the answer.
  """
  @spec get_item_body(String.t()) :: String.t()
  def get_item_body(item_id) when is_binary(item_id) do
    """
    <m:GetItem>
      <m:ItemShape>
        <t:BaseShape>IdOnly</t:BaseShape>
        <t:AdditionalProperties><t:FieldURI FieldURI="item:Body"/></t:AdditionalProperties>
      </m:ItemShape>
      <m:ItemIds><t:ItemId Id="#{XmlEscape.escape(item_id)}"/></m:ItemIds>
    </m:GetItem>
    """
  end

  @doc """
  Asks for one mailbox's busy intervals over a window.

  `GetUserAvailability` is the only EWS operation that expands a recurring
  series, so it is what decides busy time; `Exchange.FreeBusy` parses the
  answer.

  The `t:TimeZone` block is not decoration. Omitting it, or sending a partial
  one, makes the server answer an empty body carrying no fault and no response
  code, which is indistinguishable from a free calendar unless the reader
  refuses to read it as one. A bias of zero on the zone and on both rules puts
  it on UTC all year, which is what the window boundaries below are shifted
  into and what the answer comes back in.

  The two rules must still name different transitions. Exchange 2019 answers
  identical placeholder rules with the fault "The specified time zone isn't
  valid.", so the mailbox's busy time cannot be read at all, while this shape
  answers `NoError`; that fits .NET refusing an adjustment rule whose daylight
  period starts and ends at the same moment. grommunio accepts either form.
  The dates themselves carry no meaning, since a zero daylight bias makes
  every transition a no-op; they follow the UTC example in Microsoft's EWS
  documentation, which is the shape verified against Exchange 2019.

  `FreeBusy` is the view asked for rather than `Detailed`. The two return the
  same intervals with the same busy types, verified against a live server, and
  the server downgrades a `Detailed` request to `FreeBusy` anyway. `Detailed`
  differs only in asking a permissioned server for the meeting subjects,
  locations and item ids that `Exchange.FreeBusy` discards, so it costs
  mailbox content for nothing.

  `t:MergedFreeBusyIntervalInMinutes` is inert for that view: it sizes the
  merged bitmask only a `MergedOnly` view returns. It stays because the
  request verified against a live server carried it, and a schema deviation
  here is answered with an empty body and no fault, which is indistinguishable
  from a free calendar; trading a verified request for an unverified one to
  save a line is a bad bet.
  """
  @spec get_user_availability(String.t(), DateTime.t(), DateTime.t()) :: String.t()
  def get_user_availability(email, %DateTime{} = from, %DateTime{} = to)
      when is_binary(email) do
    """
    <m:GetUserAvailabilityRequest>
      <t:TimeZone>
        <t:Bias>0</t:Bias>
        <t:StandardTime>
          <t:Bias>0</t:Bias>
          <t:Time>02:00:00</t:Time>
          <t:DayOrder>5</t:DayOrder>
          <t:Month>10</t:Month>
          <t:DayOfWeek>Sunday</t:DayOfWeek>
        </t:StandardTime>
        <t:DaylightTime>
          <t:Bias>0</t:Bias>
          <t:Time>02:00:00</t:Time>
          <t:DayOrder>5</t:DayOrder>
          <t:Month>3</t:Month>
          <t:DayOfWeek>Sunday</t:DayOfWeek>
        </t:DaylightTime>
      </t:TimeZone>
      <m:MailboxDataArray>
        <t:MailboxData>
          <t:Email><t:Address>#{XmlEscape.escape(email)}</t:Address></t:Email>
          <t:AttendeeType>Required</t:AttendeeType>
        </t:MailboxData>
      </m:MailboxDataArray>
      <t:FreeBusyViewOptions>
        <t:TimeWindow>
          <t:StartTime>#{availability_window_time(from)}</t:StartTime>
          <t:EndTime>#{availability_window_time(to)}</t:EndTime>
        </t:TimeWindow>
        <t:MergedFreeBusyIntervalInMinutes>30</t:MergedFreeBusyIntervalInMinutes>
        <t:RequestedView>FreeBusy</t:RequestedView>
      </t:FreeBusyViewOptions>
    </m:GetUserAvailabilityRequest>
    """
  end

  @doc """
  Asks a folder for the changes since a sync state token.

  `sync_state` is the opaque token the previous call answered, or `nil` for the
  first call against a folder, which enumerates everything in it as `Create`
  changes.

  ## This operation has no time window

  Unlike `find_item/3`, `SyncFolderItems` takes no `CalendarView` and answers
  for the **whole folder**, however far outside the sync window an item falls.
  Bounding the result to the window is therefore the caller's job, after the
  fields are fetched; see `Exchange.ItemSync`.

  ## A token the server cannot read fails open

  A malformed or foreign token is not refused. A live server answered
  `NoError` to a token of arbitrary bytes and treated the request as though no
  token had been sent, re-enumerating the folder from scratch. That is the
  safe direction to fail — a full re-read rather than a silent "nothing
  changed" — and it is why nothing here tries to validate a stored token
  before sending it.
  """
  @spec sync_folder_items(:calendar | String.t(), String.t() | nil, pos_integer()) :: String.t()
  def sync_folder_items(folder, sync_state, max_changes)
      when (folder == :calendar or is_binary(folder)) and is_integer(max_changes) and
             max_changes > 0 do
    """
    <m:SyncFolderItems>
      <m:ItemShape><t:BaseShape>IdOnly</t:BaseShape></m:ItemShape>
      <m:SyncFolderId>#{folder_element(folder)}</m:SyncFolderId>
      #{sync_state_element(sync_state)}
      <m:MaxChangesReturned>#{max_changes}</m:MaxChangesReturned>
    </m:SyncFolderItems>
    """
  end

  defp sync_state_element(nil), do: ""

  defp sync_state_element(state) when is_binary(state),
    do: "<m:SyncState>#{XmlEscape.escape(state)}</m:SyncState>"

  @doc """
  Names a folder in a request: `:calendar` for the mailbox's default
  calendar, or an EWS folder id string. Shared with `Exchange.WriteRequests`.
  """
  @spec folder_element(:calendar | String.t()) :: String.t()
  def folder_element(:calendar), do: ~s(<t:DistinguishedFolderId Id="calendar"/>)
  def folder_element(id) when is_binary(id), do: ~s(<t:FolderId Id="#{XmlEscape.escape(id)}"/>)

  @doc """
  Renders an absolute instant as EWS wants it in a `CalendarView` bound and
  on an item's `t:Start`/`t:End`: in UTC, to the second, with a `Z` suffix.
  Shared with `Exchange.WriteRequests`.
  """
  @spec utc_instant(DateTime.t()) :: String.t()
  def utc_instant(%DateTime{} = datetime), do: datetime |> in_utc() |> DateTime.to_iso8601()

  # A `FreeBusyViewOptions` bound, unlike `utc_instant/1`, is an unqualified
  # local time, read in whatever zone the request's `t:TimeZone` block names.
  # That block names UTC, so the instant is right, but a `Z` suffix on it is a
  # schema violation and the naive rendering is what drops it.
  defp availability_window_time(datetime) do
    datetime |> in_utc() |> DateTime.to_naive() |> NaiveDateTime.to_iso8601()
  end

  # The shift normalises the caller's zone away; a zoned bound would otherwise
  # be rendered with its own offset. Shifting to `Etc/UTC` needs no timezone
  # database.
  defp in_utc(datetime) do
    datetime
    |> DateTime.shift_zone!("Etc/UTC")
    |> DateTime.truncate(:second)
  end
end
