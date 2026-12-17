defmodule Tymeslot.Security.EventBursts do
  @moduledoc """
  Counts security events and alerts the operator when they come in bursts.

  `SecurityLogger.log_security_event/3` hands every event to `record/2`, which
  counts the few types worth an alert and ignores the rest. An event on its own
  is a log line; a burst of them raises one `:security_event_burst` admin
  alert.

  ## Families

  Each family is counted over a sliding window, and bursts once it holds more
  than its threshold:

  | Family | Counts | Default |
  |---|---|---|
  | `:failed_logins_by_source` | different addresses tried from one source | 10 in 10 minutes |
  | `:failed_logins_by_account` | different sources trying one address | 5 in 10 minutes |
  | `:account_throttles` | different accounts throttled for failed logins | 5 in an hour |
  | `:honeypot_trips` | forms a bot filled in, on any page | 20 in an hour |
  | `:limit_refusals` | sign-in and account requests refused by a rate limit | 100 in an hour |

  Any of them can be overridden, in part or whole:

      config :tymeslot, :security_event_bursts,
        failed_logins_by_source: [threshold: 20, window_seconds: 600]

  A sign-in the rate limiter refused counts as a failed login too: a run from
  one source is soon refused before its passwords are checked, and would
  otherwise drop out of sight. A source is the unit a client controls
  (`RateLimiter.source_key/1`); a login without a usable client address
  belongs to none and is left out of both login families.

  ## How often it alerts

  A sustained attack crosses its threshold again with every event. Each subject
  (a source, an account, or the whole site) alerts once a day, and each family
  at most three times an hour, so an attack from many sources sends a few
  emails rather than one per source. A subject held back by the family's cap
  alerts later if it is still at it, and so does one whose alert could not be
  sent.

  The counts are `RateLimit` buckets: per node, and gone with a restart. They
  are kept whether or not admin alerts are enabled. Their keys hold digests,
  never an address, and the alert carries only the truncated network and the
  masked email.

  ## Bounded under attack

  The attacker chooses the addresses being counted, so a distinct count stops
  recording once it is over its threshold, and the addresses tried by a source
  that is over its own are not counted per account. One source therefore adds a
  fixed number of rows, however many addresses it invents.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.Logging.EmailMasker
  alias Tymeslot.Security.IPNormaliser
  alias Tymeslot.Security.RateLimit
  alias Tymeslot.Security.RateLimiter

  @defaults %{
    failed_logins_by_source: [threshold: 10, window_seconds: 600],
    failed_logins_by_account: [threshold: 5, window_seconds: 600],
    account_throttles: [threshold: 5, window_seconds: 3_600],
    honeypot_trips: [threshold: 20, window_seconds: 3_600],
    limit_refusals: [threshold: 100, window_seconds: 3_600]
  }

  @honeypot_suffix "_honeypot_triggered"

  # The `limit_type` `Auth.Authentication` logs a refused sign-in under.
  @login_limit_type "authentication"

  # `Auth.Verification` logs a refused resend from the decoy sign-up screen
  # under this as well as under its usual `limit_type`.
  @decoy_resend_limit_type "email_verification_honeypot"

  @subject_cooldown_ms :timer.hours(24)
  @family_window_ms :timer.hours(1)
  @family_alerts_per_window 3

  # The subject of a family counted across the whole site.
  @site "site"

  @doc """
  Counts one security event, raising an admin alert when it makes a burst.

  Takes the details as `SecurityLogger.log_security_event/3` received them, with
  the raw `:email` and `:ip_address`: masked forms are shared by different
  accounts and sources, which would then count as one.
  """
  @spec record(String.t(), map()) :: :ok
  def record("authentication_failure" = event_type, details),
    do: count_failed_login(event_type, details)

  def record("rate_limit_violation", %{limit_type: @decoy_resend_limit_type}), do: :ok

  def record("rate_limit_violation" = event_type, details) do
    if details[:limit_type] == @login_limit_type, do: count_failed_login(event_type, details)

    if hit?(:limit_refusals), do: alert(:limit_refusals, @site, event_type, %{})
    :ok
  end

  def record("account_lockout" = event_type, %{lockout_type: "account_throttled"} = details) do
    with {:ok, email} <- normalise_email(details[:email]),
         true <- distinct_hit?(:account_throttles, @site, email) do
      alert(:account_throttles, @site, event_type, %{})
    end

    :ok
  end

  def record(event_type, _details) do
    if String.ends_with?(event_type, @honeypot_suffix) and hit?(:honeypot_trips) do
      alert(:honeypot_trips, @site, event_type, %{})
    end

    :ok
  end

  defp count_failed_login(event_type, details) do
    with {:ok, network} <- IPNormaliser.truncate_for_log(details[:ip_address]),
         {:ok, email} <- normalise_email(details[:email]) do
      source = RateLimiter.source_key(details[:ip_address])

      cond do
        distinct_hit?(:failed_logins_by_source, source, email) ->
          alert(:failed_logins_by_source, source, event_type, %{source_network: network})

        distinct_hit?(:failed_logins_by_account, email, source) ->
          # No `user_id` when no account has the address, or when the limiter
          # refused the sign-in before looking it up.
          context = %{email_masked: EmailMasker.mask_email(email) || "an unreadable address"}
          user = Map.filter(details, fn {key, id} -> key == :user_id and is_integer(id) end)
          alert(:failed_logins_by_account, email, event_type, Map.merge(context, user))

        true ->
          :ok
      end
    end

    :ok
  end

  defp normalise_email(email) when is_binary(email),
    do: {:ok, email |> String.trim() |> String.downcase()}

  defp normalise_email(_missing), do: :error

  # Counts an event of a site-wide family; true when that makes a burst.
  defp hit?(family) do
    {threshold, window_ms} = limits(family)
    over?(RateLimit.hit(bucket(family, @site), window_ms, threshold))
  end

  # Counts `item` towards `subject` unless it is already counted in the
  # window; true when that, or an earlier item, makes a burst.
  defp distinct_hit?(family, subject, item) do
    {threshold, window_ms} = limits(family)
    bucket = bucket(family, subject)

    cond do
      RateLimit.get(bucket, window_ms) > threshold ->
        true

      RateLimit.take([{"#{bucket}:#{digest(item)}", window_ms, 1}], 1) == :ok ->
        over?(RateLimit.hit(bucket, window_ms, threshold))

      true ->
        false
    end
  end

  defp over?({:allow, _count}), do: false
  defp over?({:deny, _wait_ms}), do: true

  # Both caps are charged together or not at all, so a subject the family's cap
  # holds back keeps its own alert for later. An alert that failed hands back
  # the subject's cap only: the family's still bounds how often a database that
  # is down is tried again, in the middle of a sign-in.
  defp alert(family, subject, event_type, context) do
    subject_cap = {"#{bucket(family, subject)}:alerted", @subject_cooldown_ms, 1}

    family_cap =
      {"security_burst_alerts:#{family}", @family_window_ms, @family_alerts_per_window}

    with :ok <- RateLimit.take([subject_cap, family_cap], 1),
         {:error, _reason} <- report(family, event_type, context) do
      RateLimit.release([subject_cap], 1)
    end

    :ok
  end

  defp report(family, event_type, context) do
    {threshold, window_ms} = limits(family)
    minutes = div(window_ms, :timer.minutes(1))

    AdminAlerts.report(:security_event_burst,
      summary: "#{summary(family, threshold, context)} within #{minutes} minutes",
      context:
        Map.merge(context, %{
          family: family,
          threshold: threshold,
          window_minutes: minutes,
          last_event: event_type,
          detected_at: DateTime.to_iso8601(Clock.utc_now())
        })
    )
  end

  defp summary(:failed_logins_by_source, threshold, %{source_network: network}),
    do: "Failed logins for more than #{threshold} different email addresses from #{network}"

  defp summary(:failed_logins_by_account, threshold, %{email_masked: email}),
    do: "Failed logins for #{email} from more than #{threshold} different sources"

  defp summary(:account_throttles, threshold, _context),
    do: "More than #{threshold} accounts throttled for failed logins"

  defp summary(:honeypot_trips, threshold, _context),
    do: "More than #{threshold} forms submitted by bots that filled in the honeypot"

  defp summary(:limit_refusals, threshold, _context),
    do: "More than #{threshold} sign-in and account requests refused by a rate limit"

  defp limits(family) do
    overrides = :tymeslot |> AppEnv.get_env(:security_event_bursts, []) |> Keyword.get(family, [])
    limits = @defaults |> Map.fetch!(family) |> Keyword.merge(overrides)

    {limits[:threshold], :timer.seconds(limits[:window_seconds])}
  end

  defp bucket(family, subject), do: "security_burst:#{family}:#{digest(subject)}"

  defp digest(value), do: :sha256 |> :crypto.hash(value) |> Base.encode16()
end
