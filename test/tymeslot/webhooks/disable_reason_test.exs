defmodule Tymeslot.Webhooks.DisableReasonTest do
  use ExUnit.Case, async: true

  @moduletag :webhooks
  @moduletag :automation

  alias Tymeslot.Webhooks.DisableReason

  test "failure_limit/1 builds the English text stored on the webhook" do
    assert DisableReason.failure_limit("HTTP 503") == "Too many consecutive failures: HTTP 503"
  end

  test "kind/1 reads the failure-limit text by its prefix, whatever error is appended" do
    assert DisableReason.kind("Too many consecutive failures: HTTP 503") == :failure_limit
    assert DisableReason.kind(DisableReason.failure_limit("timeout")) == :failure_limit
  end

  test "kind/1 reads anything else as unknown" do
    assert DisableReason.kind("Too many failures") == :unknown
    assert DisableReason.kind(nil) == :unknown
  end
end
