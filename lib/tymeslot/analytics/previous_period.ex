defmodule Tymeslot.Analytics.PreviousPeriod do
  @moduledoc """
  The summary counts of the period just before a dashboard window, of the same
  length, for the window to be compared with.

  A count is `nil` where the period is not fully on record, because a
  comparison with part of a period reads as growth that never happened:

    * every count, when the organiser signed up after the period began;
    * the visit-based ones, when the installation's oldest page view is younger
      than the period's start. That one fact covers collection having started
      since, on whatever date, and older events having been pruned: with
      events kept for 90 days, a 90-day window never has a previous period of
      visits.

  Bookings are kept, so they can be compared where visits cannot.
  """

  alias Tymeslot.Analytics.EventQueries
  alias Tymeslot.Auth
  alias Tymeslot.Meetings

  @type counts :: %{
          visits: non_neg_integer() | nil,
          unique_visitors: non_neg_integer() | nil,
          converting_visitors: non_neg_integer() | nil,
          bookings: non_neg_integer() | nil
        }

  @unknown %{visits: nil, unique_visitors: nil, converting_visitors: nil, bookings: nil}

  @doc """
  The counts for the `range_days` days up to, and not including, `window_from`.

  `window_from` must be a whole second. The count queries include both ends of
  their window, and bookings are stored to the second, so only then does ending
  a microsecond earlier keep a booking out of both periods at once.
  """
  @spec counts(integer(), DateTime.t(), pos_integer()) :: counts()
  def counts(user_id, %DateTime{microsecond: {0, _precision}} = window_from, range_days) do
    from = DateTime.add(window_from, -range_days * 86_400, :second)
    to = DateTime.add(window_from, -1, :microsecond)

    if signed_up_by?(user_id, from) do
      @unknown
      |> Map.put(:bookings, Meetings.count_bookings(user_id, from, to))
      |> Map.merge(visit_counts(user_id, from, to))
    else
      @unknown
    end
  end

  defp visit_counts(user_id, from, to) do
    if collecting_by?(from) do
      %{
        visits: EventQueries.count_visits(user_id, from, to),
        unique_visitors: EventQueries.count_unique_visitors(user_id, from, to),
        converting_visitors: Meetings.count_converting_visitors(user_id, from, to)
      }
    else
      %{}
    end
  end

  defp signed_up_by?(user_id, at) do
    case Auth.get_user(user_id) do
      {:ok, user} -> not DateTime.after?(user.inserted_at, at)
      {:error, :not_found} -> false
    end
  end

  defp collecting_by?(at) do
    case EventQueries.oldest_event_at() do
      nil -> false
      oldest -> not DateTime.after?(oldest, at)
    end
  end
end
