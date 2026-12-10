defmodule Tymeslot.Integrations.Calendar.CalDAV.ProxyDiscovery do
  @moduledoc """
  Finds the calendars other people delegated to the connected CalDAV account,
  through the calendarserver.org proxy extension (Nextcloud and Baïkal, both
  sabre/dav; Zimbra with Apple iCal delegation).

  The account's own principal names, under `calendar-proxy-write-for` and
  `calendar-proxy-read-for`, the principals that made it their delegate. Each
  delegator's calendars stay in the delegator's own calendar home, which the
  delegate's credentials can list. Every href resolves against the
  integration's own origin, like the rest of discovery, so the calendars
  found here are written through the same path as the account's own.

  Best-effort for what it adds: a server without the extension, or any step
  that fails, adds no delegated calendars for that step, and the account's own
  calendars come back exactly as they were.

  Conservative for what it takes away. A rediscovery's answer replaces the
  integration's calendar list, and a calendar missing from it is deselected
  and reported to its owner as removed. So a delegated calendar the client
  already knows (`Client.known_calendars`) is only left out when the server
  said it is gone: the account's principal answered and no longer names its
  delegator, or the delegator's home was listed without it. A calendar whose
  own delegator (`CalendarEntry.owner_principal`) is still named but did not
  answer, or not before the deadline, or was past the cap on delegators
  asked, keeps its place; so does every known one when the account's
  principal or its delegations could not be read.

  The step runs while the account owner waits on discovery, so everything it
  asks the server (the principal lookup when discovery has not made one, the
  delegations, each delegator's principal and home) shares one deadline
  (`:caldav_proxy_deadline_ms`). The requests run in a collector process
  that stops with its caller, so a page closed mid-discovery stops them too.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.CalDAV.{Base, Http, UrlBuilder, XmlHandler}
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Utils.UriUtils

  require Logger

  # Each delegator costs two requests, so delegators are asked a few at a
  # time, and at most this many.
  @max_delegators 20
  @max_concurrency 4
  @deadline_ms 15_000

  # What the proxy step learnt about delegated calendars: the homes it listed,
  # the homes it found but could not list, and the delegators it could not
  # place (no answer about their principal, none in time, or past the cap).
  # `:all` when it could not read the delegations at all.
  @nothing_learnt %{listed: [], unlisted: [], unplaced: :all}

  @typedoc """
  The account's principal href, or a lookup for it that runs inside the
  step's deadline.
  """
  @type principal :: {:ok, String.t()} | (-> {:ok, String.t()} | {:error, term()})

  @doc """
  `own` followed by the calendars delegated to the account, then the
  delegated calendars the client already knows that this discovery could not
  confirm are gone (see the moduledoc). A failed principal lookup confirms
  nothing, so it adds no delegated calendars and keeps every known one.

  A delegated calendar whose href is already listed (in `own`, or through an
  earlier delegator) is not listed again. Only the href is compared: a
  calendar that is also shared into the account's own home under an href of
  its own (Nextcloud names it `<name>_shared_by_<owner>`) is listed twice,
  once under each.
  """
  @spec with_delegated(Base.client(), principal(), [CalendarEntry.t()]) :: [CalendarEntry.t()]
  def with_delegated(client, principal, own) do
    {found, learnt} = delegated_calendars(client, principal)

    listed =
      found
      |> Enum.reduce(Enum.reverse(own), fn entry, listed ->
        if Enum.any?(listed, &same_calendar?(client, &1, entry)),
          do: listed,
          else: [entry | listed]
      end)
      |> Enum.reverse()

    listed ++ still_known(client, listed, learnt)
  end

  # The collector sends what it learns here as it learns it: first the
  # delegators it will ask, then each one's answer, `{:listed, home,
  # entries}`, `{:unlisted, home}` or `:unplaced`, by its index. So what is
  # in by the deadline counts even while the rest still waits on the
  # network; the collector is then killed, and every request with it.
  defp delegated_calendars(client, principal) do
    owner = self()
    ref = make_ref()
    deadline = System.monotonic_time(:millisecond) + deadline_ms()
    collector = start_collector(owner, fn -> collect(client, principal, owner, ref) end)

    result =
      case await_delegators(ref, collector, deadline) do
        {:ok, asked, beyond_cap} ->
          answers = await_answers(ref, collector, length(asked), deadline, %{})

          if map_size(answers) < length(asked) do
            log_skipped(:deadline, {:unanswered, length(asked) - map_size(answers)})
          end

          {found(answers), learnt(asked, beyond_cap, answers)}

        {:error, step, reason} ->
          log_skipped(step, reason)
          {[], @nothing_learnt}
      end

    Task.shutdown(collector, :brutal_kill)
    flush_messages(ref)
    result
  end

  # Not linked to its owner, so a crash in it costs only the answers still
  # missing, which then count as unplaced. It stops when its owner does:
  # the work runs in a task linked to it, and with it every request in
  # flight.
  defp start_collector(owner, work) do
    Tasks.async_nolink(Tymeslot.TaskSupervisor, fn ->
      owner_monitor = Process.monitor(owner)
      %Task{ref: done} = Tasks.async(work)

      receive do
        {^done, _result} -> :ok
        {:DOWN, ^owner_monitor, :process, _pid, _reason} -> exit(:shutdown)
      end
    end)
  end

  defp collect(client, principal, owner, ref) do
    with {:ok, principal_href} <- lookup(principal),
         {:ok, delegators} <- delegators(client, principal_href) do
      {asked, beyond_cap} =
        delegators
        |> Enum.reject(fn {href, _access} -> same_href?(client, href, principal_href) end)
        |> Enum.split(@max_delegators)

      send(owner, {ref, :delegators, {:ok, asked, beyond_cap}})

      asked
      |> Enum.with_index()
      |> Tasks.async_stream(
        fn {delegator, index} -> send(owner, {ref, index, ask_delegator(client, delegator)}) end,
        max_concurrency: @max_concurrency,
        ordered: false,
        timeout: :infinity
      )
      |> Stream.run()
    else
      {:error, step, reason} -> send(owner, {ref, :delegators, {:error, step, reason}})
    end
  end

  defp lookup({:ok, principal_href}), do: {:ok, principal_href}

  defp lookup(fun) when is_function(fun, 0) do
    case fun.() do
      {:ok, principal_href} -> {:ok, principal_href}
      {:error, reason} -> {:error, :principal, reason}
    end
  end

  # Write delegators first, so the cap drops read-only ones before writable
  # ones.
  defp delegators(client, principal_href) do
    with {:ok, %Req.Response{body: body}} <-
           propfind(client, principal_href, [:calendar_proxy_write_for, :calendar_proxy_read_for]),
         {:ok, %{write: write, read: read}} <- XmlHandler.parse_proxy_for(body) do
      {:ok, Enum.map(write, &{&1, :write}) ++ Enum.map(read, &{&1, :read})}
    else
      {:error, reason} -> {:error, :proxy_for, reason}
    end
  end

  defp await_delegators(ref, collector, deadline) do
    monitor = collector.ref

    receive do
      {^ref, :delegators, result} -> result
      {:DOWN, ^monitor, :process, _pid, reason} -> {:error, :collector, reason}
    after
      time_left(deadline) -> {:error, :deadline, :delegations_unread}
    end
  end

  defp await_answers(_ref, _collector, 0, _deadline, answers), do: answers

  defp await_answers(ref, collector, left, deadline, answers) do
    monitor = collector.ref

    receive do
      {^ref, index, answer} when is_integer(index) ->
        await_answers(ref, collector, left - 1, deadline, Map.put(answers, index, answer))

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        answers
    after
      time_left(deadline) -> answers
    end
  end

  defp time_left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp flush_messages(ref) do
    receive do
      {^ref, _key, _value} -> flush_messages(ref)
    after
      0 -> :ok
    end
  end

  defp found(answers) do
    for {_index, {:listed, _home, entries}} <- Enum.sort(answers), entry <- entries, do: entry
  end

  defp learnt(asked, beyond_cap, answers) do
    unanswered =
      for {{principal_href, _access}, index} <- Enum.with_index(asked),
          Map.get(answers, index, :unplaced) == :unplaced,
          do: principal_href

    %{
      listed: for({:listed, home, _entries} <- Map.values(answers), do: home),
      unlisted: for({:unlisted, home} <- Map.values(answers), do: home),
      unplaced: unanswered ++ Enum.map(beyond_cap, &elem(&1, 0))
    }
  end

  defp deadline_ms, do: AppEnv.get_env(:tymeslot, :caldav_proxy_deadline_ms, @deadline_ms)

  defp ask_delegator(client, {principal_href, access}) do
    with {:ok, %Req.Response{body: principal_xml}} <-
           propfind(client, principal_href, [
             :displayname,
             :calendar_home_set,
             :calendar_user_address_set
           ]),
         {:ok, home_href} <- XmlHandler.parse_calendar_home_set(principal_xml) do
      case list_home(client, home_href) do
        {:ok, calendars} ->
          owner = owner(principal_xml, principal_href)
          {:listed, home_href, Enum.map(calendars, &attribute(&1, owner, access))}

        {:error, reason} ->
          log_skipped(:delegator_home, reason)
          {:unlisted, home_href}
      end
    else
      {:error, reason} ->
        log_skipped(:delegator, reason)
        :unplaced
    end
  end

  defp list_home(client, home_href) do
    with {:ok, %Req.Response{body: listing}} <-
           Http.propfind(
             UrlBuilder.build_calendar_url(client.base_url, home_href),
             client.username,
             client.password,
             max_attempts: 1
           ) do
      XmlHandler.parse_calendar_discovery(listing)
    end
  end

  # The delegated calendars the client already knows that this discovery did
  # not list and cannot say are gone (see the moduledoc): one under a home
  # that was listed is gone; one under a home that could not be listed is
  # kept; one under neither is kept when its delegator could not be placed.
  defp still_known(client, listed, learnt) do
    for entry <- known_delegated(client),
        not Enum.any?(listed, &same_calendar?(client, &1, entry)),
        keep?(client, entry, learnt),
        do: %{entry | selected: false}
  end

  defp known_delegated(client) do
    client
    |> Map.get(:known_calendars, [])
    |> Enum.map(&CalendarEntry.normalize/1)
    |> Enum.filter(&(CalendarEntry.owner_label(&1) != nil and is_binary(&1.path || &1.id)))
    |> Enum.map(&CalendarEntry.with_defaults/1)
  end

  defp keep?(client, entry, %{listed: listed, unlisted: unlisted, unplaced: unplaced}) do
    cond do
      Enum.any?(listed, &under_home?(client, entry.path, &1)) -> false
      Enum.any?(unlisted, &under_home?(client, entry.path, &1)) -> true
      true -> maybe_unplaced?(client, entry, unplaced)
    end
  end

  # A calendar listed before its delegator was recorded on it may be any
  # unplaced delegator's.
  defp maybe_unplaced?(_client, _entry, :all), do: true
  defp maybe_unplaced?(_client, %{owner_principal: nil}, unplaced), do: unplaced != []

  defp maybe_unplaced?(client, %{owner_principal: principal_href}, unplaced),
    do: Enum.any?(unplaced, &same_href?(client, &1, principal_href))

  defp under_home?(client, path, home) do
    String.starts_with?(
      comparable(client, path),
      comparable(client, home) |> String.trim_trailing("/") |> Kernel.<>("/")
    )
  end

  defp comparable(client, href),
    do: client.base_url |> UrlBuilder.build_calendar_url(href) |> UriUtils.safe_decode()

  # A server is free to report write privileges on a read delegator's
  # calendars; the delegation is the narrower grant, so it wins.
  defp attribute(entry, owner, :write), do: struct!(entry, owner)
  defp attribute(entry, owner, :read), do: %{struct!(entry, owner) | read_only: true}

  defp owner(principal_xml, principal_href) do
    name =
      case XmlHandler.parse_displayname(principal_xml) do
        {:ok, name} -> name
        {:error, _reason} -> last_segment(principal_href)
      end

    address =
      case XmlHandler.parse_calendar_user_address_set(principal_xml) do
        {:ok, [address | _rest]} -> address
        {:error, _reason} -> nil
      end

    %{owner_name: name, owner_address: address, owner_principal: principal_href}
  end

  defp last_segment(href) do
    case String.split(href, "/", trim: true) do
      [] -> href
      segments -> segments |> List.last() |> UriUtils.safe_decode()
    end
  end

  defp propfind(client, href, properties) do
    Http.propfind(
      UrlBuilder.build_calendar_url(client.base_url, href),
      client.username,
      client.password,
      body: XmlHandler.build_propfind_request(properties: properties),
      depth: "0",
      max_attempts: 1
    )
  end

  defp same_calendar?(client, a, b), do: same_href?(client, a.path, b.path)

  defp same_href?(client, a, b) do
    UriUtils.uri_safe_match?(
      UrlBuilder.build_calendar_url(client.base_url, a),
      UrlBuilder.build_calendar_url(client.base_url, b)
    )
  end

  # The reason only: hrefs name the people involved and calendar names are
  # theirs, so neither is logged. A 401 here is not read as rejected
  # credentials: the account's own calendars were just listed with them.
  defp log_skipped(step, reason) do
    Logger.info("CalDAV delegated calendars skipped",
      step: step,
      reason: LogFormat.reason(reason)
    )
  end
end
