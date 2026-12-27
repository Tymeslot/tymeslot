defmodule Tymeslot.ExchangeMailbox do
  @moduledoc """
  A stateful EWS server for one test: a mailbox the code under test writes to
  and reads back over the stubbed HTTP boundary.

  It stands in for what a canned response cannot: an id it never issued is
  refused with `ErrorItemNotFound`, an update changes only the fields it names,
  and a sync reads back what the writes left. As on a live server the iCalendar
  UID is its own, not the caller's.

  Notes follow grommunio, checked by `ExchangeIntegrationTest`: text (`"Body"`)
  and HTML (`"HtmlBody"`) are kept side by side, a write replaces only the form
  it is in, a read asking for neither answers the HTML one first, and deleting `item:Body` is
  accepted and does nothing.

  `GetUserAvailability` is answered from the main calendar's items, so a moved
  item frees its old time and the second calendar's never block. Another
  person's mailbox the login can open (`share/4`) is answered from the items
  of its own calendar folder.

  `FindFolder` lists the calendar folders of the login's own mailbox: the
  integration's two, and any `add_folder/3` adds. A move (`move/3`) gives an
  item a new id and keeps its UID, as a live server does.

  `FindItem` answers the folder's items its `CalendarView` overlaps, earliest
  first, all of them unless `limit_find/3` sets a `FindCountLimit`; a view cut
  short says so with `IncludesLastItemInRange="false"`, or is refused.
  One with a restriction instead answers the items of the folder marked with the
  creation key it names, whatever their times, and says what they are marked
  with.
  """

  import Tymeslot.Factory

  alias Ecto.Changeset
  alias ExUnit.Callbacks
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.ExchangeSyncStubs
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.ClockHelpers

  @base_url "https://mail.example.com/EWS/Exchange.asmx"

  @fields ~w(Subject Body Location Start End IsAllDayEvent LegacyFreeBusyStatus ReminderIsSet
             ReminderMinutesBeforeStart)

  @doc "Starts an empty mailbox and answers the test's EWS requests from it."
  @spec start() :: pid()
  def start do
    {:ok, mailbox} =
      Callbacks.start_supervised(
        {Agent,
         fn ->
           %{
             items: %{},
             log: [],
             next: 1,
             requests: [],
             fail: nil,
             dropped: nil,
             failing: nil,
             lost: nil,
             faulted: nil,
             restricts: true,
             find_limit: nil,
             past_limit: :cut,
             seconds_taken: 0,
             folders: %{"main-folder" => true, "second-folder" => true},
             calendars: %{"user@example.com" => "main-folder"}
           }
         end}
      )

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)

      take_time(mailbox)

      case Agent.get_and_update(mailbox, &respond(record(&1, body), body)) do
        {:transport_error, reason} ->
          ReqTest.transport_error(conn, reason)

        {:fault, message} ->
          conn
          |> Conn.put_resp_content_type("text/xml")
          |> Conn.resp(500, ExchangeCase.fault_envelope(message))

        {:status, status} ->
          Conn.resp(conn, status, "<html><body>Error</body></html>")

        response ->
          conn |> Conn.put_resp_content_type("text/xml") |> Conn.resp(200, response)
      end
    end)

    mailbox
  end

  @doc "An Exchange integration on the mailbox, with a main and a second calendar."
  @spec integration(struct()) :: struct()
  def integration(user) do
    insert(:calendar_integration,
      user: user,
      provider: "exchange",
      base_url: @base_url,
      username_encrypted: Encryption.encrypt("user@example.com"),
      password_encrypted: Encryption.encrypt("secret"),
      provider_account_email: "user@example.com",
      default_booking_calendar_id: "main-folder",
      calendar_list: [
        %CalendarEntry{
          id: "main-folder",
          name: "Calendar",
          selected: true,
          read_only: false,
          primary: true
        },
        %CalendarEntry{id: "second-folder", name: "Second", selected: true, read_only: false}
      ]
    )
  end

  @doc """
  Lets the integration's login open `address`'s mailbox, whose calendar is
  the folder `folder`: lists that calendar on the integration, selected and
  blocking, and answers the mailbox's busy times from the folder's items.
  """
  @spec share(pid(), struct(), String.t(), String.t()) :: struct()
  def share(mailbox, integration, address, folder) do
    Agent.update(mailbox, &put_in(&1, [:calendars, address], folder))

    entry = %CalendarEntry{
      id: folder,
      name: "Calendar",
      selected: true,
      read_only: false,
      owner_address: address
    }

    integration
    |> Changeset.change(
      calendar_list: integration.calendar_list ++ [entry],
      delegated_mailboxes: (integration.delegated_mailboxes || []) ++ [address]
    )
    |> Repo.update!()
  end

  @doc """
  Puts an item in the main calendar, or in `folder`, as Outlook would, and
  answers its id.
  """
  @spec put(pid(), map(), String.t()) :: String.t()
  def put(mailbox, fields, folder \\ "main-folder") do
    Agent.get_and_update(mailbox, fn state -> add(state, folder, fields) end)
  end

  @doc """
  Puts `count` hour-long items in `folder`, ten days apart and the last ten
  days before `before`, which a `FindItem` reaching back before them answers
  ahead of anything later. With `:at_once` they all start at `before`.
  """
  @spec crowd(pid(), String.t(), DateTime.t(), pos_integer(), :spread | :at_once) :: :ok
  def crowd(mailbox, folder, before, count, times \\ :spread) do
    days_apart = if times == :spread, do: 10, else: 0

    for step <- 1..count do
      start = DateTime.add(before, -days_apart * step, :day)
      finish = DateTime.add(start, 1, :hour)

      fields = %{
        "Subject" => "Earlier",
        "Start" => DateTime.to_iso8601(start),
        "End" => DateTime.to_iso8601(finish)
      }

      put(mailbox, fields, folder)
    end

    :ok
  end

  @doc """
  Adds a calendar folder to the login's mailbox, one the integration does
  not list; `writable: false` makes it one the login can only read.
  """
  @spec add_folder(pid(), String.t(), keyword()) :: :ok
  def add_folder(mailbox, folder, opts \\ []),
    do: Agent.update(mailbox, &put_in(&1, [:folders, folder], Keyword.get(opts, :writable, true)))

  @doc """
  Moves an item to `folder` as Outlook would: it gets a new id there and
  keeps its iCalendar UID. Answers the new id.
  """
  @spec move(pid(), String.t(), String.t()) :: String.t()
  def move(mailbox, id, folder) do
    Agent.get_and_update(mailbox, fn state ->
      {item, state} = take(state, id)
      add(state, folder, Map.delete(item, :folder))
    end)
  end

  @doc "Deletes an item as Outlook would."
  @spec remove(pid(), String.t()) :: :ok
  def remove(mailbox, id), do: Agent.update(mailbox, &(&1 |> take(id) |> elem(1)))

  @doc "Changes an item as Outlook would."
  @spec change(pid(), String.t(), map()) :: :ok
  def change(mailbox, id, fields), do: Agent.update(mailbox, &merge(&1, id, fields))

  @doc """
  Refuses every request naming `operation` with `code`, or only those that
  name the folder `folder`.
  """
  @spec refuse(pid(), String.t(), String.t(), String.t() | nil) :: :ok
  def refuse(mailbox, operation, code, folder \\ nil),
    do: Agent.update(mailbox, &%{&1 | fail: {operation, code, folder}})

  @doc "Answers every request naming `operation` with a bare HTTP `status`, as a proxy does."
  @spec fail(pid(), String.t(), pos_integer()) :: :ok
  def fail(mailbox, operation, status),
    do: Agent.update(mailbox, &%{&1 | failing: {operation, status}})

  @doc "Ends what `refuse/4` and `fail/3` began."
  @spec recover(pid()) :: :ok
  def recover(mailbox), do: Agent.update(mailbox, &%{&1 | fail: nil, failing: nil})

  @doc "Times out the next request naming `operation`, as a server that never answers."
  @spec drop(pid(), String.t()) :: :ok
  def drop(mailbox, operation), do: Agent.update(mailbox, &%{&1 | dropped: operation})

  @doc "Carries out the next request naming `operation`, and loses the answer to a timeout."
  @spec lose_answer(pid(), String.t()) :: :ok
  def lose_answer(mailbox, operation), do: Agent.update(mailbox, &%{&1 | lost: operation})

  @doc "Answers every request naming `operation` with a fault, as one the server cannot read."
  @spec fault(pid(), String.t()) :: :ok
  def fault(mailbox, operation), do: Agent.update(mailbox, &%{&1 | faulted: operation})

  @doc "Answers a restricted `FindItem` with every item of the folder."
  @spec ignore_restrictions(pid()) :: :ok
  def ignore_restrictions(mailbox), do: Agent.update(mailbox, &%{&1 | restricts: false})

  @doc """
  Answers at most `count` items to a `FindItem`, as a server's
  `FindCountLimit`: a view that has more is cut short (`:cut`) or refused with
  `ErrorExceededFindCountLimit` (`:refused`).
  """
  @spec limit_find(pid(), pos_integer(), :cut | :refused) :: :ok
  def limit_find(mailbox, count, past_limit \\ :cut),
    do: Agent.update(mailbox, &%{&1 | find_limit: count, past_limit: past_limit})

  @doc "Moves the test's clock on by `seconds` with each request, as a slow server does."
  @spec slow_down(pid(), pos_integer()) :: :ok
  def slow_down(mailbox, seconds), do: Agent.update(mailbox, &%{&1 | seconds_taken: seconds})

  @doc "The mailbox's items by id, each a map of EWS element names."
  @spec items(pid()) :: %{String.t() => map()}
  def items(mailbox), do: Agent.get(mailbox, & &1.items)

  @doc "The bodies of the requests of `operation`, oldest first."
  @spec requests(pid(), String.t()) :: [String.t()]
  def requests(mailbox, operation) do
    mailbox
    |> Agent.get(&Enum.reverse(&1.requests))
    |> Enum.filter(&(&1 =~ "<m:#{operation}"))
  end

  defp take_time(mailbox) do
    case Agent.get(mailbox, & &1.seconds_taken) do
      0 -> :ok
      seconds -> ClockHelpers.advance_clock(seconds)
    end
  end

  defp record(state, body), do: %{state | requests: [body | state.requests]}

  defp respond(%{failing: {operation, status}} = state, body) do
    if body =~ "<m:#{operation}",
      do: {{:status, status}, state},
      else: answer(state, body)
  end

  defp respond(%{dropped: operation} = state, body) when is_binary(operation) do
    if body =~ "<m:#{operation}",
      do: {{:transport_error, :timeout}, %{state | dropped: nil}},
      else: answer(state, body)
  end

  defp respond(%{lost: operation} = state, body) when is_binary(operation) do
    if body =~ "<m:#{operation}" do
      {_response, state} = answer(state, body)
      {{:transport_error, :timeout}, %{state | lost: nil}}
    else
      answer(state, body)
    end
  end

  defp respond(%{faulted: operation} = state, body) when is_binary(operation) do
    if body =~ "<m:#{operation}",
      do: {{:fault, "The request failed schema validation."}, state},
      else: answer(state, body)
  end

  defp respond(state, body), do: answer(state, body)

  defp answer(%{fail: {operation, code, folder}} = state, body) do
    if body =~ "<m:#{operation}" and (folder == nil or body =~ ~s(Id="#{folder}")),
      do: {ExchangeFixtures.failed_response(operation, code), state},
      else: answer(%{state | fail: nil}, body, state.fail)
  end

  defp answer(state, body), do: answer(state, body, nil)

  defp answer(state, body, fail) do
    {response, state} = handle(operation(body), body, state)
    {response, %{state | fail: fail}}
  end

  defp operation(body) do
    [_match, operation] = Regex.run(~r/<s(?:oap)?:Body>\s*<m:(\w+)/, body)
    operation
  end

  defp handle("CreateItem", body, state) do
    [_match, folder] = Regex.run(~r/<m:SavedItemFolderId>.*? Id="([^"]+)"/s, body)
    marked = Map.put(sent_fields(body), :creation_key, sent_creation_key(body))
    {id, state} = add(state, folder, marked)

    {items_response("CreateItem", ~s(<t:CalendarItem><t:ItemId Id="#{id}"/></t:CalendarItem>)),
     state}
  end

  defp handle("UpdateItem", body, state) do
    with_item("UpdateItem", body, state, fn id ->
      cleared =
        for [_match, name] <-
              Regex.scan(~r/<t:DeleteItemField><t:FieldURI FieldURI="\w+:(\w+)"/, body),
            name != "Body",
            into: %{},
            do: {name, ""}

      {ExchangeCase.response_envelope("UpdateItem"),
       merge(state, id, Map.merge(sent_fields(body), cleared))}
    end)
  end

  defp handle("DeleteItem", body, state) do
    with_item("DeleteItem", body, state, fn id ->
      {_item, state} = take(state, id)
      {ExchangeCase.response_envelope("DeleteItem"), state}
    end)
  end

  defp handle("FindFolder", _body, state) do
    folders =
      for {id, writable} <- state.folders do
        ~s(<t:CalendarFolder><t:FolderId Id="#{id}"/><t:DisplayName>#{id}</t:DisplayName>) <>
          ~s(<t:EffectiveRights><t:CreateContents>#{writable}</t:CreateContents>) <>
          ~s(</t:EffectiveRights></t:CalendarFolder>)
      end

    {ExchangeCase.response_envelope(
       "FindFolder",
       "<m:RootFolder><t:Folders>#{Enum.join(folders)}</t:Folders></m:RootFolder>"
     ), state}
  end

  defp handle("GetItem", body, state) do
    body_only? = body =~ ~s(FieldURI="item:Body")

    with_item("GetItem", body, state, fn _first ->
      items =
        for id <- item_ids(body), item = state.items[id] do
          if body_only?,
            do: item_xml(id, %{}, body_xml(item, body =~ "<t:BodyType>Text<")),
            else: item_xml(id, Map.drop(item, ["Body", "HtmlBody"]))
        end

      {items_response("GetItem", Enum.join(items)), state}
    end)
  end

  defp handle("FindItem", body, state) do
    if body =~ "<m:Restriction>",
      do: {marked_items(body, state), state},
      else: {items_in_view(body, state), state}
  end

  # The token is how much of the change log has been read.
  defp handle("SyncFolderItems", body, state) do
    read =
      case Regex.run(~r/<m:SyncState>(\d+)</, body) do
        [_match, read] -> String.to_integer(read)
        nil -> 0
      end

    changes =
      for {kind, id, folder} <- Enum.drop(state.log, read),
          body =~ ~s(Id="#{folder}"),
          do: {kind, id}

    {ExchangeFixtures.sync_folder_items_response(changes, sync_state: "#{length(state.log)}"),
     state}
  end

  defp handle("GetUserAvailabilityRequest", body, state) do
    [_match, address] = Regex.run(~r/<t:Address>([^<]+)</, body)
    folder = Map.fetch!(state.calendars, address)

    busy =
      for {_id, %{:folder => ^folder, "LegacyFreeBusyStatus" => "Busy"} = i} <- state.items,
          do: {i["Start"], i["End"]}

    {ExchangeSyncStubs.availability_response(body, busy), state}
  end

  defp marked_items(body, state) do
    [_match, wanted] = Regex.run(~r/<t:Constant Value="([^"]+)"/, body)

    items =
      for {id, %{folder: folder} = item} <- state.items,
          body =~ ~s(Id="#{folder}"),
          key = item[:creation_key],
          key == wanted or not state.restricts,
          do:
            ~s(<t:CalendarItem><t:ItemId Id="#{id}" ChangeKey="ck"/><t:ExtendedProperty>) <>
              "<t:Value>#{key}</t:Value></t:ExtendedProperty></t:CalendarItem>"

    ExchangeCase.response_envelope(
      "FindItem",
      "<m:RootFolder><t:Items>#{Enum.join(items)}</t:Items></m:RootFolder>"
    )
  end

  defp items_in_view(body, state) do
    view = calendar_view(body)

    in_view =
      for {id, %{folder: folder} = item} <- state.items,
          body =~ ~s(Id="#{folder}"),
          overlaps?(item, view),
          do: {id, item}

    {answered, cut} =
      in_view
      |> Enum.sort_by(fn {_id, item} -> item["Start"] end)
      |> Enum.split(state.find_limit || length(in_view))

    if cut != [] and state.past_limit == :refused,
      do: ExchangeFixtures.failed_response("FindItem", "ErrorExceededFindCountLimit"),
      else: find_item_answer(answered, cut == [])
  end

  defp find_item_answer(answered, whole?) do
    items =
      Enum.map_join(answered, fn {id, _item} ->
        ~s(<t:CalendarItem><t:ItemId Id="#{id}" ChangeKey="ck"/></t:CalendarItem>)
      end)

    ExchangeCase.response_envelope(
      "FindItem",
      ~s(<m:RootFolder IncludesLastItemInRange="#{whole?}">) <>
        "<t:Items>#{items}</t:Items></m:RootFolder>"
    )
  end

  defp with_item(operation, body, state, fun) do
    case Enum.find(item_ids(body), &Map.has_key?(state.items, &1)) do
      nil -> {ExchangeFixtures.failed_response(operation, "ErrorItemNotFound"), state}
      id -> fun.(id)
    end
  end

  defp calendar_view(body) do
    [_match, from, to] =
      Regex.run(~r/<m:CalendarView StartDate="([^"]+)" EndDate="([^"]+)"/, body)

    {instant(from), instant(to)}
  end

  # An item without both times is in every view.
  defp overlaps?(item, {from, to}) do
    case {instant(item["Start"]), instant(item["End"])} do
      {%DateTime{} = start, %DateTime{} = finish} ->
        DateTime.before?(start, to) and DateTime.after?(finish, from)

      _untimed ->
        true
    end
  end

  defp instant(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, instant, _offset} -> instant
      {:error, _reason} -> nil
    end
  end

  defp instant(_value), do: nil

  defp item_ids(body),
    do: ~r/<t:ItemId Id="([^"]+)"/ |> Regex.scan(body) |> Enum.map(&List.last/1)

  defp sent_fields(body) do
    for name <- @fields,
        [_match, value] <- [Regex.run(~r/<t:#{name}(?: [^>]*)?>([^<]*)<\/t:#{name}>/, body)],
        into: %{},
        do: {if(html_body?(name, body), do: "HtmlBody", else: name), value}
  end

  defp sent_creation_key(body) do
    case Regex.run(~r/<t:ExtendedProperty>.*?<t:Value>([^<]+)</s, body) do
      [_match, key] -> key
      nil -> nil
    end
  end

  defp html_body?(name, body), do: name == "Body" and body =~ ~s(<t:Body BodyType="HTML">)

  defp body_xml(%{"HtmlBody" => html}, false = _text_only?),
    do: ~s(<t:Body BodyType="HTML">#{html}</t:Body>)

  defp body_xml(item, _text_only?), do: ~s(<t:Body BodyType="Text">#{item["Body"]}</t:Body>)

  defp add(state, folder, fields) do
    id = "item-#{state.next}"

    item =
      Map.merge(
        %{
          :folder => folder,
          "UID" => "ical-#{state.next}",
          "CalendarItemType" => "Single",
          "IsAllDayEvent" => "false",
          "LegacyFreeBusyStatus" => "Busy"
        },
        fields
      )

    {id,
     %{
       state
       | items: Map.put(state.items, id, item),
         next: state.next + 1,
         log: state.log ++ [{:create, id, folder}]
     }}
  end

  defp merge(state, id, fields) do
    %{
      state
      | items: Map.update!(state.items, id, &Map.merge(&1, fields)),
        log: state.log ++ [{:update, id, folder(state, id)}]
    }
  end

  defp take(state, id) do
    {item, items} = Map.pop!(state.items, id)
    {item, %{state | items: items, log: state.log ++ [{:delete, id, item.folder}]}}
  end

  defp folder(state, id), do: state.items[id].folder

  defp items_response(operation, items),
    do: ExchangeCase.response_envelope(operation, "<m:Items>#{items}</m:Items>")

  defp item_xml(id, item, body \\ "") do
    fields = for {name, value} when is_binary(name) <- item, do: "<t:#{name}>#{value}</t:#{name}>"
    ~s(<t:CalendarItem><t:ItemId Id="#{id}" ChangeKey="ck"/>#{body}#{fields}</t:CalendarItem>)
  end
end
