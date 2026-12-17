defmodule Tymeslot.Infrastructure.EnvValueTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure

  alias Tymeslot.Infrastructure.EnvValue

  describe "blank_to_nil/1" do
    test "nil stays nil" do
      assert EnvValue.blank_to_nil(nil) == nil
    end

    test "an empty string collapses to nil" do
      assert EnvValue.blank_to_nil("") == nil
    end

    test "a whitespace-only string collapses to nil" do
      assert EnvValue.blank_to_nil("   ") == nil
    end

    test "a real value is trimmed and kept" do
      assert EnvValue.blank_to_nil("  smtp  ") == "smtp"
    end
  end

  describe "list/1" do
    test "splits on commas and trims each entry" do
      assert EnvValue.list("a, b ,c") == ["a", "b", "c"]
    end

    test "drops empty entries" do
      assert EnvValue.list("a,, b, ") == ["a", "b"]
    end

    test "is empty for an unset, blank or commas-only value" do
      assert Enum.map([nil, "", "  ", ", ,"], &EnvValue.list/1) == [[], [], [], []]
    end
  end

  describe "port!/2" do
    test "is nil when the value is unset or blank" do
      assert EnvValue.port!("PORT", nil) == nil
      assert EnvValue.port!("PORT", "  ") == nil
    end

    test "parses a port number, trimmed" do
      assert EnvValue.port!("PORT", " 8080 ") == 8080
    end

    for invalid <- ["abc", "0", "65536", "-1", "80.5"] do
      test "raises naming the variable for #{inspect(invalid)}" do
        assert_raise ArgumentError, ~r/^URL_PORT must be a port number/, fn ->
          EnvValue.port!("URL_PORT", unquote(invalid))
        end
      end
    end
  end
end
