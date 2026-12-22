defmodule Tymeslot.Integrations.Calendar.Ics.FeedValidators do
  @moduledoc """
  What each subscription's feed looked like when it was last read in full
  (`t:Tymeslot.Integrations.Calendar.Ics.Feed.validator/0`), so a sync of an
  unchanged feed parses and writes nothing.

  An entry lasts a day, however often the feed is found unchanged, which makes
  the sync read the feed in full once a day. It has to: the sync window moves
  on, so an unchanged feed still gains events that enter it and occurrences of
  its recurring ones.

  Held in memory on each node, so a restart costs one full read per feed. The
  URL is part of the key, as a digest since it is a credential, so a
  subscription pointed at another feed starts afresh.
  """
  use Tymeslot.Infrastructure.CacheStore,
    table_name: :ics_feed_validators,
    default_ttl: :timer.hours(24),
    cleanup_interval: :timer.hours(1)

  alias Tymeslot.Integrations.Calendar.Ics.Feed

  @doc "The validator of the feed at `url` when it was last read in full, or nil."
  @spec last_read(pos_integer(), String.t()) :: Feed.validator() | nil
  def last_read(integration_id, url) do
    case CacheStore.lookup(@table_name, key(integration_id, url)) do
      {:ok, validator} -> validator
      :miss -> nil
    end
  end

  @doc "Records `validator` once the events read with it are cached."
  @spec record(pos_integer(), String.t(), Feed.validator()) :: :ok
  def record(integration_id, url, validator) do
    put(key(integration_id, url), validator)
    :ok
  end

  defp key(integration_id, url), do: {integration_id, :crypto.hash(:sha256, url)}
end
