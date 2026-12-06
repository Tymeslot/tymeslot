defmodule Tymeslot.DataCaseAsyncStatefulResetTest do
  # The guard under test, from the async side. Both modules here prime an
  # availability-cache entry in `setup_all` and then assert, from a test body,
  # whether the per-test setup that ran in between wiped it.
  use Tymeslot.DataCase, async: true

  @moduletag :dev_support

  alias Tymeslot.Infrastructure.AvailabilityCache

  setup_all do
    {:ok, cache_key: prime_cache("async")}
  end

  test "an async module's setup leaves the shared availability cache alone", %{
    cache_key: cache_key
  } do
    assert cached(cache_key) == :primed,
           "the per-test setup cleared a cache entry primed before it, which is a " <>
             "table-wide delete racing every other async test in the VM"
  end

  defp prime_cache(label) do
    cache_key = {:data_case_reset_test, label, System.unique_integer([:positive])}
    AvailabilityCache.get_or_compute(cache_key, fn -> :primed end)
    cache_key
  end

  defp cached(cache_key), do: AvailabilityCache.get_or_compute(cache_key, fn -> :recomputed end)
end

defmodule Tymeslot.DataCaseSyncStatefulResetTest do
  # The other half: sync modules must still get the reset. They run only once
  # every async module has finished, and one at a time, so clearing global
  # state from here races nothing.
  use Tymeslot.DataCase, async: false

  @moduletag :dev_support
  @moduletag sync: :global_state

  alias Tymeslot.Infrastructure.AvailabilityCache

  setup_all do
    cache_key = {:data_case_reset_test, "sync", System.unique_integer([:positive])}
    AvailabilityCache.get_or_compute(cache_key, fn -> :primed end)
    {:ok, cache_key: cache_key}
  end

  test "a sync module's setup still clears the shared availability cache", %{
    cache_key: cache_key
  } do
    assert AvailabilityCache.get_or_compute(cache_key, fn -> :recomputed end) == :recomputed
  end
end
