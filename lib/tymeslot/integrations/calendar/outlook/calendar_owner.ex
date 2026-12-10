defmodule Tymeslot.Integrations.Calendar.Outlook.CalendarOwner do
  @moduledoc """
  Whose calendar each entry of a Graph `/me/calendars` listing is: the
  account's own, or another person's that they share with or delegate to it.

  Graph names an `owner` for every calendar, the account's own included, and
  the address it gives for the account's own is the mailbox's canonical one,
  which need not be the address the account signed in with: a work account
  can sign in under an alias, and a personal Microsoft account's calendars
  are owned by an internal `outlook_…@outlook.com` address whatever its
  sign-in address. The default calendar is always the account's own, so its
  owner address is the one every other own calendar carries. An owner at
  that address, or at the sign-in address, is the account; any other owner
  is someone else.

  `canShare` says nothing either way: a delegate with full rights may share
  the principal's calendar onwards, and Graph reports a personal account's
  birthday and holiday calendars as not shareable.
  """

  @typedoc "Another person's name and address, as Graph gives them."
  @type other :: %{name: String.t() | nil, address: String.t() | nil}

  @doc """
  Pairs each raw Graph calendar in `calendars` with its owner: `nil` for the
  account's own, else `t:other/0`. `account_email` is the address the account
  signed in with, or nil when it is unknown.
  """
  @spec owners([map()], String.t() | nil) :: [{map(), other() | nil}]
  def owners(calendars, account_email) do
    own = own_addresses(calendars, account_email)
    Enum.map(calendars, &{&1, owner(&1, own)})
  end

  @doc "Whether `calendar` is the account's own, as `owners/2` decides it."
  @spec own?(map(), [map()], String.t() | nil) :: boolean()
  def own?(calendar, calendars, account_email),
    do: is_nil(owner(calendar, own_addresses(calendars, account_email)))

  defp own_addresses(calendars, account_email) do
    calendars
    |> Enum.filter(&(&1["isDefaultCalendar"] == true))
    |> Enum.map(&owner_field(&1, "address"))
    |> then(&[account_email | &1])
    |> Enum.flat_map(&normalise_address/1)
    |> MapSet.new()
  end

  defp owner(%{"isDefaultCalendar" => true}, _own), do: nil

  defp owner(calendar, own) do
    case {owner_field(calendar, "name"), owner_field(calendar, "address")} do
      # A calendar that names no owner has no one else to stand for.
      {nil, nil} ->
        nil

      {name, address} ->
        if Enum.any?(normalise_address(address), &MapSet.member?(own, &1)),
          do: nil,
          else: %{name: name, address: address}
    end
  end

  defp owner_field(%{"owner" => %{} = owner}, field), do: presence(owner[field])
  defp owner_field(_calendar, _field), do: nil

  defp normalise_address(address) when is_binary(address) and address != "",
    do: [String.downcase(address)]

  defp normalise_address(_address), do: []

  defp presence(value) when is_binary(value) and value != "", do: value
  defp presence(_value), do: nil
end
