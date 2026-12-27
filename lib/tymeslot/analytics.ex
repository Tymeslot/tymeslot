defmodule Tymeslot.Analytics do
  @moduledoc """
  Public API for booking analytics.

  All page-view writes funnel through `log_page_view/1`, which applies
  bot filtering, computes the cookie-less visitor fingerprint, applies
  rate limiting, and persists the event. Reads delegate to
  `EventQueries`.
  """

  alias Tymeslot.Analytics.BotDetector
  alias Tymeslot.Analytics.EventQueries
  alias Tymeslot.Analytics.EventSchema
  alias Tymeslot.Analytics.Fingerprint
  alias Tymeslot.Analytics.MetricsCache
  alias Tymeslot.Analytics.PreviousPeriod
  alias Tymeslot.Analytics.SaltQueries
  alias Tymeslot.Analytics.Telemetry
  alias Tymeslot.Analytics.UtmExtractor
  alias Tymeslot.AppEnv
  alias Tymeslot.Clock
  alias Tymeslot.Features
  alias Tymeslot.Meetings
  alias Tymeslot.Security.RateLimiter

  @type input :: %{
          required(:path) => String.t(),
          required(:user_id) => integer() | nil,
          required(:meeting_type_id) => integer() | nil,
          required(:ip) => String.t() | nil,
          required(:user_agent) => String.t() | nil,
          required(:session_id) => String.t() | nil,
          required(:params) => map(),
          required(:referrer) => String.t() | nil,
          optional(:viewer_user_id) => integer() | nil
        }

  @type log_result ::
          {:ok, EventSchema.t()}
          | {:ok, :disabled}
          | {:ok, :filtered_owner}
          | {:ok, :filtered_bot}
          | {:ok, :filtered_rate_limit}
          | {:error, Ecto.Changeset.t()}

  @doc """
  Whether booking analytics collection is enabled for this installation.

  Gated behind the `:booking_analytics_enabled` config flag, which defaults
  to `false` in Core so self-hosters never collect visitor analytics unless
  they opt in. The managed SaaS overrides it to `true`. Every collection and
  read path consults this predicate — Core checks the flag value, never SaaS
  presence.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: AppEnv.get_env(:tymeslot, :booking_analytics_enabled, false)

  @spec log_page_view(input()) :: log_result()
  def log_page_view(%{user_agent: ua} = input) do
    result =
      cond do
        not enabled?() -> {:ok, :disabled}
        owner_view?(input) -> {:ok, :filtered_owner}
        BotDetector.bot?(ua) -> {:ok, :filtered_bot}
        true -> insert_if_allowed(input, ua)
      end

    # Emit the outcome so otherwise-silent drops are observable — the caller
    # logs this write in a fire-and-forget Task and discards the result.
    Telemetry.emit(outcome_tag(result))
    result
  end

  # An organizer viewing their own booking page should not inflate their own
  # analytics. The viewer is identified upstream (in the web layer) from the
  # session; here we only compare the two ids. Anonymous visitors and visitors
  # to *other* organizers' pages carry no matching `viewer_user_id`, so the
  # common path falls straight through to `false`.
  defp owner_view?(%{viewer_user_id: viewer_id, user_id: user_id})
       when is_integer(viewer_id) and is_integer(user_id),
       do: viewer_id == user_id

  defp owner_view?(_input), do: false

  defp insert_if_allowed(input, ua) do
    visitor_hash = Fingerprint.hash(input.ip, ua, input.session_id)

    with :ok <- check_ip_rate(input.ip),
         :ok <- RateLimiter.check(:analytics_visitor, visitor_hash) do
      do_insert(input, visitor_hash)
    else
      {:error, :rate_limited, _message} -> {:ok, :filtered_rate_limit}
    end
  end

  defp outcome_tag({:ok, %EventSchema{}}), do: :ok
  defp outcome_tag({:ok, tag}) when is_atom(tag), do: tag
  defp outcome_tag({:error, _changeset}), do: :error

  @doc """
  The date booking analytics began collecting for this installation, or `nil`.

  Read from `:booking_analytics_launch_date`. When set, the dashboard explains
  that windows reaching before this date are empty because no data existed yet
  — without it, a freshly launched installation looks broken rather than new.
  Defaults to `nil` in Core (no note); the managed SaaS sets the go-live date.
  """
  @spec launch_date() :: Date.t() | nil
  def launch_date, do: AppEnv.get_env(:tymeslot, :booking_analytics_launch_date)

  # Secondary per-IP gate, regardless of fingerprint: guards against clients
  # that cycle user-agents to defeat fingerprinting.
  defp check_ip_rate(nil), do: :ok
  defp check_ip_rate(ip), do: RateLimiter.check(:analytics_ip, ip)

  @doc """
  Computes the conversion rate as a percentage, rounded to one decimal place.

  `converting_visitors` is counted independently from the bookings as the
  number of distinct `visitor_hash` values among their bookers. It is NOT
  derived from the `analytics_events` table and is therefore NOT strictly a
  subset of `unique_visitors` (which counts distinct hashes in page-view
  events). The two counts use separate tables, different time windows, and
  different hash salts (rotated daily), so converting visitors can legitimately
  exceed unique visitors in production. The `min/2` cap is a structural guard,
  not a rare edge case.

  When `unique_visitors` is zero, returns `0.0` to avoid a divide-by-zero.
  """
  @spec conversion_rate(non_neg_integer(), non_neg_integer()) :: float()
  def conversion_rate(_converting_visitors, 0), do: 0.0

  def conversion_rate(converting_visitors, unique_visitors),
    do: Float.round(min(100.0, converting_visitors / unique_visitors * 100), 1)

  @doc """
  How many percentage points the conversion rate moved between two periods, to
  one decimal place, or `nil` when either had no visitors or is not on record:
  there is no rate to compare then.

  The difference is taken between the rounded rates, so it always agrees with
  the ones `conversion_rate/2` gives.
  """
  @spec conversion_change(
          %{converting_visitors: non_neg_integer(), unique_visitors: non_neg_integer()},
          PreviousPeriod.counts()
        ) :: float() | nil
  def conversion_change(%{unique_visitors: 0}, _previous), do: nil

  def conversion_change(_current, %{unique_visitors: unique}) when unique in [nil, 0], do: nil

  def conversion_change(current, previous) do
    rate = conversion_rate(current.converting_visitors, current.unique_visitors)
    before = conversion_rate(previous.converting_visitors, previous.unique_visitors)

    Float.round(rate - before, 1)
  end

  @doc """
  Extracts UTM parameters, custom tracking params, and referrer host from a
  request, returning the canonical attribution map used throughout the
  booking flow.

  `params` is the LiveView URL params map. `referrer` is the raw referrer URL
  string from the HTTP request header (or `nil`).

  The returned map has the shape:
  `%{utm_source, utm_medium, utm_campaign, utm_content, utm_term,
     tracking_params, referrer_host}`

  This is the map assigned to `:tracking` on the socket and later merged
  into meeting params on booking submission.
  """
  @spec extract_attribution(map(), String.t() | nil) :: %{
          utm_source: String.t() | nil,
          utm_medium: String.t() | nil,
          utm_campaign: String.t() | nil,
          utm_content: String.t() | nil,
          utm_term: String.t() | nil,
          tracking_params: map(),
          referrer_host: String.t() | nil
        }
  def extract_attribution(params, referrer) do
    params
    |> UtmExtractor.extract()
    |> Map.put(:referrer_host, UtmExtractor.referrer_host(referrer))
  end

  @doc """
  `path` with the UTM tags of `params` in its query.

  For a gate that sends a visitor somewhere other than the page they asked
  for: a web analytics tool reads the tags off the page that opens, so a
  redirect without them loses where the visit came from. `params` may be the
  `:not_mounted_at_router` an `on_mount` hook receives.
  """
  @spec carry_utm(String.t(), map() | :not_mounted_at_router) :: String.t()
  def carry_utm(path, params) when is_map(params) do
    case UtmExtractor.utm_tags(params) do
      tags when tags == %{} ->
        path

      tags ->
        path |> URI.parse() |> URI.append_query(URI.encode_query(tags)) |> URI.to_string()
    end
  end

  def carry_utm(path, :not_mounted_at_router), do: path

  @type dashboard_metrics :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          visits: non_neg_integer(),
          unique_visitors: non_neg_integer(),
          bookings: non_neg_integer(),
          converting_visitors: non_neg_integer(),
          previous: PreviousPeriod.counts(),
          visits_by_day: [map()],
          sources: [map()],
          devices: [map()]
        }

  @type dashboard_error :: :disabled | :metrics_unavailable | Features.access_error()

  @doc """
  The organizer's dashboard metrics over the last `range_days` days, ending now.

  This is the entry point for reading analytics: it refuses with
  `{:error, :disabled}` when collection is off for the installation, and with
  the `Tymeslot.Features.check_access/2` reason when the organizer's plan does
  not include `:analytics_allowed`, so no caller can reach the data without
  passing both checks.

  The bundle is cached for a short TTL per organizer, range and time zone; the
  zone is part of the key because `visits_by_day` is bucketed in it. The
  returned `from` and `to` are the window the cached numbers were computed for.
  That window is counted back in seconds from now rather than cut at midnight, so
  neither it nor the one before it depends on the zone.

  `previous` holds the summary counts of the equally long period just before it,
  each `nil` where that period is not fully on record
  (`Tymeslot.Analytics.PreviousPeriod`).
  """
  @spec dashboard_metrics(integer(), pos_integer(), String.t()) ::
          {:ok, dashboard_metrics()} | {:error, dashboard_error()}
  def dashboard_metrics(user_id, range_days, time_zone)
      when is_integer(user_id) and is_integer(range_days) and range_days > 0 and
             is_binary(time_zone) do
    with :ok <- authorise_dashboard(user_id),
         do: fetch_dashboard_metrics(user_id, range_days, time_zone)
  end

  @doc """
  Like `dashboard_metrics/3`, but drops the cached bundle first, so the result
  includes visits recorded since it was computed and the window ends now.
  """
  @spec refresh_dashboard_metrics(integer(), pos_integer(), String.t()) ::
          {:ok, dashboard_metrics()} | {:error, dashboard_error()}
  def refresh_dashboard_metrics(user_id, range_days, time_zone)
      when is_integer(user_id) and is_integer(range_days) and range_days > 0 and
             is_binary(time_zone) do
    with :ok <- authorise_dashboard(user_id) do
      MetricsCache.invalidate(user_id, range_days, time_zone)
      fetch_dashboard_metrics(user_id, range_days, time_zone)
    end
  end

  defp authorise_dashboard(user_id) do
    if enabled?(),
      do: Features.check_access(user_id, :analytics_allowed),
      else: {:error, :disabled}
  end

  defp fetch_dashboard_metrics(user_id, range_days, time_zone) do
    compute = fn -> compute_dashboard_metrics(user_id, range_days, time_zone) end

    case MetricsCache.fetch(user_id, range_days, time_zone, compute) do
      {:error, :computation_failed} -> {:error, :metrics_unavailable}
      metrics -> {:ok, metrics}
    end
  end

  defp compute_dashboard_metrics(user_id, range_days, time_zone) do
    to = Clock.utc_now()
    from = to |> DateTime.add(-range_days * 86_400, :second) |> DateTime.truncate(:second)

    %{
      from: from,
      to: to,
      visits: count_visits(user_id, from, to),
      unique_visitors: count_unique_visitors(user_id, from, to),
      bookings: count_bookings(user_id, from, to),
      converting_visitors: count_converting_visitors(user_id, from, to),
      previous: PreviousPeriod.counts(user_id, from, range_days),
      visits_by_day: visits_by_day(user_id, from, to, time_zone),
      sources: attribution_table(user_id, from, to),
      devices: device_breakdown(user_id, from, to)
    }
  end

  @spec count_visits(integer(), DateTime.t(), DateTime.t()) :: non_neg_integer()
  defdelegate count_visits(user_id, from, to), to: EventQueries

  @spec count_unique_visitors(integer(), DateTime.t(), DateTime.t()) :: non_neg_integer()
  defdelegate count_unique_visitors(user_id, from, to), to: EventQueries

  @spec visits_by_day(integer(), DateTime.t(), DateTime.t(), String.t()) :: [map()]
  defdelegate visits_by_day(user_id, from, to, time_zone), to: EventQueries

  @spec device_breakdown(integer(), DateTime.t(), DateTime.t()) :: [map()]
  defdelegate device_breakdown(user_id, from, to), to: EventQueries

  @spec count_bookings(integer(), DateTime.t(), DateTime.t()) :: non_neg_integer()
  defdelegate count_bookings(user_id, from, to), to: Meetings

  @spec count_converting_visitors(integer(), DateTime.t(), DateTime.t()) :: non_neg_integer()
  defdelegate count_converting_visitors(user_id, from, to), to: Meetings

  @doc """
  Prunes analytics events older than `days`. Called by the shared
  `DataRetentionWorker` so the per-page-view event log does not grow unbounded.
  Dashboard aggregates only reflect events within the retention window.
  Returns the `{deleted_count, nil}` tuple from `delete_all`.
  """
  @spec prune_events(integer()) :: {non_neg_integer(), nil}
  def prune_events(days) do
    EventQueries.delete_events_older_than(days)
  end

  @doc """
  Deletes the visitor-hash salts of every UTC day before today. Called by the
  shared `DataRetentionWorker`: once a day's salt is gone, no hash made with it
  can be recomputed, so a stored hash can no longer be brute-forced back to an
  IP address. Returns the `{deleted_count, nil}` tuple from `delete_all`.
  """
  @spec prune_expired_salts() :: {non_neg_integer(), nil}
  def prune_expired_salts do
    SaltQueries.delete_before(Clock.utc_today())
  end

  @doc """
  Returns per-source attribution rows for the given organizer and window.

  Each row merges visit counts (with unique-visitor counts) from analytics
  events with booking counts and distinct converting-visitor counts from the
  bookings, joined on `utm_source`. Sources present in any dataset are
  included — booking-only sources appear with `visits: 0, unique_visitors: 0`,
  and visit-only sources appear with `bookings: 0, converting_visitors: 0`.

  `converting_visitors` (distinct bookers who carry a `visitor_hash`) is the
  numerator for the per-source conversion rate; `bookings` remains the raw
  volume from that source. Each participant of a group meeting is a booking
  here, credited to their own source, while `count_bookings/3` counts the
  meeting once, so the two do not add up.

  Ordering: visits descending, then bookings descending, then utm_source
  ascending for deterministic ties.

  Shape: `[%{utm_source: String.t(), visits: non_neg_integer(),
             unique_visitors: non_neg_integer(), bookings: non_neg_integer(),
             converting_visitors: non_neg_integer()}]`
  """
  @spec attribution_table(integer(), DateTime.t(), DateTime.t()) :: [
          %{
            utm_source: String.t(),
            visits: non_neg_integer(),
            unique_visitors: non_neg_integer(),
            bookings: non_neg_integer(),
            converting_visitors: non_neg_integer()
          }
        ]
  def attribution_table(user_id, %DateTime{} = from, %DateTime{} = to) do
    visits = EventQueries.top_sources_with_unique(user_id, from, to)
    bookings = Meetings.bookings_by_utm_source(user_id, from, to)
    converting = Meetings.converting_visitors_by_utm_source(user_id, from, to)

    visits_map = Map.new(visits, &{&1.utm_source, &1})
    bookings_map = Map.new(bookings, &{&1.utm_source, &1.bookings})
    converting_map = Map.new(converting, &{&1.utm_source, &1.converting_visitors})

    [visits_map, bookings_map, converting_map]
    |> Enum.flat_map(&Map.keys/1)
    |> MapSet.new()
    |> Enum.map(fn source ->
      visit_row = Map.get(visits_map, source, %{visits: 0, unique_visitors: 0})

      %{
        utm_source: source,
        visits: visit_row.visits,
        unique_visitors: visit_row.unique_visitors,
        bookings: Map.get(bookings_map, source, 0),
        converting_visitors: Map.get(converting_map, source, 0)
      }
    end)
    |> Enum.sort_by(&{-&1.visits, -&1.bookings, &1.utm_source})
  end

  defp do_insert(input, visitor_hash) do
    utm = UtmExtractor.extract(input.params)

    attrs = %{
      event_type: "booking_page_view",
      path: input.path,
      meeting_type_id: input.meeting_type_id,
      user_id: input.user_id,
      session_id: input.session_id,
      visitor_hash: visitor_hash,
      utm_source: utm.utm_source,
      utm_medium: utm.utm_medium,
      utm_campaign: utm.utm_campaign,
      utm_content: utm.utm_content,
      utm_term: utm.utm_term,
      tracking_params: utm.tracking_params,
      referrer_host: UtmExtractor.referrer_host(input.referrer),
      user_agent_family: BotDetector.ua_family(input.user_agent),
      device_type: BotDetector.device_type(input.user_agent)
    }

    EventQueries.insert(attrs)
  end
end
