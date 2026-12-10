defmodule Tymeslot.MeetingTypes.LocationKindTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :meeting_types

  alias Tymeslot.MeetingTypes.LocationKind

  describe "parse/1" do
    test "reads a kind from its posted string or its atom" do
      assert LocationKind.parse("in_person") == {:ok, :in_person}
      assert LocationKind.parse(:video) == {:ok, :video}
    end

    test "refuses anything else" do
      assert LocationKind.parse("carrier_pigeon") == :error
      assert LocationKind.parse(:carrier_pigeon) == :error
      assert LocationKind.parse(nil) == :error
    end
  end
end
