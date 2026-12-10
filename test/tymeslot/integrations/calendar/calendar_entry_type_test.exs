defmodule Tymeslot.Integrations.Calendar.CalendarEntryTypeTest do
  use Tymeslot.DataCase, async: true
  @moduletag :integrations

  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Repo

  describe "cast/1" do
    test "accepts an already-normalized struct as-is" do
      entry = %CalendarEntry{id: "a"}
      assert {:ok, ^entry} = CalendarEntry.cast(entry)
    end

    test "accepts a string-keyed map" do
      assert {:ok, %CalendarEntry{id: "a", path: "/cal/a", name: "Work"}} =
               CalendarEntry.cast(%{"id" => "a", "path" => "/cal/a", "name" => "Work"})
    end

    test "accepts an atom-keyed map, falling back to href for path" do
      assert {:ok, %CalendarEntry{id: "a", path: "/cal/a"}} =
               CalendarEntry.cast(%{id: "a", href: "/cal/a"})
    end

    test "returns :error for a non-map value" do
      assert CalendarEntry.cast("nope") == :error
      assert CalendarEntry.cast([]) == :error
    end

    test "returns :error for a foreign struct rather than raising" do
      assert CalendarEntry.cast(%URI{path: "/x"}) == :error
    end
  end

  describe "owner fields" do
    test "owner fields round-trip through cast and dump" do
      {:ok, entry} =
        CalendarEntry.cast(%{
          "id" => "x",
          "owner_name" => "Alex",
          "owner_address" => "alex@example.com"
        })

      assert {:ok, dumped} = CalendarEntry.dump(entry)
      assert {:ok, reloaded} = CalendarEntry.cast(dumped)

      assert reloaded.owner_name == "Alex"
      assert reloaded.owner_address == "alex@example.com"
      refute Map.has_key?(reloaded.raw, "owner_name")
      refute Map.has_key?(reloaded.raw, "owner_address")
    end

    test "a calendar without owner keys is the account's own" do
      {:ok, entry} = CalendarEntry.cast(%{"id" => "x"})

      assert entry.owner_name == nil
      assert entry.owner_address == nil
      assert CalendarEntry.owner_label(entry) == nil
    end

    test "a legacy raw owner key is not read as owner_name" do
      {:ok, entry} = CalendarEntry.cast(%{"id" => "x", "owner" => "Me Myself"})

      assert entry.owner_name == nil
      assert entry.owner_address == nil
      assert entry.raw["owner"] == "Me Myself"
      assert CalendarEntry.owner_label(entry) == nil
    end

    test "with_defaults/1 and normalize/1 leave the owner fields alone" do
      entry = CalendarEntry.normalize(%{id: "x", owner_name: "Alex", owner_address: "a@b.c"})
      defaulted = CalendarEntry.with_defaults(entry)

      assert defaulted.owner_name == "Alex"
      assert defaulted.owner_address == "a@b.c"
    end

    test "owner_label prefers the name, then the address" do
      assert CalendarEntry.owner_label(%CalendarEntry{
               owner_name: "Alex",
               owner_address: "alex@example.com"
             }) == "Alex"

      assert CalendarEntry.owner_label(%CalendarEntry{owner_address: "alex@example.com"}) ==
               "alex@example.com"

      assert CalendarEntry.owner_label(%{owner_name: "  ", owner_address: "alex@example.com"}) ==
               "alex@example.com"

      assert CalendarEntry.owner_label(%{"owner_name" => "Alex"}) == "Alex"
    end
  end

  describe "blocks_availability" do
    test "reads a missing key as blocking, so a legacy entry keeps blocking" do
      assert {:ok, %CalendarEntry{blocks_availability: true}} =
               CalendarEntry.cast(%{"id" => "a", "selected" => true})
    end

    test "keeps an explicit false from either key shape" do
      assert {:ok, %CalendarEntry{blocks_availability: false}} =
               CalendarEntry.cast(%{"id" => "a", "blocks_availability" => false})

      assert {:ok, %CalendarEntry{blocks_availability: false}} =
               CalendarEntry.cast(%{id: "a", blocks_availability: false})
    end

    test "is a named field, not left in the raw passthrough" do
      {:ok, entry} = CalendarEntry.cast(%{"id" => "a", "blocks_availability" => false})

      assert entry.raw == %{}
      assert {:ok, %{"blocks_availability" => false}} = CalendarEntry.dump(entry)
    end

    test "a show-only choice survives a round trip through the database" do
      integration =
        insert(:calendar_integration,
          provider: "google",
          calendar_list: [
            %{"id" => "work", "selected" => true, "blocks_availability" => false},
            %{"id" => "home", "selected" => true}
          ]
        )

      %CalendarIntegrationSchema{calendar_list: [work, home]} =
        Repo.get!(CalendarIntegrationSchema, integration.id)

      assert work.blocks_availability == false
      assert home.blocks_availability == true
    end
  end

  describe "load/1" do
    test "casts a plain map the same way cast/1 does" do
      assert {:ok, %CalendarEntry{id: "a"}} = CalendarEntry.load(%{"id" => "a"})
    end

    test "returns :error for a foreign struct rather than raising" do
      assert CalendarEntry.load(%URI{path: "/x"}) == :error
    end
  end

  describe "normalize/1" do
    test "passes through an already-normalized struct" do
      entry = %CalendarEntry{id: "a"}
      assert CalendarEntry.normalize(entry) == entry
    end

    test "normalizes a plain map" do
      assert %CalendarEntry{id: "a"} = CalendarEntry.normalize(%{"id" => "a"})
    end

    test "raises a clear error for a foreign struct instead of a bare MatchError" do
      assert_raise ArgumentError, ~r/CalendarEntry/, fn ->
        CalendarEntry.normalize(%URI{path: "/x"})
      end
    end
  end

  describe "legacy six-key rows (pre-dating :primary/:color)" do
    test "load through Repo yields primary: false and color: nil, and the booking ladder falls through to selected" do
      integration =
        insert(:calendar_integration,
          provider: "google",
          calendar_list: [
            %{
              "id" => "work",
              "path" => "/cal/work",
              "name" => "Work",
              "type" => "calendar",
              "selected" => true,
              "read_only" => false
            },
            %{
              "id" => "team",
              "path" => "/cal/team",
              "name" => "Team",
              "type" => "calendar",
              "selected" => false,
              "read_only" => false
            }
          ]
        )

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)

      assert [
               %CalendarEntry{id: "work", selected: true, primary: false, color: nil},
               %CalendarEntry{id: "team", selected: false, primary: false, color: nil}
             ] = reloaded.calendar_list

      # No entry has `primary: true`, so the primary tier falls through —
      # exactly as it did before `:primary` existed — to the first
      # selected, writable entry.
      assert %CalendarEntry{id: "work"} =
               Defaults.default_booking_calendar(reloaded.calendar_list, nil)
    end
  end
end
