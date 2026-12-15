defmodule Tymeslot.Auth.DisposableFreshnessTest do
  @moduledoc """
  Guards the shipped throwaway domains against falling far behind upstream.

  The upstream list changes daily, so some drift is normal between releases;
  it gains about 4% a month. Excluded from default runs because it needs the
  network; the nightly `Excluded suites` workflow is what makes it bite.
  """

  use ExUnit.Case, async: true

  alias Mix.Tasks.Tymeslot.SyncDisposableDomains
  alias Tymeslot.Auth.DisposableEmail
  alias Tymeslot.Test.SuiteConfig

  @moduletag :auth
  @moduletag :disposable_freshness
  @moduletag skip: SuiteConfig.unless_included(:disposable_freshness)

  @max_missing_percent 10

  test "the shipped list holds nearly every domain upstream lists" do
    upstream = MapSet.new(SyncDisposableDomains.fetch!())
    missing = MapSet.difference(upstream, DisposableEmail.domains())
    percent = 100 * MapSet.size(missing) / MapSet.size(upstream)

    assert percent <= @max_missing_percent,
           "priv/disposable_email/domains.txt misses #{MapSet.size(missing)} of the " <>
             "#{MapSet.size(upstream)} domains upstream lists (#{round(percent)}%). " <>
             "Run: mix tymeslot.sync_disposable_domains"
  end
end
