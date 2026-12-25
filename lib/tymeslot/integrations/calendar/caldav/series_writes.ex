defmodule Tymeslot.Integrations.Calendar.CalDAV.SeriesWrites do
  @moduledoc """
  Writing part of a recurring event stored as one CalDAV resource: one
  occurrence deleted or edited, every occurrence edited, or the series split
  in two at an occurrence. The public entry points are
  `CalDAV.Events.delete_occurrence/4`, `update_occurrence/4`,
  `update_series/4` and `split_series/4`, which delegate here.

  `move_series/5` copies a whole series into another collection, on the same
  server or another, and deletes the original; it has no entry point on
  `CalDAV.Events`, since it needs two clients rather than one (see
  `Tymeslot.Integrations.Calendar.Events.move_caldav_series/4`).

  Each write rewrites the series' resource (see `ICalBuilder.Series`) and
  PUTs it back under `If-Match`: the cached document under its ETag when the
  cache holds both, else the server's copy, and on a 412 one re-read of the
  server's copy with the same rewrite applied to it (a split is made again
  whole from that copy, rather than ending it beside a tail split from the
  stale one). A write whose answer is lost is settled by reading the
  resource back (`CalDAV.SeriesRewrite`); one that cannot be settled is
  `{:error, {:unconfirmed, reason}}`: the calendar may hold the change.
  Always under the `:fail` policy: `:keep_local` would force a
  document built on a stale copy over a concurrent change, and
  `:keep_server` would report a change as made that is not on the calendar.
  """

  alias Tymeslot.Integrations.Calendar.CalDAV.{
    Base,
    Breaker,
    Client,
    ConditionalWrite,
    Http,
    Scheduling,
    SeriesRewrite,
    SeriesTiming,
    UrlBuilder
  }

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Retry
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series
  alias Tymeslot.Integrations.Calendar.Shared.HttpLogging
  alias Tymeslot.Utils.UriUtils

  require Logger

  @typedoc "One occurrence of the series stored at `href`, keyed as the cache keys it."
  @type occurrence :: %{
          required(:href) => String.t(),
          required(:key) => String.t(),
          required(:timezone) => String.t() | nil,
          required(:document) => String.t() | nil,
          required(:etag) => String.t() | nil,
          optional(:changes) => map(),
          optional(:scope) => :this_only | :following | :all
        }

  @typedoc "The resource a split series' following occurrences were written to."
  @type tail :: %{uid: String.t(), href: String.t(), document: String.t()}

  @typedoc "The series a move copies: its resource, and the document and ETag the cache holds of it."
  @type source :: %{href: String.t(), document: String.t() | nil, etag: String.t() | nil}

  @typedoc "Where a moved series now lives."
  @type moved :: %{
          uid: String.t(),
          href: String.t(),
          calendar_path: String.t(),
          source: :removed | :left_behind
        }

  @doc """
  Moves the series stored at `source.href` on `source_client`'s server into
  the collection `calendar_path` on `destination_client`'s, which may be
  another server with other credentials. Every request goes out on the
  client of the server it addresses.

  The series is copied first, the document as it stands (the cached one
  when the cache holds it with its ETag, else the server's copy) under a
  fresh `UID` on the master and every override (`ICalBuilder.Series.reuid/2`),
  created as `<calendar_path><uid>.ics` under `If-None-Match: *`. Only once
  the destination has accepted it is the original deleted, under `If-Match`
  with the ETag the copy was made from, so a series changed in the meantime
  is not deleted unseen. A delete refused for that reason means the copy is
  stale: it is deleted from the destination again, and the move is made
  once more from the server's copy. Refused a second time, the move is
  `{:error, :precondition_failed}` with nothing moved.

  `calendar_path` must be one of the destination's writable collections,
  else `{:error, :no_destination_calendar}` before anything is sent. A copy
  the destination refuses is `{:error, reason}` with nothing written, and
  the original is not touched; one it did not confirm, and may be storing
  still, is `{:error, {:unconfirmed, reason}}`, with the original not touched
  either. A delete that fails otherwise once the copy is made, or a stale
  copy that cannot be deleted again, is not an error: the answer says
  `source: :left_behind`, the copy stays, and nothing is queued.
  """
  @spec move_series(Base.client(), Base.client(), source(), String.t(), keyword()) ::
          {:ok, moved()} | {:error, term()}
  def move_series(source_client, destination_client, source, calendar_path, opts \\ []) do
    with {:ok, collection} <- writable_collection(destination_client, calendar_path),
         {:ok, source_url} <- UrlBuilder.event_url(source_client, nil, nil, source.href) do
      clients = {source_client, destination_client}
      copy_then_delete(clients, source_url, source, collection, opts, true)
    end
  end

  # The copy is made from the document the cache holds, so the happy path
  # reads nothing first; the delete under that document's ETag is what
  # notices a series changed since. That copy is stale, so it is deleted
  # again and the move made once more from the server's copy, as a split is
  # (`split_and_write/6`). A second refusal is reported rather than chased,
  # with nothing moved. Only a copy that cannot be taken back again stays,
  # beside the original (`:left_behind`).
  defp copy_then_delete(clients, source_url, source, collection, opts, retry?) do
    {source_client, destination_client} = clients

    with {:ok, document, etag} <- series_document(source_client, source_url, source, opts),
         {:ok, copy} <- copy(document),
         {:ok, created} <- create_copy(destination_client, collection, copy, opts) do
      moved = fn outcome ->
        {:ok, %{uid: created.uid, href: created.href, calendar_path: collection, source: outcome}}
      end

      case delete_original(source_client, source_url, etag, opts) do
        :removed ->
          moved.(:removed)

        {:stale, reason} ->
          case {discard_copy(destination_client, created, opts), retry?} do
            {:ok, true} ->
              copy_then_delete(clients, source_url, fresh(source), collection, opts, false)

            {:ok, false} ->
              {:error, reason}

            {:kept, _retry?} ->
              moved.(:left_behind)
          end

        :failed ->
          moved.(:left_behind)
      end
    end
  end

  defp fresh(source), do: %{source | document: nil, etag: nil}

  # The destination's own spelling of the collection, and only one it lists
  # as writable: the path arrives from the caller, and is a URL taken from a
  # payload until it has matched one.
  defp writable_collection(client, calendar_path) do
    case Enum.find(client.writable_calendar_paths, &UriUtils.uri_safe_match?(&1, calendar_path)) do
      nil -> {:error, :no_destination_calendar}
      collection -> {:ok, collection}
    end
  end

  # The breaker passes two-element answers through, so the pair travels
  # through it as one.
  defp series_document(client, url, source, opts) do
    result =
      Breaker.run(client, opts, fn ->
        case starting_copy(client, url, source, opts) do
          {:ok, document, etag} -> {:ok, {document, etag}}
          other -> other
        end
      end)

    case result do
      {:ok, {document, etag}} -> {:ok, document, etag}
      {:ok, :gone} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp copy(document) do
    uid = Series.successor_uid(document)

    case Series.reuid(document, uid) do
      {:ok, copy} -> {:ok, %{tail: copy, tail_uid: uid}}
      :empty -> {:error, :not_found}
    end
  end

  defp create_copy(client, collection, copy, opts) do
    url = UrlBuilder.build_event_url(client.base_url, collection, copy.tail_uid)

    with {:ok, created} <-
           Breaker.run(client, opts, fn -> create_tail(client, url, copy, opts) end),
         do: {:ok, Map.put(created, :url, url)}
  end

  defp delete_original(client, url, etag, opts) do
    delete_opts = Keyword.merge(Scheduling.write_opts(client, opts), if_match: etag)

    result =
      Breaker.run(client, opts, fn ->
        Http.delete_event(url, client.username, client.password, delete_opts)
      end)

    case result do
      {:ok, %Req.Response{}} ->
        :removed

      {:error, reason} ->
        cond do
          SeriesRewrite.stale?(reason) -> {:stale, reason}
          deleted_unanswered?(client, url, reason, opts) -> :removed
          true -> :failed
        end
    end
  end

  defp deleted_unanswered?(client, url, reason, opts),
    do:
      ConditionalWrite.unanswered?(reason) and
        SeriesRewrite.presence(client, url, opts) == :absent

  # The copy of a series whose original could not be deleted because it
  # changed since the copy was made.
  defp discard_copy(client, created, opts) do
    case Breaker.run(client, opts, fn -> discard(client, created.url, opts) end) do
      {:ok, %Req.Response{}} ->
        :ok

      {:error, reason} ->
        Logger.warning("CalDAV series move could not take back a copy made from a stale series",
          copy_url: HttpLogging.loggable_url(created.url, include_path: true),
          reason: LogFormat.reason(reason)
        )

        :kept
    end
  end

  # Deletes a resource these writes created themselves, which nobody else
  # knows of yet, so a delete whose answer is lost is simply sent again.
  defp discard(client, url, opts) do
    Retry.with_backoff(
      fn ->
        ConditionalWrite.within_deadline(
          opts,
          ConditionalWrite.write_timeout(opts),
          fn timeout ->
            delete_opts = [timeout: timeout] ++ Scheduling.write_opts(client)
            Http.delete_event(url, client.username, client.password, delete_opts)
          end
        )
      end,
      [log_context: Client.log_context(client)] ++ Base.retry_opts(opts)
    )
  end

  @doc "See `CalDAV.Events.delete_occurrence/4`."
  @spec delete_occurrence(Base.client(), String.t() | nil, occurrence(), keyword()) ::
          {:ok, %{document: String.t() | nil}} | {:error, term()}
  def delete_occurrence(client, calendar_path, occurrence, opts) do
    exclude = &Series.exclude_occurrence(&1, occurrence.key, occurrence.timezone)
    edit = %{rewrite: exclude, timezone: occurrence.timezone}

    case {rewrite_series(client, calendar_path, occurrence, edit, opts), opts[:missing]} do
      {{:ok, :gone}, :error} -> {:error, :not_found}
      # The whole series is already gone, and the occurrence with it.
      {{:ok, :gone}, _missing} -> {:ok, %{document: nil}}
      {result, _missing} -> result
    end
  end

  @doc "See `CalDAV.Events.update_occurrence/4`."
  @spec update_occurrence(Base.client(), String.t() | nil, occurrence(), keyword()) ::
          {:ok, %{document: String.t()}} | {:error, term()}
  def update_occurrence(client, calendar_path, %{changes: changes} = occurrence, opts) do
    mode = Scheduling.attendee_mode(client)
    override = &Series.put_override(&1, occurrence.key, changes, occurrence.timezone, mode)

    edit = %{rewrite: override, timezone: occurrence.timezone}

    case rewrite_series(client, calendar_path, occurrence, edit, opts) do
      {:ok, :gone} -> {:error, :not_found}
      result -> result
    end
  end

  @doc "See `CalDAV.Events.update_series/4`."
  @spec update_series(Base.client(), String.t() | nil, occurrence(), keyword()) ::
          {:ok, %{document: String.t()}} | {:error, term()}
  def update_series(client, calendar_path, %{changes: changes} = occurrence, opts) do
    mode = Scheduling.attendee_mode(client)
    master = &Series.edit_master(&1, occurrence.key, &2, occurrence.timezone, mode)

    edit = %{
      rewrite: &master.(&1, changes),
      settled: &master.(&1, Map.drop(changes, [:start_time, :end_time])),
      timezone: occurrence.timezone
    }

    case rewrite_series(client, calendar_path, occurrence, edit, opts) do
      {:ok, :gone} -> {:error, :not_found}
      result -> result
    end
  end

  @doc "See `CalDAV.Events.split_series/4`."
  @spec split_series(Base.client(), String.t() | nil, occurrence(), keyword()) ::
          {:ok, %{document: String.t(), tail: tail()}}
          | {:ok, %{document: String.t()}}
          | {:error, term()}
  def split_series(client, calendar_path, %{href: href, changes: changes} = occurrence, opts) do
    opts = ConditionalWrite.with_deadline(opts)
    mode = Scheduling.attendee_mode(client)
    split = &split_document(&1, occurrence, changes, mode)

    result =
      Breaker.run(client, opts, fn ->
        with {:ok, url} <- UrlBuilder.event_url(client, calendar_path, nil, href) do
          split_and_write(client, url, occurrence, split, opts)
        end
      end)

    case result do
      {:ok, :first_occurrence} -> update_series(client, calendar_path, occurrence, opts)
      other -> refusal_to_error(other)
    end
  end

  # A series that ends before the slot has nothing to split off, and its tail
  # would be a series no client shows any occurrence of. The copy the
  # organiser saw did reach the slot, so this one was ended since: by another
  # client, or by an earlier split whose answer was lost.
  defp split_document(document, occurrence, changes, mode) do
    if SeriesTiming.ends_before?(document, occurrence.key, occurrence.timezone),
      do: {:error, :ends_before},
      else: Series.split(document, occurrence.key, changes, occurrence.timezone, mode)
  end

  # Both halves are made from one document. A head the server refuses
  # because the series changed since that document was read has its tail
  # deleted, and the whole split is made again, once, from the server's copy:
  # ending the server's copy beside a tail split from the stale one would
  # bring back what was changed meanwhile from the split on. A second
  # refusal is reported rather than chased.
  defp split_and_write(client, url, occurrence, split, opts, retry? \\ true) do
    with {:ok, document, etag} <- starting_copy(client, url, occurrence, opts) do
      case split.(document) do
        {:ok, halves} ->
          head = %{occurrence | document: document, etag: etag}

          result = create_tail_then_truncate(client, url, head, halves, opts)

          if retry? and stale?(result) do
            fresh = %{occurrence | document: nil, etag: nil}
            split_and_write(client, url, fresh, split, opts, false)
          else
            result
          end

        :first_occurrence ->
          {:ok, :first_occurrence}

        {:error, reason} ->
          {:ok, {:refused, reason}}
      end
    end
  end

  defp stale?({:error, reason}), do: SeriesRewrite.stale?(reason)
  defp stale?(_result), do: false

  # The tail is created first, so the following occurrences are never off
  # the calendar: if the head cannot be ended after it, the tail is deleted
  # again and the series stands as it was. `head` is the occurrence with the
  # document the split was made from and its ETag, which the head's write is
  # conditional on.
  #
  # The tail is deleted only when the server refused to end the series, or
  # was never asked. Once the series has been ended, the tail is the only copy
  # of the following occurrences, so while that is in doubt it stays: at worst
  # they show twice, which the organiser can see and put right.
  defp create_tail_then_truncate(client, url, head, halves, opts) do
    tail_url = tail_url(url, halves.tail_uid)

    truncate = %{
      rewrite: &Series.truncate(&1, head.key, head.timezone),
      timezone: head.timezone,
      same_copy: true
    }

    with {:ok, tail} <- create_tail(client, tail_url, halves, opts) do
      case SeriesRewrite.write(client, url, {head.document, head.etag}, truncate, opts) do
        {:ok, %{document: document}} ->
          {:ok, %{document: document, tail: tail}}

        {:error, {:unconfirmed, reason}} = unconfirmed ->
          Logger.warning("CalDAV series split could not tell whether the series was ended",
            tail_url: HttpLogging.loggable_url(tail_url, include_path: true),
            reason: LogFormat.reason(reason)
          )

          unconfirmed

        failure ->
          leftover(delete_tail(client, tail_url, opts), failure)
      end
    end
  end

  # A tail that could not be deleted shows beside the series, so the failure
  # is not one that left the calendar as it was. A stale series is split
  # again, or reported as changed, whatever is left beside it.
  defp leftover(:kept, {:error, reason} = failure),
    do: if(stale?(failure), do: failure, else: {:error, {:unconfirmed, reason}})

  defp leftover(_gone, failure), do: failure

  defp delete_tail(client, tail_url, opts) do
    case discard(client, tail_url, opts) do
      {:ok, %Req.Response{status: 404}} ->
        :absent

      {:ok, %Req.Response{}} ->
        :deleted

      {:error, reason} ->
        Logger.warning("CalDAV series split left its following occurrences behind",
          tail_url: HttpLogging.loggable_url(tail_url, include_path: true),
          reason: LogFormat.reason(reason)
        )

        :kept
    end
  end

  # The tail goes into the series' own collection, beside it.
  defp tail_url(url, uid), do: String.replace(url, ~r{[^/]*$}, "") <> uid <> ".ics"

  # Created under a `UID` made for it, so whatever is found at its address
  # after a lost answer is the tail itself.
  defp create_tail(client, tail_url, halves, opts) do
    tail = %{uid: halves.tail_uid, href: UrlBuilder.href_path(tail_url), document: halves.tail}

    result =
      ConditionalWrite.within_deadline(
        ConditionalWrite.once(opts),
        ConditionalWrite.write_timeout(opts),
        fn timeout ->
          put_opts =
            [operation: :create, timeout: timeout, report_unsent: true] ++
              Scheduling.write_opts(client)

          Http.put_event(tail_url, client.username, client.password, halves.tail, put_opts)
        end
      )

    case result do
      {:ok, %Req.Response{}} ->
        {:ok, tail}

      {:error, {:unsent, reason}} ->
        {:error, reason}

      {:error, reason} ->
        if ConditionalWrite.unanswered?(reason),
          do: find_tail(client, tail_url, tail, reason, opts),
          else: {:error, reason}
    end
  end

  # A tail that is not there may be stored yet, and would then show beside the
  # series. The original is untouched as long as its tail is not known to be
  # there, so one that cannot be read may be deleted unseen: whatever the
  # delete finds is a second copy of occurrences the original still has.
  defp find_tail(client, tail_url, tail, reason, opts) do
    case SeriesRewrite.presence(client, tail_url, opts) do
      :present ->
        {:ok, tail}

      :absent ->
        {:error, {:unconfirmed, reason}}

      :unreadable ->
        case delete_tail(client, tail_url, opts) do
          :deleted -> {:error, reason}
          _absent_or_kept -> {:error, {:unconfirmed, reason}}
        end
    end
  end

  # The document the split is made from, with the ETag that makes the head's
  # write conditional: the cache's pair, or the server's copy.
  defp starting_copy(_client, _url, %{document: document, etag: etag}, _opts)
       when is_binary(document) and document != "" and is_binary(etag) and etag != "",
       do: {:ok, document, etag}

  defp starting_copy(client, url, _occurrence, opts) do
    case ConditionalWrite.fetch_document(client, url, opts) do
      {:ok, document, etag} -> {:ok, document, etag}
      {:error, reason} when reason in [:not_found, :gone] -> {:ok, :gone}
      {:error, reason} -> {:error, reason}
    end
  end

  # A refusal and a missing resource are answers about this series, not about
  # the host, so they travel back through the breaker as successes and only
  # become errors out here.
  defp rewrite_series(client, calendar_path, %{href: href} = occurrence, edit, opts) do
    opts = ConditionalWrite.with_deadline(opts)

    result =
      Breaker.run(client, opts, fn ->
        with {:ok, url} <- UrlBuilder.event_url(client, calendar_path, nil, href) do
          SeriesRewrite.run(client, url, Map.take(occurrence, [:document, :etag]), edit, opts)
        end
      end)

    case result do
      {:ok, {:refused, reason}} -> {:error, reason}
      other -> other
    end
  end

  defp refusal_to_error({:ok, {:refused, reason}}), do: {:error, reason}
  defp refusal_to_error({:ok, :gone}), do: {:error, :not_found}
  defp refusal_to_error(other), do: other
end
