defmodule Tymeslot.Factory.ErrorTrackingFactories do
  @moduledoc """
  The factories for what ErrorTracker records (errors and their occurrences),
  mixed into `Tymeslot.Factory` with `use`. Call them through
  `Tymeslot.Factory`: `insert(:tracked_error_occurrence, error: error)`.
  """

  defmacro __using__(_opts) do
    quote do
      @spec tracked_error_factory() :: ErrorTracker.Error.t()
      def tracked_error_factory do
        %ErrorTracker.Error{
          kind: "Elixir.RuntimeError",
          reason: "boom",
          source_line: sequence(:tracked_error_source_line, &"lib/example.ex:#{&1}"),
          source_function: "Example.run/0",
          fingerprint: Base.encode16(:crypto.strong_rand_bytes(16)),
          status: :unresolved,
          muted: false,
          last_occurrence_at: DateTime.utc_now()
        }
      end

      @spec tracked_error_occurrence_factory() :: ErrorTracker.Occurrence.t()
      def tracked_error_occurrence_factory do
        %ErrorTracker.Occurrence{
          error: build(:tracked_error),
          reason: "boom",
          context: %{},
          breadcrumbs: [],
          stacktrace: %ErrorTracker.Stacktrace{lines: []}
        }
      end
    end
  end
end
