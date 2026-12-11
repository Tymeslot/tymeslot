defmodule Tymeslot.Integrations.Shared.RetryAfterMessageTest do
  use ExUnit.Case, async: true

  @moduletag :integrations
  @moduletag :unit

  alias Tymeslot.Integrations.Shared.RetryAfterMessage

  test "parse/1 reads back what encode/1 writes" do
    assert RetryAfterMessage.encode(45) == "retry_after:45"
    assert 45 |> RetryAfterMessage.encode() |> RetryAfterMessage.parse() == 45
  end

  test "parse/1 finds the marker inside a longer message, in its tolerated spellings" do
    assert RetryAfterMessage.parse("rate limited, retry_after:90") == 90
    assert RetryAfterMessage.parse("Retry after: 30") == 30
    assert RetryAfterMessage.parse("retry after   12 seconds") == 12
  end

  test "parse/1 answers nil for a message without a usable wait" do
    assert RetryAfterMessage.parse("Too many requests") == nil
    assert RetryAfterMessage.parse("retry_after:0") == nil
    assert RetryAfterMessage.parse(nil) == nil
    assert RetryAfterMessage.parse({:rate_limited, 30}) == nil
  end
end
