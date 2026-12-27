defmodule Tymeslot.Test.GuestCalendars do
  @moduledoc """
  The calendars of the guests who import every attachment they are emailed.

  Each guest's calendar applies a VEVENT as a calendar client does: it is the
  entry with its UID (and RECURRENCE-ID, when it has one), which it adds,
  changes, or takes away when its STATUS is `CANCELLED`, unless the calendar has
  had that entry at the same SEQUENCE or a higher one. A cancelled entry is
  remembered by its SEQUENCE, so that only a later invitation brings it back.
  """

  import Tymeslot.Test.AttendeeEmailDelivery, only: [calendar_attachment: 1]

  @typep key :: {String.t(), String.t() | nil}
  @typep entry :: %{sequence: non_neg_integer(), start: DateTime.t(), cancelled?: boolean()}

  @typedoc "Each guest's calendar, by address."
  @type t :: %{String.t() => %{key() => entry()}}

  @doc "`calendars` once each of `emails` was imported, in order, by those it went to."
  @spec import_emails(t(), [Swoosh.Email.t()]) :: t()
  def import_emails(calendars, emails) do
    for %{to: recipients} = email <- emails,
        {_name, address} <- recipients,
        vevent <- vevents(email),
        reduce: calendars do
      calendars ->
        address = String.downcase(address)
        calendar = Map.get(calendars, address, %{})
        Map.put(calendars, address, import_vevent(calendar, vevent))
    end
  end

  @doc "The starts of the entries in the calendar of the guest at `address`, in order."
  @spec starts(t(), String.t()) :: [DateTime.t()]
  def starts(calendars, address) do
    calendars
    |> Map.get(address, %{})
    |> Map.values()
    |> Enum.reject(& &1.cancelled?)
    |> Enum.map(& &1.start)
    |> Enum.sort(DateTime)
  end

  defp import_vevent(calendar, {key, entry}) do
    case calendar do
      %{^key => %{sequence: held}} when held >= entry.sequence -> calendar
      _older_or_new -> Map.put(calendar, key, entry)
    end
  end

  defp vevents(email) do
    email
    |> calendar_attachment()
    |> Map.fetch!(:data)
    |> String.replace("\r\n ", "")
    |> String.split("BEGIN:VEVENT")
    |> tl()
    |> Enum.map(fn vevent ->
      [start] = Regex.run(~r/\r\nDTSTART[^:\r]*:([^\r]+)/, vevent, capture: :all_but_first)

      {{property(vevent, "UID"), property(vevent, "RECURRENCE-ID")},
       %{
         sequence: vevent |> property("SEQUENCE") |> String.to_integer(),
         start: instant(start),
         cancelled?: property(vevent, "STATUS") == "CANCELLED"
       }}
    end)
  end

  defp property(vevent, name) do
    case Regex.run(~r/\r\n#{name}[^:\r]*:([^\r]+)/, vevent, capture: :all_but_first) do
      [value] -> value
      nil -> nil
    end
  end

  # Every start the journeys send is in UTC.
  defp instant(
         <<y::binary-4, m::binary-2, d::binary-2, "T", h::binary-2, min::binary-2, s::binary-2,
           _zone::binary>>
       ) do
    {:ok, at, 0} = DateTime.from_iso8601("#{y}-#{m}-#{d}T#{h}:#{min}:#{s}Z")
    at
  end
end
