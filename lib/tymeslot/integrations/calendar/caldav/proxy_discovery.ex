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
  delegator, or the delegator's home was listed without it. A delegator whose
  principal or home did not answer, or did not answer before the deadline,
  keeps the calendars last listed for them.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.CalDAV.{Base, Http, UrlBuilder, XmlHandler}
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Utils.UriUtils

  require Logger

  # The proxy step runs while the account owner waits on discovery. Each
  # delegator costs two requests, so delegators are asked a few at a time and
  # the step as a whole has a deadline (`:caldav_proxy_deadline_ms`).
  @max_delegators 20
  @max_concurrency 4
  @deadline_ms 15_000

  # What the proxy step learnt about delegated calendars: the homes it listed,
  # the homes it found but could not list, and whether any delegator could
  # not be placed at all (no answer about its principal, or none in time).
  @nothing_learnt %{listed: [], unlisted: [], unplaced?: true}

  @doc """
  `own` followed by the calendars delegated to the account, given the lookup
  of its own principal, then the delegated calendars the client already knows
  that this discovery could not confirm are gone (see the moduledoc). A failed
  lookup confirms nothing, so it adds no delegated calendars and keeps every
  known one.

  A delegated calendar whose href is already listed (in `own`, or through an
  earlier delegator) is not listed again. Only the href is compared: a
  calendar that is also shared into the account's own home under an href of
  its own (Nextcloud names it `<name>_shared_by_<owner>`) is listed twice,
  once under each.
  """
  @spec with_delegated(Base.client(), {:ok, String.t()} | {:error, term()}, [CalendarEntry.t()]) ::
          [CalendarEntry.t()]
  def with_delegated(client, {:error, reason}, own) do
    log_skipped(:principal, reason)
    own ++ still_known(client, own, @nothing_learnt)
  end

  def with_delegated(client, {:ok, principal_href}, own) do
    {found, learnt} = delegated_calendars(client, principal_href)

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

  defp delegated_calendars(client, principal_href) do
    case delegators(client, principal_href) do
      {:ok, delegators} ->
        {asked, beyond_cap} =
          delegators
          |> Enum.reject(fn {href, _access} -> same_href?(client, href, principal_href) end)
          |> Enum.split(@max_delegators)

        answers = ask_delegators(client, asked)

        learnt = %{
          listed: for({:listed, home, _entries} <- answers, do: home),
          unlisted: for({:unlisted, home} <- answers, do: home),
          unplaced?: beyond_cap != [] or length(answers) < length(asked) or :unplaced in answers
        }

        {for({:listed, _home, entries} <- answers, entry <- entries, do: entry), learnt}

      {:error, reason} ->
        log_skipped(:proxy_for, reason)
        {[], @nothing_learnt}
    end
  end

  # Write delegators first, so the cap drops read-only ones before writable
  # ones.
  defp delegators(client, principal_href) do
    with {:ok, %Req.Response{body: body}} <-
           propfind(client, principal_href, [:calendar_proxy_write_for, :calendar_proxy_read_for]),
         {:ok, %{write: write, read: read}} <- XmlHandler.parse_proxy_for(body) do
      {:ok, Enum.map(write, &{&1, :write}) ++ Enum.map(read, &{&1, :read})}
    end
  end

  # Each answer is `{:listed, home, entries}`, `{:unlisted, home}` or
  # `:unplaced`, in the order the delegators were given. The tasks a
  # collector runs send them here one by one, so the answers in by the
  # deadline count even while others still wait on the network; the
  # collector is then killed, and its linked tasks with it.
  defp ask_delegators(_client, []), do: []

  defp ask_delegators(client, delegators) do
    owner = self()
    ref = make_ref()

    collector =
      Tasks.async_nolink(Tymeslot.TaskSupervisor, fn ->
        delegators
        |> Enum.with_index()
        |> Tasks.async_stream(
          fn {delegator, index} ->
            send(owner, {ref, index, ask_delegator(client, delegator)})
          end,
          max_concurrency: @max_concurrency,
          ordered: false,
          timeout: :infinity
        )
        |> Stream.run()
      end)

    deadline = System.monotonic_time(:millisecond) + deadline_ms()
    answers = await_answers(ref, collector, length(delegators), deadline, [])

    Task.shutdown(collector, :brutal_kill)
    flush_answers(ref)

    if length(answers) < length(delegators) do
      log_skipped(:deadline, {:unanswered, length(delegators) - length(answers)})
    end

    answers |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
  end

  defp await_answers(_ref, _collector, 0, _deadline, answers), do: answers

  defp await_answers(ref, collector, left, deadline, answers) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)
    monitor = collector.ref

    receive do
      {^ref, index, answer} ->
        await_answers(ref, collector, left - 1, deadline, [{index, answer} | answers])

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        answers
    after
      wait -> answers
    end
  end

  defp flush_answers(ref) do
    receive do
      {^ref, _index, _answer} -> flush_answers(ref)
    after
      0 -> :ok
    end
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
  # kept; one under neither is kept while some delegator could not be placed,
  # since it may be theirs.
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

  defp keep?(client, entry, %{listed: listed, unlisted: unlisted, unplaced?: unplaced?}) do
    cond do
      Enum.any?(listed, &under_home?(client, entry.path, &1)) -> false
      Enum.any?(unlisted, &under_home?(client, entry.path, &1)) -> true
      true -> unplaced?
    end
  end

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
  defp attribute(entry, owner, :write), do: Map.merge(entry, owner)
  defp attribute(entry, owner, :read), do: %{Map.merge(entry, owner) | read_only: true}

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

    %{owner_name: name, owner_address: address}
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
