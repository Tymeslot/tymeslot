defmodule Tymeslot.Integrations.Calendar.Exchange.MailboxNames do
  @moduledoc """
  Finds the display name of a mailbox delegated to an Exchange login, so its
  calendar is labelled by the person's name rather than by their address.

  Neither `GetFolder` nor `GetUserAvailability` answers a name, so this asks
  the directory with `ResolveNames`. It runs at discovery, at most once per
  delegated mailbox, never on a sync: the name is stored on the calendar
  entry with the rest of the discovered list.

  ## Only an exact address match names anyone

  `ResolveNames` is a directory search, not a lookup. It answers every entry
  its query is ambiguous against (with `ErrorNameResolutionMultipleResults`),
  so an answer can hold several people, none of them the one asked about.
  A candidate names the mailbox only when its `t:EmailAddress` is the
  delegated address itself, compared without case, and its routing type is
  SMTP where the server states one. Candidates that pass and disagree on the
  name name nobody. Anything else would put the wrong person's name on a
  calendar.

  ## A name that cannot be found is not a failure

  The address is a usable label on its own, so every way this can go wrong
  (a refused or failed request, no match, an ambiguous one) leaves the
  calendar labelled by its address. Discovery itself never fails on a name.

  The lookups run after discovery has read every delegated folder, and the
  first request that fails ends them. A failed request counts towards the
  server's circuit breaker, which every organiser on that host shares: one
  lookup per mailbox against a server that refuses them all would open it,
  failing the discovery that asked and pausing everyone else's syncs. The
  calendars left unnamed keep the name stored for them
  (`Selection.against_listed_mailboxes/2`).
  """

  # Only the sigil: every xpath goes through `Soap.xpath/2,3`, which binds the
  # EWS namespace prefixes onto the spec.
  import SweetXml, only: [sigil_x: 2]

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.Exchange.Client
  alias Tymeslot.Integrations.Calendar.Exchange.Requests
  alias Tymeslot.Integrations.Calendar.Exchange.Soap

  require Logger

  @doc """
  `entries`, calendars of the delegated mailboxes discovery found, each
  named after the owner of its `owner_address` where the directory names a
  single mailbox at exactly that address. One lookup per entry, in order,
  until a request fails; the entries from there on are returned as given.
  """
  @spec name_owners(Client.config(), [CalendarEntry.t()]) :: [CalendarEntry.t()]
  def name_owners(config, entries) do
    {named, _outcome} = Enum.map_reduce(entries, :resolving, &name_owner(config, &1, &2))
    named
  end

  defp name_owner(config, %CalendarEntry{owner_address: address} = entry, :resolving)
       when is_binary(address) do
    case Client.call(config, Requests.resolve_names(address)) do
      {:ok, doc} ->
        {%{entry | owner_name: parse_name(doc, address)}, :resolving}

      {:error, reason} ->
        # The address stays out of the log: it is another person's.
        Logger.info("Exchange mailbox name not resolved; skipping the remaining lookups",
          provider: :exchange,
          reason: reason_label(reason)
        )

        {entry, :stopped}
    end
  end

  defp name_owner(_config, entry, outcome), do: {entry, outcome}

  @doc """
  Reads the name a `ResolveNames` response gives the mailbox at `address`;
  see the moduledoc for what counts as that mailbox.
  """
  @spec parse_name(Soap.document(), String.t()) :: String.t() | nil
  def parse_name(doc, address) do
    names =
      doc
      |> Soap.response_messages("ResolveNamesResponseMessage")
      |> Enum.flat_map(&Soap.xpath(&1, ~x"./m:ResolutionSet/t:Resolution/t:Mailbox"l))
      |> Enum.filter(&exact_smtp_match?(&1, address))
      |> Enum.map(&Soap.text(&1, ~x"./t:Name/text()"))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case names do
      [name] -> name
      _none_or_several -> nil
    end
  end

  defp exact_smtp_match?(mailbox, address) do
    candidate = Soap.text(mailbox, ~x"./t:EmailAddress/text()")
    routing_type = Soap.text(mailbox, ~x"./t:RoutingType/text()")

    routing_type in [nil, "SMTP"] and is_binary(candidate) and
      String.downcase(String.trim(candidate)) == String.downcase(String.trim(address))
  end

  defp reason_label(reason) when is_atom(reason), do: reason
  defp reason_label(reason) when is_tuple(reason), do: elem(reason, 0)
end
