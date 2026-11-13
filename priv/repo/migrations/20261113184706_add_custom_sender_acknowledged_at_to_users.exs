defmodule Tymeslot.Repo.Migrations.AddCustomSenderAcknowledgedAtToUsers do
  @moduledoc """
  Records when an organiser acknowledged how sending booking emails from
  their own address works. Nullable with no default: null means they have
  not acknowledged yet, which is true of every existing account.
  """

  use Ecto.Migration

  def change do
    alter table(:users) do
      add :custom_sender_acknowledged_at, :utc_datetime_usec
    end
  end
end
