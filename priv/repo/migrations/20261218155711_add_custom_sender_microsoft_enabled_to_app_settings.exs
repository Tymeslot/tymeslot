defmodule Tymeslot.Repo.Migrations.AddCustomSenderMicrosoftEnabledToAppSettings do
  @moduledoc """
  Adds the admin setting that lets users send booking emails through a
  connected Microsoft account. Nullable with no default: null means no
  override, so the config value (or `CUSTOM_SENDER_MICROSOFT_ENABLED`)
  decides.
  """

  use Ecto.Migration

  def change do
    alter table(:app_settings) do
      add(:custom_sender_microsoft_enabled, :boolean)
    end
  end
end
