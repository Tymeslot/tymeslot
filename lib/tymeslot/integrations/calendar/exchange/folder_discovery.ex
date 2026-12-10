defmodule Tymeslot.Integrations.Calendar.Exchange.FolderDiscovery do
  @moduledoc """
  Turns `FindFolder` and `GetFolder` responses into `CalendarEntry` structs.

  A `Deep` traversal from `msgfolderroot` returns every folder in the
  login's own mailbox, so calendars are picked out by element name
  (`t:CalendarFolder`) rather than by guessing from the display name. A
  mailbox delegated to the login answers a `GetFolder` on its default
  calendar instead, which `parse_calendar_folder/2` reads into one entry
  carrying that mailbox's address as its owner. Every property except the
  folder id is treated as optional, for the reason `Exchange.EventNormaliser`
  documents: a live server drops properties it does not implement rather than
  faulting, so a missing element carries no signal about the request.

  ## A failed response message fails the call

  Both requests name one folder and so get one response message back.
  Skipping a message that did not succeed would answer `{:ok, []}` for a
  mailbox that could not be enumerated at all, which the caller cannot tell
  apart from a mailbox holding no calendars and would persist as an emptied
  calendar list. `Soap.require_success/2` surfaces the response code instead,
  so the failure stays visible and callers can map it (`ErrorAccessDenied` and
  `ErrorNonExistentMailbox` being the ones an operator actually hits).

  ## Read-only only when the server says so

  `read_only: true` means "the server says this calendar cannot be written",
  and both requests ask for `folder:EffectiveRights` so that it can say so: a
  folder whose `CreateContents` right is `false` is one the login may read
  but not book into, the usual case for a calendar a colleague shared. A
  server that answers no rights at all leaves the flag `false`, since setting
  it would be asserting something the server never stated.
  """

  # Only the sigil: every xpath goes through `Soap.xpath/2,3`, which binds the
  # EWS namespace prefixes onto the spec and onto every subspec.
  import SweetXml, only: [sigil_x: 2]

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.Exchange.Soap

  require Logger

  @type error_reason :: Soap.failure()

  # A FindFolder response carries no marker for the mailbox's default
  # calendar: `DistinguishedFolderId` is a request-only element, and the
  # Default folder shape returns nothing else that singles one out. Short of a
  # second round trip (a `GetFolder` on `DistinguishedFolderId Id="calendar"`,
  # whose folder id could then be matched against these), the display name is
  # the only signal, and Exchange localises it: a German mailbox names its
  # default calendar "Kalender". A mailbox holding exactly one calendar folder
  # therefore needs no name match at all, since the default calendar cannot be
  # deleted and so must be that folder. Anything else leaves no primary, which
  # callers already treat as "unknown" rather than as a confirmed negative.
  @primary_display_name "Calendar"

  @doc """
  Extracts every calendar folder from a parsed `FindFolder` response.
  """
  @spec parse_calendars(Soap.document()) ::
          {:ok, [CalendarEntry.t()]} | {:error, error_reason()}
  def parse_calendars(doc) do
    case Soap.require_success(doc, "FindFolderResponseMessage") do
      {:ok, messages} -> {:ok, messages |> Enum.flat_map(&calendar_folders/1) |> to_entries()}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Reads the calendar folder a `GetFolder` response carries as the default
  calendar of the mailbox at `address`.

  The entry names `address` as its owner and is never primary: primary marks
  the login's own default calendar.
  """
  @spec parse_calendar_folder(Soap.document(), String.t()) ::
          {:ok, CalendarEntry.t()} | {:error, error_reason() | :no_calendar_folder}
  def parse_calendar_folder(doc, address) do
    with {:ok, messages} <- Soap.require_success(doc, "GetFolderResponseMessage") do
      messages
      |> Enum.flat_map(&Soap.xpath(&1, ~x"./m:Folders/t:CalendarFolder"l))
      |> Enum.map(&to_entry/1)
      |> Enum.find(&identified?/1)
      |> owned_by(address)
    end
  end

  # A success carrying no usable calendar folder is still a mailbox Tymeslot
  # could not open, so it fails rather than contributing nothing.
  defp owned_by(nil, _address), do: {:error, :no_calendar_folder}
  defp owned_by(%CalendarEntry{} = entry, address), do: {:ok, %{entry | owner_address: address}}

  defp calendar_folders(message) do
    Soap.xpath(message, ~x"./m:RootFolder/t:Folders/t:CalendarFolder"l)
  end

  defp to_entries(folders) do
    {usable, dropped} =
      folders
      |> Enum.map(&to_entry/1)
      |> Enum.split_with(&identified?/1)

    log_dropped(dropped)
    mark_primary(usable)
  end

  # A folder id is what makes an entry usable: it is how the folder is named
  # back to the server and how a user's selection is stored. An entry without
  # one would occupy a row in the calendar list that can never sync.
  defp identified?(%CalendarEntry{id: nil}), do: false
  defp identified?(%CalendarEntry{}), do: true

  # A calendar missing from the picker is as invisible to its owner as a
  # meeting missing from the diary, so dropping one is stated rather than left
  # silent. Only the count travels: a folder's display name is mailbox
  # content. No operator alert accompanies it, unlike the one
  # `Exchange.EventNormaliser` raises for a dropped item: discovery carries no
  # `calendar_integration_id` to name in an alert, and every alert type
  # describes an event rather than a folder.
  defp log_dropped([]), do: :ok

  defp log_dropped(dropped) do
    Logger.warning("Skipping Exchange calendar folders carrying no folder id",
      provider: :exchange,
      count: length(dropped)
    )
  end

  defp to_entry(folder) do
    %CalendarEntry{
      id: Soap.text(folder, ~x"./t:FolderId/@Id"),
      name: Soap.text(folder, ~x"./t:DisplayName/text()"),
      type: "calendar",
      selected: false,
      read_only: Soap.text(folder, ~x"./t:EffectiveRights/t:CreateContents/text()") == "false",
      primary: false
    }
  end

  # At most one entry is ever marked, so a mailbox with a subfolder that
  # happens to share the default calendar's name still reports one primary.
  defp mark_primary(entries) do
    case Enum.find_index(entries, &(&1.name == @primary_display_name)) do
      nil -> mark_sole_calendar(entries)
      index -> List.update_at(entries, index, &%{&1 | primary: true})
    end
  end

  defp mark_sole_calendar([entry]), do: [%{entry | primary: true}]
  defp mark_sole_calendar(entries), do: entries
end
