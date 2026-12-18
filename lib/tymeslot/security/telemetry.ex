defmodule Tymeslot.Security.Telemetry do
  @moduledoc """
  Telemetry events emitted by the abuse defences: refused requests, bans and
  bot checks.

  Every event carries `%{count: 1}` and bounded tags only. A source is never
  named: not its address, not the key a limit counted it under, not the reason
  a ban was given.
  """

  alias Tymeslot.Security.RateLimiter.Limits

  # Limits that exist to keep one noisy source to a single log line. Refusing
  # one is housekeeping, not a refused action, so it is not counted.
  @log_gates [:scanner_probe, :live_socket_connect_log]

  @type ban_signal :: :scanner_probes | :rate_limits | :operator
  @type ban_surface :: :http | :live_socket
  @type captcha_form :: :signup | :booking | :contact
  @type captcha_provider :: :none | :recaptcha | :altcha
  @type captcha_result ::
          :passed | :skipped | :unchecked | :busy | :failed | :unavailable | :insecure_context

  @doc """
  Emits `[:tymeslot, :rate_limit, :refused]` for a refusal by the named limit
  (`Tymeslot.Security.RateLimiter.Limits`), by the label a caller gave its own
  bucket (`Tymeslot.Security.RateLimiter.check_bucket/2`), or by one of the
  login buckets and connection-test buckets, which are not in that table.
  Counts nothing for the log gates. The limit is always an atom written in
  code, never a bucket key, which names who was refused.
  """
  @spec rate_limit_refused(Limits.name() | atom()) :: :ok
  def rate_limit_refused(limit) when limit in @log_gates, do: :ok

  def rate_limit_refused(limit) when is_atom(limit) do
    :telemetry.execute([:tymeslot, :rate_limit, :refused], %{count: 1}, %{limit: limit})
  end

  @doc """
  Emits `[:tymeslot, :ban, :imposed]` for a ban on a source. `signal` is what
  earned it, and `duration_ms` how long it lasts.
  """
  @spec ban_imposed(ban_signal(), pos_integer()) :: :ok
  def ban_imposed(signal, duration_ms)
      when signal in [:scanner_probes, :rate_limits, :operator] do
    :telemetry.execute(
      [:tymeslot, :ban, :imposed],
      %{count: 1, duration_ms: duration_ms},
      %{signal: signal}
    )
  end

  @doc """
  Emits `[:tymeslot, :ban, :enforced]` for a request or socket event refused
  because its source is banned. A `surface` outside the known two is `:other`.
  """
  @spec ban_enforced(ban_surface() | nil) :: :ok
  def ban_enforced(surface) do
    surface = if surface in [:http, :live_socket], do: surface, else: :other
    :telemetry.execute([:tymeslot, :ban, :enforced], %{count: 1}, %{surface: surface})
  end

  @doc """
  Emits `[:tymeslot, :captcha, :verified]` for one bot check on a public
  form: whether it passed, did not run (`:skipped`: the check is off;
  `:unchecked`: the provider's verdict service could not be reached and the
  submission was let through; `:busy`: every verification slot on the node
  was taken, so the visitor was asked to try again), or why it did not pass.
  """
  @spec captcha_verified(captcha_form(), captcha_provider(), captcha_result()) :: :ok
  def captcha_verified(form, provider, result)
      when form in [:signup, :booking, :contact] and provider in [:none, :recaptcha, :altcha] and
             result in [
               :passed,
               :skipped,
               :unchecked,
               :busy,
               :failed,
               :unavailable,
               :insecure_context
             ] do
    :telemetry.execute([:tymeslot, :captcha, :verified], %{count: 1}, %{
      form: form,
      provider: provider,
      result: result
    })
  end
end
