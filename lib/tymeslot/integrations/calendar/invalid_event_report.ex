defmodule Tymeslot.Integrations.Calendar.InvalidEventReport do
  @moduledoc """
  Gathers the calendar events a sync run had to skip as malformed, those it
  kept only by filling in a default (an iCalendar DURATION it could not read or
  an end before the start, replaced by the default length), and the series it
  shows only on some of their dates (a repeat rule Tymeslot does not follow),
  and raises one `:invalid_calendar_event` operator alert per integration for
  the run. Nothing about it is urgent for the operator, so the alert is one for
  the daily digest. Where the host has to hear of it too,
  `Tymeslot.Integrations.Calendar.UnreadEvents` records it here and there.

  Alerting once per bad event from inside the normalise loop would make a feed
  carrying N malformed events issue N synchronous alert inserts (each with its
  own uniqueness query) in the middle of a sync, only for all but the first to
  be deduplicated away. The normalisers therefore `record/4` each skip, and the
  sync entry point wraps its run in `collect/1`, which sends the batch once the
  run ends. An event kept with a default is recorded with `record_default/4` and
  counted apart from the skips: it reached the calendar, but not as its source
  wrote it, which is the same signal to the operator that the feed needs a look.
  So is a series recorded with `record_partial/4`.

  ## Why the process dictionary

  `normalise_events/2` is a `Provider` callback returning
  `{:ok, [CalendarEvent.t()]}`, consumed by every sync worker, the delta and
  webhook paths, diagnostics and the single-event fetches after a move.
  Widening that contract to carry the skips out would touch all of them to
  deliver data only the sync workers act on. Recording into the calling
  process keeps the contract, and every normaliser runs in the process of the
  worker that called it (the CalDAV fetch tasks only fetch; normalising happens
  back in the caller). A subscribed feed is refreshed in a task of its own, for
  its memory limit, and collects there (`Ics.SyncCycle.run/2`).

  A `record/4` outside `collect/1` is a no-op: the normaliser's own warning
  log still carries the skip. That is deliberate for the non-sync callers
  (diagnostics, which reports to the user directly, and the single-event
  fetches, whose event the next sync reads again).

  ## What the alert carries

  `count` is every skip of the run, `defaulted` every event kept with a
  default and `partial` every series shown only in part; `sample_events` names
  the first five of any as `id (reason)`,
  rendered to one string so the PII sweep of free-form strings covers it.
  The summary names the counts, leaving out a zero. The alert's `reason` is
  the most common reason in the run, ties broken by the alphabetically first so the dedup key stays stable
  across runs; `reasons` lists all distinct reasons. The dedup key is
  provider, integration and that most common reason, so a feed that keeps
  producing the same bad events makes one entry of the digest, while a new
  failure mode on the same integration makes another.
  """

  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.AdminAlerts.ReasonNormaliser

  @key {__MODULE__, :batches}
  @max_samples 5

  @doc """
  Runs `fun`, collecting every `record/4` it makes, then raises one alert per
  provider and integration with skips. Returns `fun`'s result.

  Nested calls join the outermost collection, so a run is reported once
  however its entry points are layered. The batch is still reported if `fun`
  raises, since the events it skipped before raising were skipped all the
  same.
  """
  @spec collect((-> result)) :: result when result: term()
  def collect(fun) when is_function(fun, 0) do
    if Process.get(@key) do
      fun.()
    else
      Process.put(@key, %{})

      try do
        fun.()
      after
        @key |> Process.delete() |> Enum.each(&report/1)
      end
    end
  end

  @doc """
  Records one skipped event against the open collection, if there is one.

  `context` is the normalisation context and must carry
  `:calendar_integration_id`. `event_id` is whatever identifier the provider
  has (a Graph id, a UID); `nil` is recorded as `"unknown"`.
  """
  @spec record(atom(), %{calendar_integration_id: term()}, term(), term()) :: :ok
  def record(provider, context, event_id, reason),
    do: put(:count, provider, context, event_id, reason)

  @doc """
  Records one event kept only by filling in a default, against the open
  collection, if there is one. Takes what `record/4` takes; counted apart
  from the skips.
  """
  @spec record_default(atom(), %{calendar_integration_id: term()}, term(), term()) :: :ok
  def record_default(provider, context, event_id, reason),
    do: put(:defaulted, provider, context, event_id, reason)

  @doc """
  Records one series shown only on some of its dates, against the open
  collection, if there is one. Takes what `record/4` takes; counted apart from
  the skips.
  """
  @spec record_partial(atom(), %{calendar_integration_id: term()}, term(), term()) :: :ok
  def record_partial(provider, context, event_id, reason),
    do: put(:partial, provider, context, event_id, reason)

  defp put(kind, provider, %{calendar_integration_id: integration_id}, event_id, reason) do
    case Process.get(@key) do
      nil ->
        :ok

      batches ->
        entry = {to_string(event_id || "unknown"), reason_message(reason)}

        batches =
          Map.update(
            batches,
            {provider, integration_id},
            add(%{count: 0, defaulted: 0, partial: 0, samples: [], reasons: %{}}, kind, entry),
            &add(&1, kind, entry)
          )

        Process.put(@key, batches)
        :ok
    end
  end

  defp add(batch, kind, {_id, reason} = entry) do
    full? = length(batch.samples) == @max_samples

    %{
      batch
      | kind => Map.fetch!(batch, kind) + 1,
        samples: if(full?, do: batch.samples, else: [entry | batch.samples]),
        reasons: Map.update(batch.reasons, reason, 1, &(&1 + 1))
    }
  end

  defp report({{provider, integration_id}, batch}) do
    AdminAlerts.report(:invalid_calendar_event,
      summary: summary(provider, batch),
      reason: most_common_reason(batch.reasons),
      context: %{
        provider: provider,
        calendar_integration_id: integration_id,
        count: batch.count,
        defaulted: batch.defaulted,
        partial: batch.partial,
        reasons: batch.reasons |> Map.keys() |> Enum.sort() |> Enum.join("; "),
        sample_events:
          batch.samples
          |> Enum.reverse()
          |> Enum.map_join("; ", fn {id, reason} -> "#{id} (#{reason})" end)
      }
    )
  end

  # What is counted of each kind is named in full once, by the first.
  defp summary(provider, batch) do
    [
      {batch.count, "invalid #{provider} calendar event(s) ", "skipped"},
      {batch.defaulted, "#{provider} calendar event(s) ", "kept with a default duration"},
      {batch.partial, "#{provider} calendar event(s) ", "shown on only some of their dates"}
    ]
    |> Enum.reject(fn {count, _events, _outcome} -> count == 0 end)
    |> Enum.with_index(fn
      {count, events, outcome}, 0 -> "#{count} #{events}#{outcome}"
      {count, _events, outcome}, _later -> "#{count} #{outcome}"
    end)
    |> Enum.join(", ")
  end

  defp most_common_reason(reasons) do
    {reason, _count} = Enum.min_by(reasons, fn {reason, count} -> {-count, reason} end)
    reason
  end

  defp reason_message(reason) do
    case ReasonNormaliser.normalise(reason) do
      nil -> "unknown"
      %{message: message} -> message
    end
  end
end
