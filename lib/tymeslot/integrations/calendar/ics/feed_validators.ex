defmodule Tymeslot.Integrations.Calendar.Ics.FeedValidators do
  @moduledoc """
  What each subscription's feed looked like when it was last read in full
  (`t:Tymeslot.Integrations.Calendar.Ics.Feed.validator/0`), so a sync of an
  unchanged feed parses and writes nothing.

  An entry lasts a day, however often the feed is found unchanged, which makes
  the sync read the feed in full once a day. It has to: the range its recurring
  events are expanded over moves on, so an unchanged feed still gains
  occurrences of them.

  Held in memory on each node, so a restart costs one full read per feed. The
  URL is part of the key, as a digest since it is a credential, so a
  subscription pointed at another feed starts afresh. So is the owner's
  timezone, which decides when the events that name no zone take place: one who
  changes theirs has an unchanged feed read again.
  """
  use Tymeslot.Infrastructure.CacheStore,
    table_name: :ics_feed_validators,
    default_ttl: :timer.hours(24),
    cleanup_interval: :timer.hours(1)

  alias Tymeslot.Integrations.Calendar.Ics.Feed

  @typedoc "A feed's URL, and the timezone of the owner it is read for."
  @type source :: {String.t(), String.t()}

  @doc "The validator of the feed at `source` when it was last read in full, or nil."
  @spec last_read(pos_integer(), source()) :: Feed.validator() | nil
  def last_read(integration_id, source) do
    case CacheStore.lookup(@table_name, key(integration_id, source)) do
      {:ok, validator} -> validator
      :miss -> nil
    end
  end

  @doc "Records `validator` once the events read with it are cached."
  @spec record(pos_integer(), source(), Feed.validator()) :: :ok
  def record(integration_id, source, validator) do
    put(key(integration_id, source), validator)
    :ok
  end

  defp key(integration_id, {url, timezone}),
    do: {integration_id, :crypto.hash(:sha256, [timezone, 0, url])}
end
