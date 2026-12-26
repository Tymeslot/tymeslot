defmodule Tymeslot.Integrations.Calendar.Outlook.SyncCycle do
  @moduledoc """
  One refresh of an Outlook Calendar integration from Microsoft Graph, with
  no knowledge of the job running it.

  The cache is kept by one delta feed per calendar (`Outlook.CalendarFeed`):
  the default calendar's first, then, once the feeds of calendars no longer
  selected are dropped, each other selected calendar's. Every feed is
  refreshed alike. With a stored delta link the cycle follows it
  (`DeltaSync.fetch_and_apply/2`); without one it bootstraps a fresh delta
  baseline (`OutlookCalendarAPI.bootstrap_sync/1` for the default feed,
  `GraphSubscription.bootstrap_sync/2` for the others), and after the
  default feed's bootstrap opportunistically registers a webhook
  subscription.

  A link due to be replaced (`CalendarFeed.rebootstrap_due?/2`) is still
  followed first, then replaced by a bootstrap. The bootstrap returns only
  what exists, so the removals pending on the old link are better taken from
  it; and a bootstrap that keeps failing (a calendar past
  its page cap, say) would otherwise freeze the cache, since every later
  refresh would try the bootstrap again and nothing else. A bootstrap that
  fails after the old link was followed keeps that result: the cache is as
  current as the old link can make it, and the next refresh tries the
  bootstrap again.

  At the end, the calendars bootstrapped are swept of the events their read no
  longer returned (`Outlook.FeedSweep`), which is how a deletion made while no
  link was tracking the calendar is noticed. When a selected calendar was not
  read, the sweep waits for a cycle that reads them all.

  The default feed's result is the cycle's. Another calendar's feed that
  fails, whatever the reason, is logged once and read again on the next
  cycle, and until a read succeeds the calendar is not taken to be cached
  (`CalendarFeed.mark_failed/2`), so the published free/busy reads it live:
  one calendar its owner stopped sharing, or whose delta read Graph will not
  serve, must not stop the account syncing, nor have it flagged for
  reconnection. One whose reads keep failing is read again only once its
  wait is over (`CalendarFeed.read_due?/2`). When it is refused, and the
  booking page is refused the calendar too, the host is told
  (`Outlook.FeedRefusals`, `ReadRefusal`).

  A cycle whose default feed completed broadcasts
  `SyncBroadcast.broadcast_sync_complete/2`, so the dashboard's progress
  counter clears.
  """

  require Logger

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.DeltaSync
  alias Tymeslot.Integrations.Calendar.Outlook.FeedRefusals
  alias Tymeslot.Integrations.Calendar.Outlook.FeedSweep
  alias Tymeslot.Integrations.Calendar.Outlook.GraphSubscription
  alias Tymeslot.Integrations.Calendar.ReadRefusal
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.Integrations.HealthCheck.ErrorAnalysis

  @typedoc """
  Which read failed, and whether the failure is the remote's and passing
  (`:transient`) or not (`:hard`), in `ErrorAnalysis`'s terms.
  """
  @type failure :: {:delta_sync_failed | :bootstrap_failed, ErrorAnalysis.error_class()}

  @typedoc """
  A sign-in Microsoft refused: the account's (`:unauthorized`), or this
  deployment's own OAuth app (`:oauth_client_rejected`). Either way every
  other read of the integration would be refused alike, so a refusal of the
  default feed ends the cycle.
  """
  @type refusal :: :unauthorized | :oauth_client_rejected

  defguardp is_refusal(reason) when reason in [:unauthorized, :oauth_client_rejected]

  @doc """
  Refreshes the Outlook integration `integration`.

  Returns `:ok`, `{:error, t:refusal/0}` when Microsoft refused the sign-in,
  or `{:error, t:failure/0}`: the outcome of the default calendar's feed.
  """
  @spec run(CalendarIntegrationSchema.t()) :: :ok | {:error, refusal() | failure()}
  def run(%CalendarIntegrationSchema{} = integration) do
    started_at = DateTime.utc_now(:microsecond)

    case refresh(integration, :default) do
      {:error, reason} = refused when is_refusal(reason) ->
        refused

      outcome ->
        outcomes = [{:default, outcome} | refresh_calendars(integration)]
        bootstrapped = for {feed, :bootstrapped} <- outcomes, do: feed
        unread = for {feed, outcome} <- outcomes, not done?(outcome), do: feed
        FeedSweep.sweep(integration, bootstrapped, unread, started_at)
        settle_refusals(integration, outcomes)

        if done?(outcome), do: broadcast_complete(integration)
        without_answer(outcome)
    end
  end

  defp done?(outcome), do: outcome in [:ok, :bootstrapped]

  defp settle_refusals(integration, outcomes) do
    answers = for {feed, outcome} <- outcomes, do: {feed, answer(outcome)}
    ReadRefusal.settle(integration, FeedRefusals.reads(integration, answers))
  end

  # What Graph said to the read of a feed. `:refused` is a 4xx without a reason
  # of its own.
  defp answer(outcome) when outcome in [:ok, :bootstrapped], do: :read

  defp answer({:error, _failure, {:error, reason, _message}})
       when reason in [:unauthorized, :refused],
       do: :refused

  defp answer(_failed_or_not_due), do: :unanswered

  # The default feed's failure is logged where it happens, so the answer a
  # failure can carry for `log_calendar_failure/2` is not part of the result.
  defp without_answer({:error, failure, _answer}), do: {:error, failure}
  defp without_answer(:bootstrapped), do: :ok
  defp without_answer(outcome), do: outcome

  # Each feed with its outcome, `:not_due` for one that failed before and is
  # not read again yet.
  defp refresh_calendars(integration) do
    CalendarFeed.drop_unselected(integration)

    for feed <- CalendarFeed.calendar_feeds(integration) do
      if CalendarFeed.read_due?(integration, feed),
        do: {feed, refresh_calendar(integration, feed)},
        else: {feed, :not_due}
    end
  end

  defp refresh_calendar(integration, feed) do
    outcome = refresh(integration, feed)

    if not done?(outcome) do
      CalendarFeed.mark_failed(integration, feed)
      log_calendar_failure(integration, outcome)
    end

    outcome
  end

  # `:ok` when the feed's link was followed, `:bootstrapped` when the calendar
  # was read in full.
  defp refresh(integration, feed) do
    cond do
      is_nil(CalendarFeed.link(integration, feed)) ->
        bootstrap(integration, feed)

      CalendarFeed.rebootstrap_due?(integration, feed) ->
        delta_then_bootstrap(integration, feed)

      true ->
        delta_refresh(integration, feed)
    end
  end

  # A refused sign-in is the one bootstrap failure that still decides the
  # outcome after the old link was followed.
  defp delta_then_bootstrap(integration, feed) do
    case DeltaSync.fetch_and_apply(integration, feed) do
      {:error, reason} = refused when is_refusal(reason) ->
        refused

      {:error, reason, _answer} = refused when is_refusal(reason) ->
        refused

      delta_result ->
        case run_bootstrap(reload(integration), feed) do
          {:error, reason, _message} = refused when is_refusal(reason) ->
            bootstrap_outcome(refused, integration, feed)

          failure when delta_result == :ok and failure != :ok ->
            log_bootstrap_failure(integration, feed, failure)
            :ok

          bootstrap_result ->
            bootstrap_outcome(bootstrap_result, integration, feed)
        end
    end
  end

  # The delta pass may have stored a new link and refreshed the token.
  defp reload(integration) do
    case CalendarIntegrationQueries.get(integration.id) do
      {:ok, reloaded} -> reloaded
      _gone_or_unreadable -> integration
    end
  end

  defp delta_refresh(integration, feed) do
    case DeltaSync.fetch_and_apply(integration, feed) do
      :ok ->
        :ok

      {:error, reason} = refused when is_refusal(reason) ->
        refused

      {:error, reason, _answer} = refused when is_refusal(reason) ->
        refused

      failure ->
        # DeltaSync clears the stored link on obsolete-endpoint detection (old
        # `events/delta`) or 410 expiry. Reload to see whether that happened:
        # if so, finish the cycle by bootstrapping rather than relying on a
        # retry to converge on the second pass.
        reloaded = reload(integration)

        if is_nil(CalendarFeed.link(reloaded, feed)),
          do: bootstrap(reloaded, feed),
          else: delta_failure(failure)
    end
  end

  # Another calendar's failure carries what Graph answered, for
  # `log_calendar_failure/2`.
  defp delta_failure({:error, class}), do: {:error, {:delta_sync_failed, class}}

  defp delta_failure({:error, class, answer}),
    do: {:error, {:delta_sync_failed, class}, answer}

  defp bootstrap(integration, feed),
    do: integration |> run_bootstrap(feed) |> bootstrap_outcome(integration, feed)

  defp run_bootstrap(integration, :default) do
    case Config.outlook_calendar_api_module().bootstrap_sync(integration) do
      {:ok, updated} ->
        # Opportunistic webhook (re-)registration. Non-fatal: a seeded delta
        # link is enough on its own, the next click/sweep can keep things current.
        Config.outlook_calendar_api_module().register_graph_subscription(updated)
        :ok

      error ->
        error
    end
  end

  defp run_bootstrap(integration, feed) do
    case GraphSubscription.bootstrap_sync(integration, feed) do
      {:ok, _integration} -> :ok
      error -> error
    end
  end

  defp bootstrap_outcome(:ok, _integration, _feed), do: :bootstrapped

  defp bootstrap_outcome({:error, reason, _message}, _integration, :default)
       when is_refusal(reason),
       do: {:error, reason}

  defp bootstrap_outcome({:error, reason, _message} = refused, _integration, _feed)
       when is_refusal(reason),
       do: {:error, reason, refused}

  defp bootstrap_outcome(error, integration, :default) do
    log_bootstrap_failure(integration, :default, error)
    {:error, {:bootstrap_failed, error_class(error)}}
  end

  # Logged once, with what Graph answered, by `log_calendar_failure/2`.
  defp bootstrap_outcome(error, _integration, _feed),
    do: {:error, {:bootstrap_failed, error_class(error)}, error}

  defp log_bootstrap_failure(integration, feed, error) do
    Logger.warning("Outlook bootstrap failed during refresh",
      calendar_integration_id: integration.id,
      feed: feed_kind(feed),
      error: LogFormat.reason(error)
    )
  end

  defp log_calendar_failure(integration, failure) do
    error =
      case failure do
        {:error, _failure, answer} -> answer
        failure -> failure
      end

    Logger.warning("Outlook calendar feed failed; reading it again on the next sync",
      calendar_integration_id: integration.id,
      error: LogFormat.reason(error)
    )
  end

  defp feed_kind(:default), do: :default
  defp feed_kind({:calendar, _id}), do: :calendar

  defp error_class({:error, type, _message}) when is_atom(type),
    do: ErrorAnalysis.classify_error(type)

  defp error_class({:error, reason}), do: ErrorAnalysis.classify_error(reason)
  defp error_class(_other), do: :hard

  defp broadcast_complete(integration) do
    SyncBroadcast.broadcast_sync_complete(integration.user_id, integration.id)
  end
end
