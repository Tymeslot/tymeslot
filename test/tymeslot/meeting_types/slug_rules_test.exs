defmodule Tymeslot.MeetingTypes.SlugRulesTest do
  use ExUnit.Case, async: true

  @moduletag :meeting_types

  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.SlugRules

  describe "from_name/1" do
    test "lowercases and joins each run of other characters with one hyphen" do
      assert SlugRules.from_name("  Coffee Chat: 30 min!  ") == "coffee-chat-30-min"
    end

    test "turns accented letters into separators rather than transliterating them" do
      assert SlugRules.from_name("Café Réunion") == "caf-r-union"
    end

    test "gives an empty slug for a name with no letters or digits" do
      assert SlugRules.from_name("¿¡ — !?") == ""
    end
  end

  describe "effective/1" do
    test "is the custom slug when one is set, else the name's" do
      assert SlugRules.effective(%MeetingTypeSchema{name: "Coffee Chat", slug: "secret-9z"}) ==
               "secret-9z"

      assert SlugRules.effective(%MeetingTypeSchema{name: "Coffee Chat", slug: nil}) ==
               "coffee-chat"

      assert SlugRules.effective(%MeetingTypeSchema{name: "Coffee Chat", slug: ""}) ==
               "coffee-chat"
    end

    test "reads a plain map without a slug by its name" do
      assert SlugRules.effective(%{name: "Intro Call"}) == "intro-call"
    end
  end

  describe "reserved?/1" do
    test "reserves the addresses a fixed route shadows" do
      assert Enum.filter(~w(poll series thank-you book), &SlugRules.reserved?/1) ==
               ~w(poll series thank-you)
    end

    test "reserves the legacy duration form and nothing like it" do
      assert SlugRules.reserved?("30min")
      refute SlugRules.reserved?("30-min")
      refute SlugRules.reserved?("min30")
    end
  end

  test "the schema takes a custom slug up to the maximum length and refuses a longer one" do
    at_limit = String.duplicate("a", SlugRules.max_length())

    assert MeetingTypeSchema.slug_changeset(%MeetingTypeSchema{}, %{slug: at_limit}).valid?

    assert [slug: {"is too long", _opts}] =
             MeetingTypeSchema.slug_changeset(%MeetingTypeSchema{}, %{slug: at_limit <> "a"}).errors
  end
end
