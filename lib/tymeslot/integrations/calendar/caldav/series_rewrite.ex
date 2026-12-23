defmodule Tymeslot.Integrations.Calendar.CalDAV.SeriesRewrite do
  @moduledoc """
  One rewrite of the resource a recurring event is stored in: read, edit,
  PUT back under `If-Match`, and find out what became of a write whose
  answer was lost.

  A proxy that gives up on a slow server (504), a connection closed early or
  a timeout says nothing about whether the server stored the write. Sending
  it again does not settle it either: a write that was stored has changed the
  ETag, so its repeat is answered 412, which reads like somebody else's
  change. So a rewrite is never repeated blindly. The resource is read back
  and compared with what was sent (`CalDAV.SeriesTiming`):

    * it holds what was sent: the write arrived, and is done;
    * it holds what was there before, or the edit can be made twice without
      harm: the edit is made once more, on the copy just read;
    * it cannot be read, or cannot be told: `{:error, {:unconfirmed,
      reason}}`, for the caller to treat as a write that may have happened.

  A resource that reads as before does not show that the write failed: the
  server behind the proxy may store it a moment later, under an ETag that is
  still the one it was sent with. So once an answer has been lost, an edit
  that is not found on the resource is `:unconfirmed` too, whatever its
  repeat was answered with. Any other error means that the server refused the
  edit, or was never asked, or that somebody else changed the resource first,
  so it does not hold the edit and will not.

  A server that let the write time out is not sent it again even when the
  resource reads as before: it may still be working on it, and interrupting
  it a second time is what leaves a server holding a stale lock.
  """

  alias Tymeslot.Infrastructure.Retry

  alias Tymeslot.Integrations.Calendar.CalDAV.{
    Base,
    Client,
    ConditionalWrite,
    EventProcessor,
    Http,
    Scheduling,
    SeriesTiming
  }

  alias Tymeslot.Integrations.Calendar.ICalBuilder.LineFolder

  # The answers to a conditional write that mean the resource changed since
  # the document it was made from was read.
  @stale [:precondition_failed, :conditional_not_supported]

  @typedoc "Turns the stored document into the one to PUT back, into nothing, or refuses."
  @type rewrite :: (String.t() -> {:ok, String.t()} | :empty | {:error, term()})

  @typedoc """
  An edit of the resource:

    * `:rewrite` - `:empty` deletes the resource, an error writes nothing;
    * `:timezone` - the zone the series is read in where its document cannot
      say;
    * `:settled` - what is left of the edit once the series has moved, for an
      edit that moves it;
    * `:same_copy` - the edit belongs to the copy it was first made on, so it
      is never carried over to one somebody else has changed since.
  """
  @type edit :: %{
          required(:rewrite) => rewrite(),
          required(:timezone) => String.t() | nil,
          optional(:settled) => rewrite(),
          optional(:same_copy) => true
        }

  @typedoc """
  The document now stored (`nil` once the resource was deleted), `:gone` for
  a resource that was not there, or the edit's own refusal. A missing
  resource and a refusal are answers about this series, not about the host,
  so they are successes to the breaker around the write.
  """
  @type result ::
          {:ok, %{document: String.t() | nil}}
          | {:ok, :gone}
          | {:ok, {:refused, term()}}
          | {:error, term()}

  @doc "Whether `reason` answers a conditional write to a resource that has changed."
  @spec stale?(term()) :: boolean()
  def stale?(reason), do: reason in @stale

  @doc """
  Makes `edit` on the resource at `url`: on the cached `document` when its
  `etag` is known too, else on the server's copy, and once more on the
  server's copy when the cached one turns out stale. A second refusal is
  reported rather than chased.

  An edit that moves the series is measured from where the cached document
  has it. On a server's copy that already is where the edit takes it, an
  earlier attempt having arrived without an answer, only the rest of the edit
  is made; on one that is somewhere else again it is refused with
  `{:error, :precondition_failed}`.
  """
  @spec run(
          Base.client(),
          String.t(),
          %{document: String.t() | nil, etag: String.t() | nil},
          edit(),
          keyword()
        ) :: result()
  def run(client, url, %{document: document, etag: etag}, edit, opts)
      when is_binary(document) and document != "" and is_binary(etag) and etag != "" do
    case write(client, url, {document, etag}, edit, opts) do
      {:error, reason} when reason in @stale -> on_server_copy(client, url, document, edit, opts)
      result -> result
    end
  end

  # Without a cached ETag the cached document carries no precondition, so the
  # server's copy, which comes with one, is read instead.
  def run(client, url, %{document: document}, edit, opts),
    do: on_server_copy(client, url, document, edit, opts)

  defp on_server_copy(client, url, cached, edit, opts) do
    case ConditionalWrite.fetch_document(client, url, opts) do
      {:ok, current, etag} ->
        with {:ok, edit} <- edit_for(current, cached, edit),
             do: write(client, url, {current, etag}, edit, opts)

      {:error, reason} when reason in [:not_found, :gone] ->
        {:ok, :gone}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp edit_for(current, cached, %{settled: settled, timezone: timezone} = edit)
       when is_binary(cached) and cached != "" do
    with {:ok, sent} <- edit.rewrite.(cached),
         true <- SeriesTiming.moved?(cached, sent, timezone) do
      case SeriesTiming.compare(cached, sent, current, timezone) do
        :applied -> {:ok, %{edit | rewrite: settled}}
        :unchanged -> {:ok, edit}
        _elsewhere -> {:error, :precondition_failed}
      end
    else
      _not_moved -> {:ok, edit}
    end
  end

  defp edit_for(_current, _cached, edit), do: {:ok, edit}

  @doc """
  Makes `edit` on `document`, written under the `etag` it was read with.
  Unlike `run/5` it does not go on to the server's copy when that has
  changed, but answers `{:error, reason}` with a `stale?/1` reason.
  """
  @spec write(Base.client(), String.t(), {String.t(), String.t() | nil}, edit(), keyword()) ::
          result()
  def write(client, url, {document, etag}, edit, opts),
    do: attempt({client, url, opts}, document, etag, edit, _repeat? = false)

  defp attempt({client, url, opts} = target, document, etag, edit, repeat?) do
    tried = %{document: document, etag: etag, sent: nil, edit: edit, repeat?: repeat?}

    case edit.rewrite.(document) do
      {:ok, sent} ->
        client
        |> ConditionalWrite.put(url, sent, etag, :fail, ConditionalWrite.once(opts))
        |> settle(target, %{tried | sent: sent})

      :empty ->
        client |> delete(url, opts) |> settle(target, tried)

      {:error, reason} ->
        {:ok, {:refused, reason}}
    end
  end

  defp delete(client, url, opts) do
    result =
      ConditionalWrite.within_deadline(
        ConditionalWrite.once(opts),
        ConditionalWrite.write_timeout(opts),
        fn timeout ->
          delete_opts = [timeout: timeout, report_unsent: true] ++ Scheduling.write_opts(client)
          Http.delete_event(url, client.username, client.password, delete_opts)
        end
      )

    case result do
      {:ok, %Req.Response{status: 404}} -> :absent
      {:ok, %Req.Response{}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp settle(:ok, _target, tried), do: {:ok, %{document: tried.sent}}

  # Absent on the repeat, the resource was deleted by the first attempt.
  defp settle(:absent, _target, %{repeat?: true}), do: {:ok, %{document: nil}}
  defp settle(:absent, _target, _tried), do: {:ok, :gone}

  # Whatever became of the repeat, the first attempt may have arrived since.
  defp settle({:error, reason}, target, %{repeat?: true} = tried),
    do: read_back(target, tried, answered(reason))

  defp settle({:error, reason}, target, tried) do
    if ConditionalWrite.unanswered?(reason),
      do: read_back(target, tried, reason),
      else: {:error, answered(reason)}
  end

  defp answered({:unsent, reason}), do: reason
  defp answered(reason), do: reason

  defp read_back({client, url, opts} = target, tried, reason) do
    case fetch(client, url, opts) do
      {:ok, current, etag} ->
        decide(verdict(tried, current, etag), target, {current, etag}, tried, reason)

      {:error, absent} when absent in [:not_found, :gone] and is_nil(tried.sent) ->
        {:ok, %{document: nil}}

      {:error, _unreadable_or_gone} ->
        unconfirmed(reason)
    end
  end

  # What the server holds after the write: `:applied`; `:untouched` when it
  # is the very copy the edit was made on; `:overtaken` when an edit bound to
  # that copy (`:same_copy`) finds it changed since; `:unchanged` when the
  # series' timing reads as before; `:repeatable` when it cannot be told, but
  # the edit does no harm made twice; else `:unclear`.
  defp verdict(%{sent: nil}, _current, _etag), do: :unchanged

  defp verdict(%{document: document, sent: sent, edit: edit} = tried, current, etag) do
    case SeriesTiming.compare(document, sent, current, edit.timezone) do
      :applied ->
        :applied

      compared ->
        cond do
          same_etag?(tried.etag, etag) ->
            :untouched

          edit[:same_copy] ->
            if overtaken?(compared, tried, current, etag), do: :overtaken, else: :unclear

          compared == :unchanged ->
            :unchanged

          SeriesTiming.moved?(document, sent, edit.timezone) ->
            :unclear

          true ->
            :repeatable
        end
    end
  end

  # Whether somebody else changed the copy, so that a write still under way is
  # refused when the server gets to it. That takes two ETags that differ, and
  # not only in how they are written: a proxy that compresses an answer marks
  # the ETag of a document nobody has touched.
  defp overtaken?(:unchanged, %{etag: before, document: document}, current, etag),
    do:
      known_etag?(before) and known_etag?(etag) and
        LineFolder.unfold_lines(document) != LineFolder.unfold_lines(current)

  defp overtaken?(_compared, _tried, _current, _etag), do: false

  defp same_etag?(one, other),
    do: known_etag?(one) and EventProcessor.clean_etag(one) == EventProcessor.clean_etag(other)

  defp known_etag?(etag), do: EventProcessor.clean_etag(etag) not in [nil, ""]

  defp decide(:applied, _target, {current, _etag}, _tried, _reason),
    do: {:ok, %{document: current}}

  defp decide(:unclear, _target, _copy, _tried, reason), do: unconfirmed(reason)

  # What was sent cannot arrive any more.
  defp decide(:overtaken, _target, _copy, _tried, _reason), do: {:error, :precondition_failed}

  defp decide(_verdict, _target, _copy, _tried, :server_unresponsive),
    do: unconfirmed(:server_unresponsive)

  # The first attempt went unanswered, and the server may store it yet
  # whatever the repeat was answered with.
  defp decide(_verdict, _target, _copy, %{repeat?: true}, reason), do: unconfirmed(reason)

  defp decide(_verdict, target, {current, etag}, tried, reason) do
    case attempt(target, current, etag, tried.edit, true) do
      {:ok, {:refused, _reason}} -> unconfirmed(reason)
      result -> result
    end
  end

  defp unconfirmed(reason), do: {:error, {:unconfirmed, reason}}

  @doc """
  Whether the resource at `url` is there, asked after a write whose answer
  was lost: `:present`, `:absent`, or `:unreadable`.
  """
  @spec presence(Base.client(), String.t(), keyword()) :: :present | :absent | :unreadable
  def presence(client, url, opts) do
    case fetch(client, url, opts) do
      {:ok, _document, _etag} -> :present
      {:error, absent} when absent in [:not_found, :gone] -> :absent
      {:error, _reason} -> :unreadable
    end
  end

  # A read is repeated as any other is, since the server has just failed to
  # answer and everything hangs on this answer.
  defp fetch(client, url, opts) do
    result =
      Retry.with_backoff(
        fn ->
          with {:ok, document, etag} <- ConditionalWrite.fetch_document(client, url, opts),
               do: {:ok, {document, etag}}
        end,
        [log_context: Client.log_context(client)] ++ Base.retry_opts(opts)
      )

    with {:ok, {document, etag}} <- result, do: {:ok, document, etag}
  end
end
