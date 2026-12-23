defmodule Tymeslot.Integrations.Calendar.CalDAV.LastKnownEvents do
  @moduledoc """
  The cached events that stand in, on a live availability read, for resources
  the server lists but whose data cannot be read.

  Such an event takes time, but the server does not say when. The sync keeps
  the rows it cached while the event could be read, so their times are the last
  known ones, and blocking them is what keeps the host from being booked twice.
  A resource with no cached row in the range contributes nothing: refusing the
  whole calendar for it would let one permanently malformed event close the
  host's booking page for good.
  """

  alias Tymeslot.Integrations.Calendar.CalDAV.UrlBuilder
  alias Tymeslot.Integrations.Calendar.CalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema

  @doc """
  The cached events of the resources at `hrefs` that overlap the range, in the
  shape of the live read's own events. Every occurrence of a series is a row
  under the one href, and all of them are answered.

  Empty for a client of no stored integration, which has nothing cached.
  """
  @spec at_hrefs(map(), [String.t()], DateTime.t(), DateTime.t()) :: [map()]
  def at_hrefs(_client, [], _start_time, _end_time), do: []

  def at_hrefs(%{calendar_integration_id: integration_id}, hrefs, start_time, end_time)
      when is_integer(integration_id) do
    unreadable = MapSet.new(hrefs, &UrlBuilder.comparable_href/1)

    for row <-
          CalendarEventQueries.list_blocking_for_range([integration_id], start_time, end_time),
        UrlBuilder.comparable_href(row.provider_event_id) in unreadable do
      ProviderCalendarEventSchema.to_read_path_map(row)
    end
  end

  def at_hrefs(_client, _hrefs, _start_time, _end_time), do: []
end
