defmodule Tymeslot.Repo.Migrations.AddProvisioningStartedAtToMeetings do
  @moduledoc """
  When a meeting's calendar and video jobs were last set off, which is what
  the two time their wait for each other from
  (`Tymeslot.Integrations.MeetingProvisioning`). Existing meetings keep NULL
  and are timed from when they were made: their wait is long over.
  """

  use Ecto.Migration

  def change do
    alter table(:meetings) do
      add(:provisioning_started_at, :utc_datetime)
    end
  end
end
