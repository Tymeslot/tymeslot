defmodule Tymeslot.Security.BanTest do
  use ExUnit.Case, async: true

  @moduletag :security

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.ProcessScope
  alias Tymeslot.Security.Ban
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.LogCapture

  @ip "203.0.113.9"
  @other "198.51.100.7"
  @minute_us 60_000_000
  @day_us 24 * 60 * @minute_us

  describe "ban/3 and check/1" do
    test "refuses the banned source until the ban ends, and no other" do
      now = Ban.now()
      assert :ok = Ban.ban(@ip, :timer.minutes(5), "manual", now)

      assert {:banned, 300_000} = Ban.check(@ip, %{}, now)
      assert Ban.check(@other, %{}, now) == :ok
      assert {:banned, 1} = Ban.check(@ip, %{}, now + 5 * @minute_us - 1)
      assert Ban.check(@ip, %{}, now + 5 * @minute_us) == :ok
    end

    test "keeps a longer ban the source already has" do
      now = Ban.now()
      Ban.ban(@ip, :timer.minutes(30), "manual", now)
      Ban.ban(@ip, :timer.minutes(5), "manual", now)

      assert {:banned, 1_800_000} = Ban.check(@ip, %{}, now)
    end

    test "lift/1 ends the ban" do
      Ban.ban(@ip, :timer.minutes(5), "manual")
      Ban.lift(@ip)

      assert Ban.check(@ip) == :ok
    end

    test "bans an IPv6 host by its /64" do
      Ban.ban("2001:db8:1:2::1", :timer.minutes(5), "manual")

      assert {:banned, _wait} = Ban.check("2001:db8:1:2:aaaa:bbbb:cccc:dddd")
      assert Ban.check("2001:db8:1:3::1") == :ok
    end

    test "never bans a private address, an unknown source or a trusted proxy" do
      with_scoped_config(:tymeslot, :trusted_proxies, ["192.0.2.0/24"])

      for ip <- ["10.0.0.1", "::ffff:192.168.1.1", "fd00::1", "unknown", nil, "192.0.2.10"] do
        assert Ban.ban(ip, :timer.minutes(5), "manual") == {:error, :exempt}, inspect(ip)
        assert Ban.check(ip) == :ok
      end
    end
  end

  describe "signal/2" do
    test "five scanner probes ban the source for ten minutes" do
      now = Ban.now()
      for _probe <- 1..4, do: Ban.signal(@ip, :scanner_probe, now)
      assert Ban.check(@ip, %{}, now) == :ok

      Ban.signal(@ip, :scanner_probe, now)
      assert {:banned, 600_000} = Ban.check(@ip, %{}, now)
    end

    test "refusals by three different limits ban the source; one limit repeated does not" do
      now = Ban.now()
      for _refusal <- 1..10, do: Ban.signal(@ip, {:rate_limited, :booking_submit}, now)
      Ban.signal(@ip, {:rate_limited, :meeting_cancel}, now)
      assert Ban.check(@ip, %{}, now) == :ok

      Ban.signal(@ip, {:rate_limited, :guest_rsvp}, now)
      assert {:banned, _wait} = Ban.check(@ip, %{}, now)
    end

    test "evidence older than ten minutes does not count" do
      now = Ban.now()
      for _probe <- 1..4, do: Ban.signal(@ip, :scanner_probe, now)

      later = now + 10 * @minute_us
      Ban.signal(@ip, :scanner_probe, later)

      assert Ban.check(@ip, %{}, later) == :ok
    end

    test "evidence is counted per source" do
      now = Ban.now()
      for _probe <- 1..4, do: Ban.signal(@ip, :scanner_probe, now)
      Ban.signal(@other, :scanner_probe, now)

      assert Ban.check(@ip, %{}, now) == :ok
      assert Ban.check(@other, %{}, now) == :ok
    end

    test "repeated offences within a day double the ban, up to an hour" do
      {durations, _end} =
        Enum.map_reduce(1..5, Ban.now(), fn _offence, now ->
          probe_until_banned(@ip, now)
          {:banned, wait_ms} = Ban.check(@ip, %{}, now)
          {wait_ms, now + wait_ms * 1000}
        end)

      assert durations == Enum.map([10, 20, 40, 60, 60], &:timer.minutes/1)
    end

    test "offences are forgotten a day after the last ban ends" do
      now = Ban.now()
      probe_until_banned(@ip, now)
      later = now + 10 * @minute_us + 24 * 60 * @minute_us

      probe_until_banned(@ip, later)
      assert {:banned, 600_000} = Ban.check(@ip, %{}, later)
    end

    test "one limit refused many times keeps a single row of evidence" do
      now = Ban.now()

      for offset <- 1..1_000,
          do: Ban.signal(@ip, {:rate_limited, :altcha_challenge}, now + offset)

      assert evidence_rows(@ip) == 1
      assert Ban.check(@ip, %{}, now + 1_000) == :ok
    end

    test "a limit's latest refusal keeps it counting for ten minutes" do
      now = Ban.now()
      Ban.signal(@ip, {:rate_limited, :booking_submit}, now)
      Ban.signal(@ip, {:rate_limited, :booking_submit}, now + 5 * @minute_us)

      later = now + 12 * @minute_us
      Ban.signal(@ip, {:rate_limited, :meeting_cancel}, later)
      Ban.signal(@ip, {:rate_limited, :guest_rsvp}, later)

      assert {:banned, _wait} = Ban.check(@ip, %{}, later)
    end

    test "never records evidence against an exempt address" do
      now = Ban.now()
      for _probe <- 1..5, do: Ban.signal("10.0.0.1", :scanner_probe, now)

      assert Ban.check("10.0.0.1", %{}, now) == :ok
    end
  end

  describe "sweep/1" do
    test "removes evidence that has run out and keeps the rest" do
      now = Ban.now()
      Ban.signal(@ip, :scanner_probe, now - 10 * @minute_us)
      Ban.signal(@other, :scanner_probe, now - 10 * @minute_us + 1)

      Ban.sweep(now)

      assert evidence_rows(@ip) == 0
      assert evidence_rows(@other) == 1
    end

    test "removes a ban whose offence is forgotten" do
      now = Ban.now()
      Ban.ban(@ip, :timer.minutes(10), "manual", now - @day_us - 10 * @minute_us)

      Ban.sweep(now)

      assert ban_rows(@ip) == 0
    end

    test "keeps an ended ban's offence for the next ban's length" do
      now = Ban.now()
      Ban.ban(@ip, :timer.minutes(10), "manual", now - 20 * @minute_us)

      Ban.sweep(now)
      probe_until_banned(@ip, now)

      assert {:banned, 1_200_000} = Ban.check(@ip, %{}, now)
    end
  end

  describe "with the rate limiter" do
    test "a source refused by three different limits is banned" do
      for name <- [:meeting_cancel, :meeting_keep, :booking_submit], do: exhaust(name, @ip)

      assert {:banned, _wait} = Ban.check(@ip)
      assert Ban.check(@other) == :ok
    end

    test "limits marked `ban_evidence: false` are no evidence" do
      for name <- [:healthcheck, :freebusy, :meeting_ics], do: exhaust(name, @ip)

      assert Ban.check(@ip) == :ok
    end
  end

  describe "logging" do
    setup do
      LogCapture.attach(scope: :test)
    end

    test "a ban is logged once, with its reason and length" do
      for _probe <- 1..5, do: Ban.signal(@ip, :scanner_probe)

      assert [%{level: :warning, meta: meta}] = events("source_banned")
      assert meta.ip_address == "203.0.113.0/24"
      assert meta.reason == "scanner probes; 10 min, offence 1"
    end

    test "refusals of a banned source are logged at most once a minute" do
      now = Ban.now()
      Ban.ban(@ip, :timer.minutes(10), "manual", now)

      for offset <- [0, 1_000, 30_000_000],
          do: Ban.check(@ip, %{user_agent: "bot/1.0"}, now + offset)

      assert [%{meta: %{user_agent: "bot/1.0"}}] = events("ban_enforced")

      Ban.check(@ip, %{}, now + @minute_us)
      assert [_second] = events("ban_enforced")
    end

    test "a refusal names what the ban was for, what is left of it and which offence" do
      now = Ban.now()
      for _probe <- 1..5, do: Ban.signal(@ip, :scanner_probe, now)

      Ban.check(@ip, %{}, now + 30_000_000)

      assert [%{meta: meta}] = events("ban_enforced")
      assert meta.reason == "scanner probes; 10 min left, offence 1"

      Ban.check(@ip, %{}, now + 9 * @minute_us + 30_000_000)

      assert [%{meta: meta}] = events("ban_enforced")
      assert meta.reason == "scanner probes; 1 min left, offence 1"
    end

    test "refusals arriving together are logged once between them" do
      now = Ban.now()
      rounds = 300

      # Many rounds, since any one may happen to run its refusals in turn.
      for round <- 1..rounds do
        ip = "203.0.#{div(round, 250)}.#{rem(round, 250) + 1}"
        Ban.ban(ip, :timer.minutes(10), "manual", now)
        refuse_together(ip, now)
      end

      assert length(events("ban_enforced")) == rounds
    end
  end

  # One refusal per scheduler, each spinning until all have started, so that
  # their checks run side by side.
  defp refuse_together(ip, now) do
    count = System.schedulers_online()
    arrived = :atomics.new(1, [])

    1..count
    |> Task.async_stream(
      fn _refusal ->
        :atomics.add(arrived, 1, 1)
        wait_for(arrived, count)
        Ban.check(ip, %{}, now)
      end,
      max_concurrency: count
    )
    |> Stream.run()
  end

  defp wait_for(arrived, count) do
    if :atomics.get(arrived, 1) < count, do: wait_for(arrived, count), else: :ok
  end

  defp probe_until_banned(ip, now),
    do: for(_probe <- 1..5, do: Ban.signal(ip, :scanner_probe, now))

  defp exhaust(name, ip) do
    fn -> RateLimiter.check(name, ip) end
    |> Stream.repeatedly()
    |> Enum.find(&match?({:error, :rate_limited, _message}, &1))
  end

  defp evidence_rows(ip),
    do: :ets.select_count(Ban.Signals, [{{{scoped(ip), :_}, :_}, [], [true]}])

  defp ban_rows(ip), do: length(:ets.lookup(Ban.Bans, scoped(ip)))

  defp scoped(ip), do: {ProcessScope.current(), RateLimiter.source_key(ip)}

  defp events(event_type),
    do: Enum.filter(LogCapture.drain(), &(&1.meta[:event_type] == event_type))
end
