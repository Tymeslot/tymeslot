defmodule Tymeslot.ExchangeFixtures do
  @moduledoc """
  Canned EWS SOAP responses, shared by the provider and worker tests.

  These are trimmed transcripts of what a live server returned, not invented
  shapes: the element set matches what `GetItem` with `BaseShape=Default`
  actually answers, including the absence of `UID` from `FindItem`, and the
  free/busy body is the one `GetUserAvailability` sends, which does not nest
  under `m:ResponseMessages` the way every other operation does.

  They live here rather than in one test file because the provider and the
  sync worker both read them, and two copies of a response shape drift: the
  copy that stops matching the server keeps its test green.
  """

  import Tymeslot.ExchangeCase, only: [named_values: 1, response_envelope: 2, soap_envelope: 1]

  @item_id "item-1"
  @change_key "ck-1"
  @sync_state "sync-state-1"

  @doc """
  A `FindItem` response listing the given `{item_id, change_key}` pairs.

  `FindItem` is asked for `BaseShape=IdOnly`, so an id and a change key is
  genuinely all a real response carries here.
  """
  @spec find_item_response([{String.t(), String.t()}]) :: String.t()
  def find_item_response(ids \\ [{@item_id, @change_key}]) do
    items =
      Enum.map_join(ids, "\n", fn {id, change_key} ->
        ~s(<t:CalendarItem><t:ItemId Id="#{id}" ChangeKey="#{change_key}"/></t:CalendarItem>)
      end)

    response_envelope("FindItem", "<m:RootFolder><t:Items>#{items}</t:Items></m:RootFolder>")
  end

  @doc "A `FindItem` response over a range holding no events."
  @spec empty_find_item_response() :: String.t()
  def empty_find_item_response do
    response_envelope("FindItem", "<m:RootFolder><t:Items/></m:RootFolder>")
  end

  @doc """
  A response to `operation` whose single response message failed with `code`.

  Built by hand rather than through `response_envelope/2`, which always
  states `NoError`. A failed message carries no payload at all — no
  `m:RootFolder`, no `m:Items` — which is exactly the shape that reads as an
  empty calendar to anything not checking the response code. `values` is what
  the message adds to its code (`ExchangeCase.named_values/1`).
  """
  @spec failed_response(String.t(), String.t(), [{String.t(), term()}]) :: String.t()
  def failed_response(operation, code, values \\ []) do
    soap_envelope("""
    <m:#{operation}Response>
        <m:ResponseMessages>
          #{failed_message(operation, code, values)}
        </m:ResponseMessages>
      </m:#{operation}Response>
    """)
  end

  @doc """
  A `GetItem` response carrying one timed event.

  `overrides` replaces any of `:id`, `:change_key`, `:subject`, `:uid`,
  `:start`, `:end` and `:calendar_item_type`; the last is omitted entirely
  unless given, matching a server that does not answer it. `id_only: true`
  answers the item id alone, as a server ignoring `t:AdditionalProperties`
  would.
  """
  @spec get_item_response(keyword()) :: String.t()
  def get_item_response(overrides \\ []) do
    response_envelope("GetItem", "<m:Items>#{calendar_item(overrides)}</m:Items>")
  end

  @doc """
  A `GetItem` response answering one response message per entry.

  `GetItem` states an outcome per requested id, so a real batch can be partly
  successful. An entry is `{:ok, overrides}` for a message carrying one
  calendar item (`overrides` as `get_item_response/1` takes them), or
  `{:error, code}` for one that failed and therefore carries no `m:Items`.
  """
  @spec get_item_batch_response([{:ok, keyword()} | {:error, String.t()}]) :: String.t()
  def get_item_batch_response(entries) do
    soap_envelope("""
    <m:GetItemResponse>
        <m:ResponseMessages>
          #{Enum.map_join(entries, "\n", &get_item_message/1)}
        </m:ResponseMessages>
      </m:GetItemResponse>
    """)
  end

  @doc "A `FindFolder` response listing the default Calendar folder."
  @spec find_folder_response() :: String.t()
  def find_folder_response do
    response_envelope("FindFolder", """
    <m:RootFolder><t:Folders>
                  <t:CalendarFolder>
                    <t:FolderId Id="cal-1" ChangeKey="fck-1"/>
                    <t:DisplayName>Calendar</t:DisplayName>
                  </t:CalendarFolder>
                </t:Folders></m:RootFolder>
    """)
  end

  @doc """
  A `GetFolder` response carrying the default calendar of another mailbox.

  `create_contents` is the folder's `CreateContents` right as the server
  states it; `nil` answers no `t:EffectiveRights` at all, as a server that
  does not implement the property does.
  """
  @spec get_folder_response(String.t(), String.t(), boolean() | nil) :: String.t()
  def get_folder_response(folder_id, display_name, create_contents \\ true) do
    response_envelope("GetFolder", """
    <m:Folders>
      <t:CalendarFolder>
        <t:FolderId Id="#{folder_id}" ChangeKey="ck-#{folder_id}"/>
        <t:DisplayName>#{display_name}</t:DisplayName>
        #{effective_rights(create_contents)}
      </t:CalendarFolder>
    </m:Folders>
    """)
  end

  defp effective_rights(nil), do: ""

  defp effective_rights(create_contents) do
    """
    <t:EffectiveRights>
      <t:CreateAssociated>false</t:CreateAssociated>
      <t:CreateContents>#{create_contents}</t:CreateContents>
      <t:CreateHierarchy>false</t:CreateHierarchy>
      <t:Delete>#{create_contents}</t:Delete>
      <t:Modify>#{create_contents}</t:Modify>
      <t:Read>true</t:Read>
    </t:EffectiveRights>
    """
  end

  @doc """
  A `ResolveNames` response listing one directory mailbox per
  `{name, address}` candidate.

  A server states the outcome by the number of candidates: none is the
  failure `ErrorNameResolutionNoResults`, one is `NoError`, and several is
  the warning `ErrorNameResolutionMultipleResults`, whose message still
  carries every candidate.
  """
  @spec resolve_names_response([{String.t(), String.t()}]) :: String.t()
  def resolve_names_response([]),
    do: failed_response("ResolveNames", "ErrorNameResolutionNoResults")

  def resolve_names_response(candidates) do
    {class, code} =
      case candidates do
        [_one] -> {"Success", "NoError"}
        _several -> {"Warning", "ErrorNameResolutionMultipleResults"}
      end

    soap_envelope("""
    <m:ResolveNamesResponse>
        <m:ResponseMessages>
          <m:ResolveNamesResponseMessage ResponseClass="#{class}">
            <m:ResponseCode>#{code}</m:ResponseCode>
            <m:ResolutionSet TotalItemsInView="#{length(candidates)}" IncludesLastItemInRange="true">
              #{Enum.map_join(candidates, "\n", &resolution/1)}
            </m:ResolutionSet>
          </m:ResolveNamesResponseMessage>
        </m:ResponseMessages>
      </m:ResolveNamesResponse>
    """)
  end

  defp resolution({name, address}) do
    """
    <t:Resolution>
      <t:Mailbox>
        <t:Name>#{name}</t:Name>
        <t:EmailAddress>#{address}</t:EmailAddress>
        <t:RoutingType>SMTP</t:RoutingType>
        <t:MailboxType>Mailbox</t:MailboxType>
      </t:Mailbox>
    </t:Resolution>
    """
  end

  @doc """
  The answer to a discovery request, chosen by the operation it names.

  A `GetFolder` is answered with the response `delegated` holds under the
  mailbox address it asks about, a `ResolveNames` with the response `names`
  holds under the address it asks about (a directory that knows nobody there
  when it holds none), and anything else (the login's own `FindFolder`) with
  `own`. Routing on the request rather than counting calls keeps a stub
  correct however many mailboxes a test lists. Shared by the Req.Test and the
  `HTTPClientMock` stubs, which both see the request body.
  """
  @spec discovery_response(
          String.t(),
          String.t(),
          %{String.t() => String.t()},
          %{String.t() => String.t()}
        ) :: String.t()
  def discovery_response(request_body, own, delegated, names \\ %{}) do
    cond do
      address = requested(~r|<m:ResolveNames\b.*<m:UnresolvedEntry>([^<]+)<|s, request_body) ->
        Map.get_lazy(names, address, fn -> resolve_names_response([]) end)

      address =
          requested(~r|<m:GetFolder>.*<t:EmailAddress>([^<]+)</t:EmailAddress>|s, request_body) ->
        Map.fetch!(delegated, address)

      true ->
        own
    end
  end

  defp requested(pattern, request_body) do
    case Regex.run(pattern, request_body) do
      [_match, address] -> address
      nil -> nil
    end
  end

  @doc """
  A `SyncFolderItems` response carrying one change per entry.

  An entry is `{:create, id}`, `{:update, id}` or `{:delete, id}`. `sync_state`
  is the token the response hands back, and `last?` its
  `IncludesLastItemInRange`, which is what tells a caller whether another page
  is waiting.

  `IdOnly` is what the operation is asked for, so an id (and a change key on a
  create or update) is genuinely all a real response carries here; a delete
  carries no change key at all.
  """
  @spec sync_folder_items_response([{:create | :update | :delete, String.t()}], keyword()) ::
          String.t()
  def sync_folder_items_response(entries \\ [], opts \\ []) do
    sync_state = Keyword.get(opts, :sync_state, @sync_state)
    last? = Keyword.get(opts, :last?, true)

    response_envelope("SyncFolderItems", """
    <m:SyncState>#{sync_state}</m:SyncState>
    <m:IncludesLastItemInRange>#{last?}</m:IncludesLastItemInRange>
    <m:Changes>#{Enum.map_join(entries, "\n", &sync_change/1)}</m:Changes>
    """)
  end

  @doc "The token `sync_folder_items_response/2` hands back by default."
  @spec sync_state() :: String.t()
  def sync_state, do: @sync_state

  @doc """
  A `GetUserAvailability` response carrying one busy interval per
  `{start_time, end_time}` pair.

  Its body sits directly under the operation element rather than under
  `m:ResponseMessages`, which is the shape a real server sends and the reason
  `Exchange.FreeBusy` cannot reuse `Soap.response_messages/2`.
  """
  @spec availability_response([{String.t(), String.t()}]) :: String.t()
  def availability_response(intervals \\ [{"2026-09-01T10:00:00Z", "2026-09-01T11:00:00Z"}]) do
    events =
      Enum.map_join(intervals, "\n", fn {start_at, end_at} ->
        """
        <t:CalendarEvent>
          <t:StartTime>#{start_at}</t:StartTime>
          <t:EndTime>#{end_at}</t:EndTime>
          <t:BusyType>Busy</t:BusyType>
        </t:CalendarEvent>
        """
      end)

    availability_envelope("""
    <m:FreeBusyResponseArray><m:FreeBusyResponse>
        <m:ResponseMessage ResponseClass="Success">
          <m:ResponseCode>NoError</m:ResponseCode>
        </m:ResponseMessage>
        <m:FreeBusyView>
          <t:FreeBusyViewType>FreeBusy</t:FreeBusyViewType>
          <t:CalendarEventArray>#{events}</t:CalendarEventArray>
        </m:FreeBusyView>
      </m:FreeBusyResponse></m:FreeBusyResponseArray>
    """)
  end

  @doc """
  The answer a server gives to a `GetUserAvailability` whose `t:TimeZone`
  block it could not use: an empty body, no fault, no response code.

  Indistinguishable from a free mailbox unless the reader refuses to read it
  as one, which is why it is a fixture rather than a hypothetical.
  """
  @spec empty_availability_response() :: String.t()
  def empty_availability_response, do: availability_envelope("")

  @doc """
  A `GetUserAvailability` response refusing its one mailbox with `code`, as a
  server answers for a mailbox it does not have (`ErrorMailRecipientNotFound`)
  or whose free/busy the login may not read (`ErrorNoFreeBusyAccess`).
  """
  @spec refused_availability_response(String.t()) :: String.t()
  def refused_availability_response(code) do
    availability_envelope("""
    <m:FreeBusyResponseArray><m:FreeBusyResponse>
        <m:ResponseMessage ResponseClass="Error">
          <m:ResponseCode>#{code}</m:ResponseCode>
        </m:ResponseMessage>
      </m:FreeBusyResponse></m:FreeBusyResponseArray>
    """)
  end

  defp sync_change({:delete, id}), do: ~s(<t:Delete><t:ItemId Id="#{id}"/></t:Delete>)

  defp sync_change({kind, id}) when kind in [:create, :update] do
    tag = kind |> Atom.to_string() |> String.capitalize()

    ~s(<t:#{tag}><t:CalendarItem><t:ItemId Id="#{id}" ChangeKey="#{@change_key}"/></t:CalendarItem></t:#{tag}>)
  end

  defp availability_envelope(body) do
    soap_envelope("<m:GetUserAvailabilityResponse>#{body}</m:GetUserAvailabilityResponse>")
  end

  defp get_item_message({:ok, overrides}) do
    """
    <m:GetItemResponseMessage ResponseClass="Success">
      <m:ResponseCode>NoError</m:ResponseCode>
      <m:Items>#{calendar_item(overrides)}</m:Items>
    </m:GetItemResponseMessage>
    """
  end

  defp get_item_message({:error, code}), do: failed_message("GetItem", code)

  defp failed_message(operation, code, values \\ []) do
    """
    <m:#{operation}ResponseMessage ResponseClass="Error">
      <m:ResponseCode>#{code}</m:ResponseCode>
      <m:MessageXml>#{named_values(values)}</m:MessageXml>
    </m:#{operation}ResponseMessage>
    """
  end

  defp calendar_item(overrides) do
    if overrides[:id_only], do: bare_item(overrides), else: full_item(overrides)
  end

  defp bare_item(overrides) do
    """
    <t:CalendarItem>
      <t:ItemId Id="#{overrides[:id] || @item_id}" ChangeKey="#{@change_key}"/>
    </t:CalendarItem>
    """
  end

  defp full_item(overrides) do
    fields =
      Keyword.merge(
        [
          id: @item_id,
          change_key: @change_key,
          subject: "Standup",
          uid: "uid-1",
          start: "2026-09-01T10:00:00Z",
          end: "2026-09-01T11:00:00Z",
          calendar_item_type: nil
        ],
        overrides
      )

    """
    <t:CalendarItem>
      <t:ItemId Id="#{fields[:id]}" ChangeKey="#{fields[:change_key]}"/>
      <t:Subject>#{fields[:subject]}</t:Subject>
      <t:UID>#{fields[:uid]}</t:UID>
      <t:Start>#{fields[:start]}</t:Start>
      <t:End>#{fields[:end]}</t:End>
      <t:IsAllDayEvent>false</t:IsAllDayEvent>
      <t:LegacyFreeBusyStatus>Busy</t:LegacyFreeBusyStatus>
      #{item_type_element(fields[:calendar_item_type])}
    </t:CalendarItem>
    """
  end

  defp item_type_element(nil), do: ""
  defp item_type_element(type), do: "<t:CalendarItemType>#{type}</t:CalendarItemType>"
end
