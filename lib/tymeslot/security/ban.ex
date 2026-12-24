defmodule Tymeslot.Security.Ban do
  @moduledoc """
  Refuses a hostile source everywhere for a while. The rate limiter only ever
  refuses the one action whose limit tripped; a banned source is refused on
  every route and socket but the few machines call (see
  `TymeslotWeb.Plugs.RejectBannedSourcePlug`).

  A source is banned on evidence no ordinary visitor produces, reported
  through `signal/2` and counted over the last ten minutes:

    * five scanner probes (`TymeslotWeb.Plugs.RejectScannerProbesPlug` and
      `TymeslotWeb.Plugs.RejectMalformedPathPlug`), or
    * refusals by three different rate limits keyed on the source
      (`Tymeslot.Security.RateLimiter`; an entry can opt out with
      `ban_evidence: false`).

  A page that does not exist is not evidence: search engine crawlers and
  visitors with stale links ask for those. Neither is a honeypot trip. The
  forms answer one with a fake success so that a bot does not learn it was
  caught, which a ban would tell it, and a browser's autofill can trip one for
  a real person.

  Many people can share one address (an office NAT, a mobile carrier), so bans
  are short and grow only with repeated offences: the first lasts ten minutes,
  each one within a day of the last ban's end twice as long as the one
  before, up to an hour. A ban is logged as a `source_banned` security event,
  and its refusals as `ban_enforced`, at most once a minute. Both name what
  the ban was for and which offence it is.

  Never banned, since each could stand for every visitor at once: an address
  in a private range (it reaches the app only as a proxy hop), one in
  `TRUSTED_PROXIES`, and a source with no address. Addresses are keyed as the
  rate limiter keys them (`RateLimiter.source_key/1`), so an IPv6 host is
  banned by its /64.

  Like the rate limiter's, the tables live in memory on each node and empty on
  every deploy, and their rows are scoped by `Tymeslot.ProcessScope`. This
  process owns them and sweeps expired rows every `:clean_period`. While it
  restarts, nothing is banned.
  """

  use GenServer

  alias Tymeslot.AppEnv
  alias Tymeslot.ProcessScope
  alias Tymeslot.Security.PrivateIPv4
  alias Tymeslot.Security.PrivateIPv6
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SecurityLogger
  alias Tymeslot.Security.Telemetry
  alias Tymeslot.Security.TrustedProxies

  @bans Module.concat(__MODULE__, Bans)
  @signals Module.concat(__MODULE__, Signals)

  @minute_us 60_000_000
  @evidence_window_us 10 * @minute_us
  @first_ban_ms :timer.minutes(10)
  @longest_ban_ms :timer.hours(1)
  @strike_memory_us 24 * 60 * @minute_us
  @enforcement_log_every_us @minute_us
  @probes_for_ban 5
  @limits_for_ban 3
  @default_clean_period :timer.minutes(1)

  @type ip :: String.t() | :inet.ip_address() | nil
  @type signal :: :scanner_probe | {:rate_limited, atom()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Whether `ip` is banned: `:ok`, or `{:banned, retry_after_ms}`. A refusal is
  logged at most once a minute per ban, with the `:user_agent` in `details`,
  and counted every time, by the `:surface` in `details` (`:http` or
  `:live_socket`).
  """
  @spec check(ip(), map(), integer()) :: :ok | {:banned, pos_integer()}
  def check(ip, details \\ %{}, now \\ now()) do
    key = scoped(ip)

    case :ets.lookup(@bans, key) do
      [{^key, until, strikes, _forget_at, _logged_until, reason}] when until > now ->
        if claim_enforcement_log?(key, now),
          do: log_enforced(ip, details, reason, until - now, strikes)

        Telemetry.ban_enforced(details[:surface])
        {:banned, ceil((until - now) / 1000)}

      _none_or_over ->
        :ok
    end
  rescue
    error in ArgumentError -> restart_gap(error, __STACKTRACE__)
  end

  @doc """
  Bans `ip` for `duration_ms`, or keeps a longer ban it already has, and
  counts it as an offence for the next ban's length. For an operator's
  console; the application bans through `signal/2`. An address that is never
  banned answers `{:error, :exempt}`.
  """
  @spec ban(ip(), pos_integer(), String.t(), integer()) :: :ok | {:error, :exempt}
  def ban(ip, duration_ms, reason, now \\ now())
      when is_integer(duration_ms) and duration_ms > 0 do
    with {:ok, key} <- bannable(ip) do
      until = max(now + duration_ms * 1000, banned_until(key, now))
      impose(key, until, strikes(key, now) + 1, ip, {:operator, reason}, now)
    end
  rescue
    error in ArgumentError -> restart_gap(error, __STACKTRACE__)
  end

  @doc "Lifts any ban on `ip` and forgets its offences and evidence."
  @spec lift(ip()) :: :ok
  def lift(ip) do
    key = scoped(ip)
    :ets.delete(@bans, key)
    forget_evidence(key)
    :ok
  rescue
    error in ArgumentError -> restart_gap(error, __STACKTRACE__)
  end

  @doc """
  Records one piece of evidence against `ip`, and bans it once the evidence
  of the last ten minutes is enough. Evidence against a banned source, or an
  address that is never banned, is dropped.
  """
  @spec signal(ip(), signal(), integer()) :: :ok
  def signal(ip, signal, now \\ now()) do
    with {:ok, key} <- bannable(ip) do
      if banned_until(key, now) <= now, do: record(key, signal, ip, now)
    end

    :ok
  rescue
    error in ArgumentError -> restart_gap(error, __STACKTRACE__)
  end

  # Evidence rows are `{{key, item}, expires_at}` in an ordered set, so a
  # source's rows are one contiguous range that the selects below walk without
  # scanning the table. A limit's refusals share one item, `{:rate_limited,
  # name}`, and each refusal only moves its expiry; each probe is an item of its
  # own. Enough evidence bans the source and clears its rows, so between bans a
  # source holds at most two limit rows and four probe rows, however often it
  # hits one limit.
  defp record(key, signal, ip, now) do
    :ets.select_delete(@signals, [{{{key, :_}, :"$1"}, [{:"=<", :"$1", now}], [true]}])
    :ets.insert(@signals, {{key, item(signal)}, now + @evidence_window_us})

    case evidence(:ets.select(@signals, [{{{key, :"$1"}, :_}, [], [:"$1"]}])) do
      nil ->
        :ok

      {_signal, _reason} = earned ->
        strikes = strikes(key, now) + 1
        duration_ms = min(@first_ban_ms * 2 ** (strikes - 1), @longest_ban_ms)
        impose(key, now + duration_ms * 1000, strikes, ip, earned, now)
    end
  end

  defp item(:scanner_probe), do: {:scanner_probe, :erlang.unique_integer()}
  defp item({:rate_limited, _name} = signal), do: signal

  defp evidence(items) do
    limits = for {:rate_limited, name} <- items, do: name

    cond do
      Enum.count(items, &match?({:scanner_probe, _id}, &1)) >= @probes_for_ban ->
        {:scanner_probes, "scanner probes"}

      length(limits) >= @limits_for_ban ->
        {:rate_limits, "refused by #{Enum.join(Enum.sort(limits), ", ")}"}

      true ->
        nil
    end
  end

  defp forget_evidence(key),
    do: :ets.select_delete(@signals, [{{{key, :_}, :_}, [], [true]}])

  # A row is `{key, until, strikes, forget_at, log_due_at, reason}`.
  defp impose(key, until, strikes, ip, {signal, reason}, now) do
    :ets.insert(@bans, {key, until, strikes, until + @strike_memory_us, now, reason})
    forget_evidence(key)
    Telemetry.ban_imposed(signal, div(until - now, 1000))

    SecurityLogger.log_security_event(
      "source_banned",
      %{
        ip_address: to_string_ip(ip),
        reason: "#{reason}; #{minutes(until - now)} min, offence #{strikes}"
      },
      :warning
    )

    :ok
  end

  # Takes this minute's log line in one step, so that refusals arriving
  # together write it once between them.
  defp claim_enforcement_log?(key, now) do
    row = {key, :"$1", :"$2", :"$3", :"$4", :"$5"}
    next = now + @enforcement_log_every_us
    claimed = {{{:const, key}, :"$1", :"$2", :"$3", next, :"$5"}}

    :ets.select_replace(@bans, [{row, [{:"=<", :"$4", now}], [claimed]}]) == 1
  end

  defp log_enforced(ip, details, reason, left_us, strikes) do
    # Rounded up: a ban with seconds to run has not ended.
    minutes_left = minutes(left_us + @minute_us - 1)

    SecurityLogger.log_security_event(
      "ban_enforced",
      %{
        ip_address: to_string_ip(ip),
        user_agent: details[:user_agent],
        reason: "#{reason}; #{minutes_left} min left, offence #{strikes}"
      },
      :warning
    )
  end

  defp banned_until(key, now) do
    case :ets.lookup(@bans, key) do
      [{^key, until, _strikes, _forget_at, _log_due_at, _reason}] -> until
      [] -> now
    end
  end

  # Offences are remembered for a day after the ban they earned ends.
  defp strikes(key, now) do
    case :ets.lookup(@bans, key) do
      [{^key, _until, strikes, forget_at, _log_due_at, _reason}] when forget_at > now -> strikes
      _none_or_forgotten -> 0
    end
  end

  defp bannable(ip) do
    case parse(ip) do
      {:ok, address} -> if exempt?(address), do: {:error, :exempt}, else: {:ok, scoped(address)}
      :error -> {:error, :exempt}
    end
  end

  defp parse(ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, address} -> {:ok, PrivateIPv6.unmap(address)}
      {:error, _reason} -> :error
    end
  end

  defp parse(ip) when is_tuple(ip) do
    if :inet.is_ip_address(ip), do: {:ok, PrivateIPv6.unmap(ip)}, else: :error
  end

  defp parse(_ip), do: :error

  defp exempt?(address) when tuple_size(address) == 4,
    do: PrivateIPv4.private?(address) or trusted_proxy?(address)

  defp exempt?(address), do: PrivateIPv6.private?(address) or trusted_proxy?(address)

  defp trusted_proxy?(address) do
    :tymeslot
    |> AppEnv.get_env(:trusted_proxies, [])
    |> Enum.any?(&TrustedProxies.contains?(TrustedProxies.parse!(&1), address))
  end

  defp scoped(ip), do: {ProcessScope.current(), RateLimiter.source_key(ip)}

  defp to_string_ip(ip) when is_tuple(ip), do: ip |> :inet.ntoa() |> to_string()
  defp to_string_ip(ip), do: ip

  defp minutes(duration_us), do: div(duration_us, @minute_us)

  @doc false
  # Removes every expired row; for the sweep and for tests.
  @spec sweep(integer()) :: :ok
  def sweep(now \\ now()) do
    :ets.select_delete(@bans, [{{:_, :_, :_, :"$1", :_, :_}, [{:"=<", :"$1", now}], [true]}])
    :ets.select_delete(@signals, [{{:_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
    :ok
  end

  @doc false
  # The bans' clock, for tests that pass their own `now`.
  @spec now() :: integer()
  def now, do: System.monotonic_time(:microsecond)

  @impl GenServer
  def init(opts) do
    for {table, type} <- [{@bans, :set}, {@signals, :ordered_set}] do
      :ets.new(table, [
        :named_table,
        type,
        :public,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    clean_period = Keyword.get(opts, :clean_period, @default_clean_period)
    schedule_clean(clean_period)
    {:ok, clean_period}
  end

  @impl GenServer
  def handle_info(:clean, clean_period) do
    sweep()
    schedule_clean(clean_period)
    {:noreply, clean_period}
  end

  defp schedule_clean(clean_period), do: Process.send_after(self(), :clean, clean_period)

  # A missing table is the restart gap, in which nothing is banned or recorded.
  defp restart_gap(error, stacktrace) do
    if :ets.whereis(@bans) == :undefined or :ets.whereis(@signals) == :undefined,
      do: :ok,
      else: reraise(error, stacktrace)
  end
end
