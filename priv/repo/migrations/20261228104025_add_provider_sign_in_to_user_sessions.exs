defmodule Tymeslot.Repo.Migrations.AddProviderSignInToUserSessions do
  use Ecto.Migration

  def change do
    alter table(:user_sessions) do
      add(:sign_in_provider, :string)
      add(:oauth_id_token_encrypted, :binary)
    end
  end
end
