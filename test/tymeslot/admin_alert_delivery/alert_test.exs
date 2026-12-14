defmodule Tymeslot.AdminAlertDelivery.AlertTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :infrastructure
  @moduletag :unit

  alias Tymeslot.AdminAlertDelivery.Alert
  alias Tymeslot.Workers.EmailWorker.AdminAlertScheduler

  describe "hash/2" do
    # Queued and completed jobs carry the hash and are matched against for 24
    # hours, so the value itself is the contract, not only its stability.
    test "is the upper-case hex SHA-256 of category and dedup key" do
      assert Alert.hash("Queue", "outage") ==
               "80114CA494062F3C5BB496E597F8E4B0043D9A33C068B3917FE59533CE4DF4E3"
    end

    test "differs by category for the same dedup key" do
      refute Alert.hash("Queue", "outage") == Alert.hash("System", "outage")
    end
  end

  describe "serialize_metadata/1" do
    test "converts atom keys and values to strings" do
      assert Alert.serialize_metadata(%{env: :prod}) == %{"env" => "prod"}
    end

    test "keeps strings, numbers and booleans" do
      assert Alert.serialize_metadata(%{name: "x", count: 42, ok: true}) ==
               %{"name" => "x", "count" => 42, "ok" => true}
    end

    test "recurses into nested maps and lists" do
      assert Alert.serialize_metadata(%{outer: %{inner: [:a, %{deep: :b}]}}) ==
               %{"outer" => %{"inner" => ["a", %{"deep" => "b"}]}}
    end

    test "inspects values with no JSON form" do
      assert Alert.serialize_metadata(%{pid: self()}) == %{"pid" => inspect(self())}
    end
  end

  describe "emailed_since/2" do
    test "counts the category's alert emails since the time given, with the oldest" do
      since = DateTime.add(DateTime.utc_now(), -60, :second)

      :ok = AdminAlertScheduler.schedule("ops@example.com", "Burst", :error, "one", %{})
      :ok = AdminAlertScheduler.schedule("ops@example.com", "Burst", :error, "two", %{})
      :ok = AdminAlertScheduler.schedule("ops@example.com", "Other", :error, "three", %{})

      :ok =
        AdminAlertScheduler.schedule_digest("ops@example.com", %{
          "entries" => [],
          "category" => "Burst"
        })

      assert {2, %DateTime{} = oldest} = Alert.emailed_since("Burst", since)
      assert DateTime.compare(oldest, since) != :lt
    end

    test "leaves out alert emails enqueued before the time given" do
      :ok = AdminAlertScheduler.schedule("ops@example.com", "Burst", :error, "one", %{})

      assert {0, nil} =
               Alert.emailed_since("Burst", DateTime.add(DateTime.utc_now(), 60, :second))
    end
  end
end
