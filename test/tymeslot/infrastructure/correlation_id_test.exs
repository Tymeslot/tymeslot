defmodule Tymeslot.Infrastructure.CorrelationIdTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure

  alias Plug.RequestId
  alias Tymeslot.Infrastructure.CorrelationId

  @uuid_v4 ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i

  describe "generate/0" do
    test "returns a UUID v4 format string" do
      id = CorrelationId.generate()

      assert id =~ @uuid_v4
    end

    test "generates unique IDs" do
      ids = for _i <- 1..100, do: CorrelationId.generate()

      assert length(Enum.uniq(ids)) == 100
    end
  end

  describe "valid?/1" do
    test "accepts 8 to 128 characters of letters, digits, underscores and hyphens" do
      assert CorrelationId.valid?("abcd-1_Z")
      assert CorrelationId.valid?(String.duplicate("a", 128))
      assert CorrelationId.valid?(CorrelationId.generate())
      assert CorrelationId.valid?(RequestId.generate())
    end

    test "rejects ids that are too short, too long, or carry other characters" do
      refute CorrelationId.valid?("abc-123")
      refute CorrelationId.valid?(String.duplicate("a", 129))
      refute CorrelationId.valid?("abcdefgh\n")
      refute CorrelationId.valid?("abcd efgh")
      refute CorrelationId.valid?("abcd<efgh>")
      refute CorrelationId.valid?(nil)
    end
  end

  describe "process dictionary" do
    test "put_in_process/1 and get_from_process/0 round-trip" do
      id = CorrelationId.generate()

      CorrelationId.put_in_process(id)

      assert CorrelationId.get_from_process() == id
    end

    test "get_from_process/0 returns nil when unset" do
      result = Task.await(Task.async(fn -> CorrelationId.get_from_process() end))

      assert result == nil
    end

    test "clear_process/0 removes the id" do
      CorrelationId.put_in_process(CorrelationId.generate())

      assert CorrelationId.clear_process() == :ok
      assert CorrelationId.get_from_process() == nil
    end
  end
end
