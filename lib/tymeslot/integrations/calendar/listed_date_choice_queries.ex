defmodule Tymeslot.Integrations.Calendar.ListedDateChoiceQueries do
  @moduledoc """
  Hands the organiser's choices on an event, whether it takes bookings
  (`event_bookability_overrides`) and its colour (`event_colour_overrides`),
  on to the dates it lists. In a CalDAV calendar only the colour: whether a
  series there takes bookings is chosen for all its dates at once, under its UID
  (`Tymeslot.Availability.Bookability.set_series/4`).

  An event cached under its own UID is cached as one row per date, each under
  the UID and that date's key, once it repeats on listed dates
  (`ICalNormaliser.Expansion`). A choice made on the one row was made for the
  whole event, so it goes to every date still to come, those too far ahead to
  be cached yet included, and the choice under the UID is then removed: from
  there on each date has its own, to be changed or cleared like any other.
  """

  import Ecto.Query

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.BookabilityOverrideSchema
  alias Tymeslot.Integrations.Calendar.ColourOverride
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Recurrence.Series
  alias Tymeslot.Repo
  alias Tymeslot.Utils.MapKeys

  # Each table of choices, and the column that holds the choice.
  @choices [{BookabilityOverrideSchema, :busy}, {ColourOverride, :colour}]

  # Kept well under PostgreSQL's 65,535 bind-parameter limit.
  @chunk_size 1000

  @doc """
  Hands on the choices made under the UID of each event of `events` that
  repeats on listed dates and has no rule: rows about to be cached for
  `integration_id`, or the normalised events behind them. A choice a date
  already has stays.

  Call it in the transaction that writes the rows, before the choices of
  events that are gone are deleted
  (`BookabilityOverrideQueries.delete_orphaned/2`).
  """
  @spec hand_on(integer(), [map()]) :: :ok
  def hand_on(integration_id, events) do
    dates = dates_by_uid(events)
    if dates != %{}, do: Enum.each(choices(events), &hand_on(&1, integration_id, dates))
    :ok
  end

  # The events of one integration are all of its provider.
  defp choices([event | _events]) do
    if ProviderConfig.resource_series?(event.provider),
      do: List.keydelete(@choices, BookabilityOverrideSchema, 0),
      else: @choices
  end

  defp hand_on({schema, field}, integration_id, dates) do
    made =
      dates
      |> Map.keys()
      |> Enum.chunk_every(@chunk_size)
      |> Enum.flat_map(fn uids ->
        Repo.all(
          from(c in schema,
            where: c.calendar_integration_id == ^integration_id and c.provider_uid in ^uids
          )
        )
      end)

    made
    |> Stream.flat_map(fn choice ->
      for uid <- Map.fetch!(dates, choice.provider_uid) do
        choice
        |> Map.take([:user_id, :calendar_integration_id, :inserted_at, :updated_at, field])
        |> Map.put(:provider_uid, uid)
      end
    end)
    |> Stream.chunk_every(@chunk_size)
    |> Enum.each(&Repo.insert_all(schema, &1, on_conflict: :nothing))

    made
    |> Enum.map(& &1.id)
    |> Enum.chunk_every(@chunk_size)
    |> Enum.each(fn ids -> Repo.delete_all(from(c in schema, where: c.id in ^ids)) end)
  end

  # The uids of each such event's dates, by its own UID.
  defp dates_by_uid(events) do
    listing =
      events
      |> Stream.filter(&listed_dates_alone?/1)
      |> Enum.uniq_by(&own_uid/1)
      |> Map.new(&{own_uid(&1), listed_uids(&1)})

    if listing == %{}, do: %{}, else: with_cached_uids(listing, events)
  end

  defp listed_dates_alone?(event) do
    Series.on_listed_dates?(event) and Map.get(event, :recurrence_rule) in [nil, ""] and
      own_uid(event) not in [nil, "", event.uid]
  end

  defp own_uid(event), do: event |> Map.get(:provider_metadata) |> MapKeys.get_binary(:uid)

  # The first date and those changed on their own are not in the list.
  defp with_cached_uids(listing, events) do
    Enum.reduce(events, listing, fn event, listing ->
      uid = own_uid(event)

      if is_map_key(listing, uid),
        do: Map.update!(listing, uid, &MapSet.put(&1, event.uid)),
        else: listing
    end)
  end

  defp listed_uids(%{provider_metadata: metadata} = event) do
    yesterday = Date.add(Clock.utc_today(), -1)
    dates = MapKeys.get(metadata, :rdates)

    for {date, key} <- Enum.zip(dates, listed_keys(metadata, dates)),
        Date.compare(date, yesterday) != :lt,
        into: MapSet.new(),
        do: "#{own_uid(event)}_#{key}"
  end

  # A series in a zone only its calendar knows comes with them.
  defp listed_keys(metadata, dates) do
    MapKeys.get(metadata, :rdate_keys) ||
      Enum.map(dates, &Expansion.listed_key(&1, MapKeys.get(metadata, :timezone)))
  end
end
