defmodule Tymeslot.Workers.RepairMeetingTypeAddressesWorker do
  @moduledoc """
  Runs `Tymeslot.MeetingTypes.AddressRepair` once in the background, giving
  each meeting type that shares its address with another of its host's a link
  of its own.

  The job is queued by the `enqueue_meeting_type_address_repair` migration, so
  an upgraded install runs it on its first boot after the upgrade and never
  again. A run that could not repair every host is retried, which is safe
  because the repair leaves separate addresses alone.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 5,
    unique: [period: :infinity, states: :incomplete]

  alias Tymeslot.MeetingTypes.AddressRepair

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case AddressRepair.run() do
      %{failed_hosts: 0} -> :ok
      %{failed_hosts: _some} -> {:error, :hosts_not_repaired}
    end
  end
end
