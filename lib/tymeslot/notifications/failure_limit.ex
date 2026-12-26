defmodule Tymeslot.Notifications.FailureLimit do
  @moduledoc """
  When an automation channel (a webhook, a Slack or a Telegram integration)
  that keeps failing is switched off: once ten deliveries in a row have failed
  and the first of them failed at least a day ago.

  Both are needed. A busy account sends ten messages within minutes, so the
  count alone would switch a channel off over an outage nobody had time to
  notice; the day alone would do it over two failures on a quiet account.

  A channel's row counts the run of failures in `failure_count` and dates it in
  `failing_since` (`IntegrationQueries.increment_failure/3`); a delivery that
  succeeds, or switching the channel back on, clears both.
  """

  alias Tymeslot.Clock

  @max_failures 10
  @min_failing_seconds 24 * 60 * 60

  @doc "Whether `channel` has failed often enough, and for long enough, to be switched off."
  @spec reached?(%{
          required(:failure_count) => non_neg_integer(),
          required(:failing_since) => DateTime.t() | nil,
          optional(atom()) => term()
        }) :: boolean()
  def reached?(%{failing_since: nil}), do: false

  def reached?(%{failure_count: count, failing_since: failing_since}) do
    count >= @max_failures and
      DateTime.diff(Clock.utc_now(), failing_since) >= @min_failing_seconds
  end
end
