defmodule TymeslotWeb.TelemetryTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :infrastructure

  import Tymeslot.ConfigTestHelpers

  alias Phoenix.LiveDashboard.TelemetryListener
  alias Telemetry.Metrics.Counter
  alias TymeslotWeb.Telemetry

  # Values that are unique to a person, a booking or a request. Each distinct
  # value would become a series of its own.
  @unbounded_tags ~w(user_id profile_id meeting_id integration_id uid email key url error
                     last_error event params)a

  @span_suffixes [:start, :stop, :exception]

  @emitters [":telemetry.execute", ":telemetry.span", "Metrics.time_operation"]

  describe "metrics/0" do
    test "names only Tymeslot events that something in lib/ emits" do
      sources = Enum.map(Path.wildcard("lib/**/*.ex"), &File.read!/1)

      # Ecto emits the repos' query events under each repo's own prefix.
      repo_events = for repo <- [Tymeslot.Repo], do: repo.config()[:telemetry_prefix] ++ [:query]

      unemitted =
        for %{event_name: [:tymeslot | rest] = event} <- Telemetry.metrics(),
            event not in repo_events,
            not emitted?(rest, sources),
            uniq: true,
            do: event

      assert unemitted == []
    end

    test "gives every metric its own name" do
      names = Enum.map(Telemetry.metrics(), & &1.name)

      assert names -- Enum.uniq(names) == []
    end

    test "describes every metric" do
      assert for(metric <- Telemetry.metrics(), metric.description in [nil, ""], do: metric.name) ==
               []
    end

    test "tags no metric with a per-person or per-request value" do
      offending =
        for metric <- Telemetry.metrics(),
            tag <- metric.tags,
            tag in @unbounded_tags,
            do: {metric.name, tag}

      assert offending == []
    end

    test "measures the queries of every repo the deployment watches" do
      with_scoped_config(:tymeslot, pool_pressure_repos: [Tymeslot.Repo])

      events = MapSet.new(Telemetry.metrics(), & &1.event_name)

      assert MapSet.member?(events, [:tymeslot, :repo, :query])
    end

    test "plots every counter on the dashboard, whatever its event measures" do
      # Tags and filters read an event's metadata, which is empty here.
      counters =
        for %Counter{} = metric <- Telemetry.metrics(), do: %{metric | tags: [], keep: nil}

      unplotted =
        for metric <- counters,
            TelemetryListener.extract_datapoint_for_metric(metric, %{duration: 5}, %{}) == nil,
            do: metric.name

      assert counters != []
      assert unplotted == []
    end

    test "groups responses by status class" do
      metric = Enum.find(Telemetry.metrics(), &(&1.name == [:phoenix, :endpoint, :stop, :count]))

      assert metric.tag_values.(%{conn: %Plug.Conn{status: 503}}) == %{status_class: "5xx"}
      assert metric.tag_values.(%{conn: %Plug.Conn{status: 204}}) == %{status_class: "2xx"}
    end

    test "tags email deliveries by whether they failed" do
      metric = Enum.find(Telemetry.metrics(), &(&1.name == [:swoosh, :deliver, :stop, :count]))

      assert metric.tag_values.(%{error: :timeout}) == %{result: :error}
      assert metric.tag_values.(%{mailer: Tymeslot.Mailer}) == %{result: :ok}
    end
  end

  # LiveDashboard reads a counter's measurement from the event and drops the
  # event when it is missing, so a counter measured by a key charts nothing
  # from an event that lacks that key.
  describe "the counters" do
    test "count one per event, whatever the event measures" do
      counters = for %Counter{} = metric <- Telemetry.metrics(), do: metric

      assert counters != []
      assert Enum.reject(counters, &is_function(&1.measurement, 1)) == []
    end

    test "chart an Oban job that returned, whose stop event measures only time" do
      metadata = %{
        job: %Oban.Job{queue: "emails", worker: "Tymeslot.Workers.EmailWorker"},
        state: :success,
        result: :ok
      }

      assert %{measurement: 1, label: "emails Tymeslot.Workers.EmailWorker success"} =
               datapoint([:oban, :job, :stop, :count], metadata)
    end

    test "chart a booking submission, whose stop event measures only time" do
      metadata = %{submission: :new, outcome: :confirmed, reason: :none}

      assert %{measurement: 1, label: "new confirmed"} =
               datapoint([:tymeslot, :booking, :submit, :stop, :count], metadata)
    end
  end

  describe "the router dispatch metrics" do
    for name <- [
          [:phoenix, :router_dispatch, :stop, :duration],
          [:phoenix, :router_dispatch, :exception, :count]
        ] do
      test "#{Enum.join(name, ".")} measures the matched route, not a forward to its router" do
        assert %{label: "/login"} = datapoint(unquote(name), %{route: "/login", log: :debug})

        assert datapoint(unquote(name), %{route: "/", log: :debug, forward: []}) == nil
      end
    end
  end

  defp datapoint(name, metadata) do
    metric = Enum.find(Telemetry.metrics(), &(&1.name == name))

    TelemetryListener.extract_datapoint_for_metric(
      metric,
      %{duration: 1, monotonic_time: 1},
      metadata
    )
  end

  # An event counts as emitted when a file that emits telemetry names its last
  # segment, and every one of its segments appears somewhere in lib/: event
  # prefixes are often module attributes or a helper's default, apart from the
  # name the call site passes.
  defp emitted?(segments, sources) do
    segments = Enum.reject(segments, &(&1 in @span_suffixes))
    last = ":" <> Atom.to_string(List.last(segments))

    Enum.any?(sources, &(String.contains?(&1, last) and String.contains?(&1, @emitters))) and
      Enum.all?(segments, fn segment ->
        Enum.any?(sources, &String.contains?(&1, ":" <> Atom.to_string(segment)))
      end)
  end
end
