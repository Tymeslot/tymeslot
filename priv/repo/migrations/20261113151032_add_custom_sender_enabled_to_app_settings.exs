defmodule Tymeslot.Repo.Migrations.AddCustomSenderEnabledToAppSettings do
  @moduledoc """
  Adds the admin setting that lets users send booking emails from their own
  email server. Nullable with no default: null means no override, so the
  config value (or `CUSTOM_SENDER_ENABLED`) decides.
  """

  use Ecto.Migration

  def change do
    alter table(:app_settings) do
      add :custom_sender_enabled, :boolean
    end
  end
end
