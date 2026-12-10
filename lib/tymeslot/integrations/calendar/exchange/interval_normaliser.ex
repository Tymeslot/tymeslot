defmodule Tymeslot.Integrations.Calendar.Exchange.IntervalNormaliser do
  @moduledoc """
  Turns the busy intervals of a `GetUserAvailability` response into
  `CalendarEvent` structs the cache can hold.

  These are the rows availability is calculated from, and they are the only
  Exchange rows that block time. They exist because the item path cannot see a
  recurring series' later occurrences; see `Exchange.Provider` for the whole
  argument.

  ## Everything here is synthesised

  `GetUserAvailability` answers a start, an end and a busy type, and nothing
  else: no item id, no subject, no change key. So there is no summary, no
  location and no `provider_event_id` to carry, and the uid has to be invented.

  ## The uid, and why it is namespaced

  It is derived from the integration and the interval's own bounds, so it is
  stable across syncs — a uid that changed every cycle would churn the whole
  table — and independent of the interval's position in the response, which a
  new earlier meeting would shift.

  The prefix is load-bearing rather than decorative.
  `Meetings.ExternalCalendarChanges.find_linked_meeting/3` resolves a vanished
  provider event to a Tymeslot meeting **by uid** (the meeting's
  `calendar_uid`) when no provider event id is carried, and cancels the
  meeting it finds, emailing both parties. A synthesised uid that collided
  with a real meeting's would therefore cancel a confirmed booking during
  routine housekeeping. The `tymeslot:exchange-busy:` prefix cannot be
  produced by anything that shares this integration's uid namespace: a
  meeting's `calendar_uid` is a UUID, an EWS `t:UID` is hex, and an EWS item id
  is base64 — none of the three admits a colon. The structural half of the
  same defence is that nothing writing these rows runs the reconciliation at
  all; see `Calendar.Sync.full_refresh_for_role/4`.

  ## Whose mailbox an interval is from

  The login's own intervals are filed under the `"mailbox"` placeholder. An
  interval read from another person's mailbox (`Exchange.DelegatedAvailability`)
  carries the id of that mailbox's calendar entry, and is filed under it, so
  `AvailabilityView` can keep it apart from the login's own: each blocks only
  while its own calendar is set to. That id is also part of its uid, hashed to
  keep the uid short, so the same busy hour in two mailboxes is two rows. The
  own uids are as they always were.

  ## How many events an interval stands for

  Two events at the same time are answered as two equal intervals, which share
  a uid and so a cached row. The row's `provider_metadata["count"]` says how
  many there were, which is what lets `Exchange.IntervalItemQueries` tell a
  time only one event takes up from one another event shares.

  ## Blocking is not implied by the role

  `CalendarEvent.blocking?/1` dispatches on `transparency` and `status` and
  never consults the `role` column, so a busy interval stored without
  `transparency: :opaque` would occupy a `busy_only` row and block nothing —
  the exact silent failure the split exists to prevent. Both are therefore set
  explicitly here rather than left to the struct's defaults.
  """

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.Exchange.DelegatedAvailability
  alias Tymeslot.Integrations.Calendar.Exchange.FreeBusy

  @type context :: %{
          calendar_integration_id: integer(),
          synced_at: DateTime.t()
        }

  @uid_prefix "tymeslot:exchange-busy:"

  # `GetUserAvailability` answers for a mailbox rather than a folder, so these
  # rows belong to no calendar the owner selected. The placeholder says so;
  # `CalendarEvent` requires the field.
  @calendar_id "mailbox"

  @doc """
  The namespace every synthesised busy-interval uid carries.

  Public so a test can assert the namespace holds without restating the
  literal, and so a reader looking for "which rows are these?" finds one
  answer.
  """
  @spec uid_prefix() :: String.t()
  def uid_prefix, do: @uid_prefix

  @doc """
  The `provider_calendar_id` the login's own intervals are filed under.
  """
  @spec mailbox_calendar_id() :: String.t()
  def mailbox_calendar_id, do: @calendar_id

  @doc """
  Normalises busy intervals into `CalendarEvent` structs.

  Mirrors `Exchange.EventNormaliser.normalise_events/2`'s shape, and answers
  `{:ok, events}` for the same reason: the caller threads it through a `with`.
  Unlike that function it cannot drop anything — `Exchange.FreeBusy` has
  already refused every interval it could not read, and dropping busy time
  silently is the failure this whole path is built to avoid.
  """
  @spec normalise_intervals(
          [FreeBusy.interval() | DelegatedAvailability.interval()],
          context()
        ) :: {:ok, [CalendarEvent.t()]}
  def normalise_intervals(intervals, context) when is_list(intervals) do
    uids = Enum.map(intervals, &uid(context.calendar_integration_id, &1))
    counts = Enum.frequencies(uids)

    {:ok, Enum.zip_with(intervals, uids, &to_event(&1, &2, Map.fetch!(counts, &2), context))}
  end

  defp to_event(
         %{start_at: start_at, end_at: end_at, busy_type: busy_type} = interval,
         uid,
         count,
         context
       ) do
    CalendarEvent.new!(%{
      uid: uid,
      calendar_integration_id: context.calendar_integration_id,
      provider: :exchange,
      provider_calendar_id: Map.get(interval, :calendar_id, @calendar_id),
      # Left nil deliberately: there is no provider event to point at, and a
      # placeholder would let a deletion signal resolve by it.
      provider_event_id: nil,
      synced_at: context.synced_at,
      all_day: false,
      start_at: start_at,
      end_at: end_at,
      transparency: :opaque,
      status: :confirmed,
      provider_metadata: %{"busy_type" => Atom.to_string(busy_type), "count" => count}
    })
  end

  # The busy type is part of the key rather than only of the metadata: two
  # intervals sharing bounds but differing in type would otherwise collapse
  # into one row through the upsert's conflict key, and the surviving row's
  # type would depend on ordering.
  defp uid(integration_id, %{start_at: start_at, end_at: end_at, busy_type: busy_type} = interval) do
    @uid_prefix <>
      Enum.join(
        [integration_id] ++
          mailbox_key(interval) ++
          [DateTime.to_unix(start_at), DateTime.to_unix(end_at), busy_type],
        ":"
      )
  end

  # An EWS folder id runs to well over a hundred characters, so the uid takes
  # a digest of it. Hex admits no colon, which keeps the namespace argument
  # above intact.
  defp mailbox_key(%{calendar_id: calendar_id}),
    do: [:sha256 |> :crypto.hash(calendar_id) |> binary_part(0, 8) |> Base.encode16(case: :lower)]

  defp mailbox_key(_own_interval), do: []
end
