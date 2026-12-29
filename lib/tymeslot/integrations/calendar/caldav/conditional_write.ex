defmodule Tymeslot.Integrations.Calendar.CalDAV.ConditionalWrite do
  @moduledoc """
  The conditional write every CalDAV update goes through: read a resource
  with its ETag, and PUT a new document back under `If-Match` so that a
  concurrent change is detected rather than overwritten.

  A `412 Precondition Failed` is resolved by the caller's
  `ConflictResolution` policy. A server that answers a conditional PUT with
  `409` instead of `412` follows the same policy when a real ETag was sent;
  when only `If-Match: *` was sent the write is simply replayed
  unconditionally, since that condition guarded nothing.

  A write is not meant to create the resource it changes. A server refuses
  `If-Match` alike for a resource that has changed and for one that is gone,
  and an unconditional PUT to one that is gone stores it anew, so a refused
  condition is only overridden once a read has found the resource there.
  Absence is `{:error, :not_found}`, and the caller decides what follows. The
  read and the PUT are two requests: a deletion that lands between them goes
  unseen.

  An update can take several requests: a probe for the ETag, a refused
  conditional PUT, a re-read and a second PUT. `with_deadline/1` gives them
  one shared deadline, so the whole chain ends inside the calendar worker's
  time limit instead of being killed there with its last write in flight.
  """

  alias Tymeslot.Infrastructure.Retry
  alias Tymeslot.Integrations.Calendar.CalDAV.{Base, Client, ConflictResolution, Http, Scheduling}

  require Logger

  # The calendar worker abandons an operation after 90 s
  # (`CalendarEventWorker`), so the chain is given less than that: one retry
  # delay and the work around the requests still fit in the margin.
  @chain_budget_ms 80_000

  # `Http.put_event/5`'s own default, which a deadline can only shorten.
  @write_timeout_ms 45_000

  # What `once/1` keeps back of the deadline.
  @read_back_ms 15_000

  # What a write is answered with when nothing says whether the server stored
  # it: the connection failed, a time limit passed, or a 5xx came from the
  # server or from a proxy that had given up on it.
  @unanswered [
    :network_error,
    :timeout,
    :server_error,
    :service_unavailable,
    :server_unresponsive
  ]

  @doc """
  Starts the deadline every request of one update shares, unless `opts`
  already carries one. Each request then waits at most what is left of it,
  and none is sent once it has passed; that request answers
  `{:error, :timeout}` instead. Without a deadline in `opts` each request
  keeps its own timeout.
  """
  @spec with_deadline(keyword()) :: keyword()
  def with_deadline(opts),
    do: Keyword.put_new_lazy(opts, :deadline, fn -> now() + @chain_budget_ms end)

  @doc """
  Whether a write that failed with `reason` may have been stored all the
  same. Every other reason is the server's refusal.
  """
  @spec unanswered?(term()) :: boolean()
  def unanswered?({:unexpected_status, status}), do: status in 200..299
  def unanswered?(reason), do: reason in @unanswered

  @doc """
  `opts` for a write whose caller reads the resource back when the answer is
  lost, instead of having it sent again: only a request that never reached
  the server is repeated, and is `{:error, {:unsent, reason}}` when it still
  does not reach it. The write ends early enough before the deadline to
  leave time for the read.
  """
  @spec once(keyword()) :: keyword()
  def once(opts) do
    retry_opts =
      opts
      |> Keyword.get(:retry_opts, [])
      |> Keyword.put(:retriable?, &(&1 == {:unsent, :network_error}))

    opts = Keyword.merge(opts, retry_opts: retry_opts, report_unsent: true)

    if opts[:deadline],
      do: Keyword.update!(opts, :deadline, &(&1 - @read_back_ms)),
      else: opts
  end

  @doc "How long one write request may take, for `within_deadline/3`."
  @spec write_timeout(keyword()) :: pos_integer()
  def write_timeout(opts), do: Keyword.get(opts, :timeout, @write_timeout_ms)

  @doc """
  Reads the resource at `url`: its iCalendar document and the ETag it came
  with, the pair a rewrite has to start from. `{:error, :not_found}` when the
  server has no event there.
  """
  @spec fetch_document(Base.client(), String.t(), keyword()) ::
          {:ok, String.t(), String.t() | nil} | {:error, Base.error_reason()}
  def fetch_document(client, url, opts) do
    result =
      within_deadline(opts, Keyword.get(opts, :read_timeout, 30_000), fn timeout ->
        Http.get_event(
          url,
          client.username,
          client.password,
          Keyword.put(opts, :timeout, timeout)
        )
      end)

    case result do
      {:ok, %Req.Response{body: body, headers: headers}} when is_binary(body) and body != "" ->
        {:ok, body, etag_from_headers(headers)}

      # A 200 with nothing in it describes no event, so there is nothing to
      # preserve: treat it as the absent resource it looks like.
      {:ok, %Req.Response{}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  PUTs `ical_data` to `url` under `If-Match: <etag>`, or `If-Match: *` when
  `etag` is `nil`, resolving a rejected precondition by `policy` (see
  `ConflictResolution`).
  """
  @spec put(
          Base.client(),
          String.t(),
          String.t(),
          String.t() | nil,
          ConflictResolution.t(),
          keyword()
        ) ::
          :ok | {:error, Http.write_error()}
  def put(client, url, ical_data, etag, policy, opts) do
    base_put_opts =
      if(etag, do: [operation: :update, if_match: etag], else: [operation: :update]) ++
        Keyword.take(opts, [:report_unsent]) ++ Scheduling.write_opts(client)

    # The time left is read on every attempt, so a retry gets only what the
    # first attempt left of the deadline.
    put_fun = fn ->
      within_deadline(opts, write_timeout(opts), fn timeout ->
        put_opts = Keyword.put(base_put_opts, :timeout, timeout)
        Http.put_event(url, client.username, client.password, ical_data, put_opts)
      end)
    end

    # The document is sent whole, so a retry cannot apply it twice. But a first
    # attempt that was stored and not answered (a 504 from a proxy, a closed
    # connection) has changed the ETag, and its retry is then refused with a
    # 412 that is the write's own doing: a 412 here does not prove that the
    # document was not stored. That is harmless to a caller that patches one
    # event, since what it writes over a re-read copy is the same values
    # again. A caller whose edit depends on what it finds, as moving or
    # splitting a series does, passes `once/1` and reads the resource back
    # (`CalDAV.SeriesRewrite`).
    retry_opts = [log_context: Client.log_context(client)] ++ Base.retry_opts(opts)
    raw_result = Retry.with_backoff(put_fun, retry_opts)

    case raw_result do
      {:ok, %Req.Response{status: status}} when status in [200, 201, 204] ->
        :ok

      # With no ETag all we sent was `If-Match: *`, which asserts nothing but
      # that the resource exists (RFC 7232 §3.1), so a 412 against it should
      # mean the event is absent. Not every server keeps to that: iCloud
      # refuses `If-Match: *` on an event it holds. The server is asked
      # before the event is reported missing, since a wrong `:not_found` sends
      # `CalendarEventSync` to recreate an event that is still there.
      {:error, :precondition_failed} when is_nil(etag) ->
        put_after_refused_wildcard(client, url, ical_data, policy, opts)

      {:error, :precondition_failed} ->
        handle_precondition_failed(client, url, ical_data, policy, opts)

      # The server rejected the conditional PUT with a 409. When all we sent
      # was `If-Match: *` there was no ETag and therefore no lost-update
      # protection to preserve — the condition asserted only that the event
      # exists, which a read establishes instead, so replaying it
      # unconditionally loses nothing and gets the write through on servers
      # that mishandle the conditional form.
      {:error, :conditional_not_supported} when is_nil(etag) ->
        Logger.warning("CalDAV server rejected If-Match: *, retrying unconditionally")
        overwrite(client, url, ical_data, opts)

      # With a real ETag the condition did carry a guarantee, so treat the 409
      # as the precondition failure the server meant it to be and let the
      # configured policy decide.
      {:error, :conditional_not_supported} ->
        handle_precondition_failed(client, url, ical_data, policy, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Absence is reported as `:not_found`, which is what lets `CalendarEventSync`
  # and `CalDAV.OfflineQueue` recreate an event that never landed or was
  # deleted in the organiser's client; none of the conflict policies can, since
  # each assumes a server copy to reconcile against. An event that is there
  # after all is written under the ETag the read returned, and so stays a
  # conditional write. One that comes back with no ETag has nothing to condition
  # on, and the refused `If-Match: *` guarded nothing, so it is replayed
  # unconditionally as a 409 against the same header is.
  defp put_after_refused_wildcard(client, url, ical_data, policy, opts) do
    case fetch_document(client, url, opts) do
      {:ok, _document, etag} when is_binary(etag) and etag != "" ->
        Logger.info(
          "CalDAV server refused If-Match: * on an existing event, retrying under its ETag"
        )

        put(client, url, ical_data, etag, policy, opts)

      {:ok, _document, _no_etag} ->
        Logger.warning(
          "CalDAV server refused If-Match: * on an existing event, retrying unconditionally"
        )

        force_put(client, url, ical_data, opts)

      {:error, reason} ->
        unread(reason)
    end
  end

  defp unread(reason) when reason in [:not_found, :gone] do
    Logger.info("CalDAV event absent on conditional update, reporting as not found")
    {:error, :not_found}
  end

  defp unread(reason), do: {:error, reason}

  # :fail — surface the conflict to the caller.
  defp handle_precondition_failed(_client, _url, _ical, :fail, _opts),
    do: {:error, :precondition_failed}

  # :keep_server — silently accept the server's version; next sync will
  # refresh the local cache.
  defp handle_precondition_failed(_client, _url, _ical, :keep_server, _opts),
    do: :ok

  # :keep_local — force-overwrite by repeating the PUT unconditionally.
  defp handle_precondition_failed(client, url, ical_data, :keep_local, opts),
    do: overwrite(client, url, ical_data, opts)

  # An unconditional PUT creates what it does not find, so the server is asked
  # first whether it holds something to overwrite.
  defp overwrite(client, url, ical_data, opts) do
    case fetch_document(client, url, opts) do
      {:ok, _document, _etag} -> force_put(client, url, ical_data, opts)
      {:error, reason} -> unread(reason)
    end
  end

  # An overwrite carrying no conditional header at all. `If-Match: *` is not a
  # substitute: it still asserts the resource exists, so a server is entitled
  # to refuse it.
  defp force_put(client, url, ical_data, opts) do
    result =
      within_deadline(opts, write_timeout(opts), fn timeout ->
        put_opts =
          [operation: :force_update, timeout: timeout] ++
            Keyword.take(opts, [:report_unsent]) ++ Scheduling.write_opts(client)

        Http.put_event(url, client.username, client.password, ical_data, put_opts)
      end)

    case result do
      {:ok, %Req.Response{status: status}} when status in [200, 201, 204] ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  The ETag to write under: the caller's cached one (`opts[:etag]`, from
  `provider_calendar_events.etag`), else whatever a HEAD probe finds, else
  the one a GET returns, else `nil`. The probe is for callers that do not
  know the current ETag, which includes every booking update.
  """
  @spec resolve_etag(String.t(), Base.client(), keyword()) :: String.t() | nil
  def resolve_etag(url, client, opts) do
    case Keyword.get(opts, :etag) do
      etag when is_binary(etag) and etag != "" -> etag
      _missing -> fetch_current_etag(url, client, opts)
    end
  end

  # HEAD is the cheap probe, but not every server answers it on an event
  # resource: iCloud returns 400 to the same URL it serves a GET on. A HEAD
  # the server answered with an error status, or with no ETag, is followed by
  # a GET, whose response carries the ETag on those servers. Only a 404 or 410
  # settles that there is nothing to read.
  #
  # A HEAD that got no answer at all (a timeout or a transport failure) is not
  # followed up: a server too slow for HEAD is too slow for GET, and the ETag
  # is optional, so the write proceeds without one. For the same reason the
  # probe as a whole, HEAD and GET together, gets `head_timeout`: it runs
  # under a deadline of its own, never later than the update's.
  defp fetch_current_etag(url, client, opts) do
    head_timeout = Keyword.get(opts, :head_timeout, 15_000)
    probe_deadline = now() + head_timeout
    probe_opts = Keyword.update(opts, :deadline, probe_deadline, &min(&1, probe_deadline))

    head =
      within_deadline(probe_opts, head_timeout, fn timeout ->
        Http.head_event(url, client.username, client.password, timeout: timeout)
      end)

    case head do
      {:ok, %{headers: headers}} ->
        etag_from_headers(headers) || etag_from_get(url, client, probe_opts)

      {:error, reason} when reason in [:not_found, :gone, :network_error, :timeout] ->
        nil

      {:error, _status_reason} ->
        etag_from_get(url, client, probe_opts)
    end
  end

  defp etag_from_get(url, client, opts) do
    case fetch_document(client, url, opts) do
      {:ok, _document, etag} -> etag
      {:error, _reason} -> nil
    end
  end

  @doc """
  Runs `request` with `nominal` cut to what is left of the deadline, or
  sends nothing once the deadline has passed. A write is never started
  without time to finish it; one cut short times out as any slow write
  does, instead of being killed by the worker after it. With
  `report_unsent: true` in `opts` (see `once/1`) a request that was not
  sent answers `{:error, {:unsent, :timeout}}`.
  """
  @spec within_deadline(keyword(), pos_integer(), (pos_integer() -> result)) ::
          result | {:error, :timeout | {:unsent, :timeout}}
        when result: term()
  def within_deadline(opts, nominal, request) do
    case Keyword.get(opts, :deadline) do
      nil ->
        request.(nominal)

      deadline ->
        case deadline - now() do
          left when left > 0 -> request.(min(nominal, left))
          _passed -> {:error, if(opts[:report_unsent], do: {:unsent, :timeout}, else: :timeout)}
        end
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc "The raw `ETag` response header, or `nil` when the server sent none."
  @spec etag_from_headers(map()) :: String.t() | nil
  def etag_from_headers(headers) do
    case Map.get(headers, "etag") do
      [etag | _rest] -> etag
      _other -> nil
    end
  end
end
