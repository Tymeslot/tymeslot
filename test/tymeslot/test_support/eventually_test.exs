defmodule Tymeslot.TestHelpers.EventuallyTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support
  @moduletag :unit

  import Tymeslot.TestHelpers.Eventually

  describe "eventually/2 giving up" do
    test "reports the last attempt's own failure" do
      error =
        assert_raise ExUnit.AssertionError, fn ->
          eventually(fn -> raise ArgumentError, "not there yet" end, timeout: 0, interval: 0)
        end

      assert error.message =~ "Last failure:\n** (ArgumentError) not there yet"
    end

    test "keeps the last attempt's failure beside a custom message" do
      error =
        assert_raise ExUnit.AssertionError, fn ->
          eventually(fn -> raise ArgumentError, "not there yet" end,
            timeout: 0,
            interval: 0,
            message: "the page never offered a way on"
          )
        end

      assert error.message =~
               "the page never offered a way on\n\nLast failure:\n** (ArgumentError) not there yet"
    end
  end
end
