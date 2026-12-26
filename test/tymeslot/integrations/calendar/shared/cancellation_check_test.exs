defmodule Tymeslot.Integrations.Calendar.Shared.CancellationCheckTest do
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :unit

  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck

  test "a failure that passes by itself is told from a refusal" do
    passing = [
      :rate_limited,
      :network_error,
      :timeout,
      :server_error,
      :service_unavailable,
      :circuit_open,
      :lock_timeout,
      :oauth_client_rejected,
      :token_refresh_refused
    ]

    refused = [
      :refused,
      :forbidden,
      :not_found,
      :method_not_allowed,
      {:unexpected_status, 400},
      :unknown
    ]

    assert Enum.filter(passing ++ refused, &CancellationCheck.passing_failure?/1) == passing
  end

  test "only an upcoming booking that still expects its event can be cancelled by its deletion" do
    now = DateTime.utc_now(:second)
    upcoming = [start_time: DateTime.add(now, 1, :day), end_time: DateTime.add(now, 2, :day)]
    over = [start_time: DateTime.add(now, -2, :day), end_time: DateTime.add(now, -1, :day)]

    assert CancellationCheck.cancellable?(build(:meeting, [status: :confirmed] ++ upcoming))
    refute CancellationCheck.cancellable?(build(:meeting, [status: :confirmed] ++ over))
    refute CancellationCheck.cancellable?(build(:meeting, [status: :cancelled] ++ upcoming))
  end
end
