defmodule Tymeslot.Repo.Migrations.AddAuthenticatedAtToUserSessions do
  use Ecto.Migration

  # When the browser holding the session last proved who it is: the sign-in
  # that created it, or a later confirmation of identity. Sensitive changes
  # ask for a recent one (`Tymeslot.Auth.RecentAuth`). Rows already present
  # stay NULL, which reads as "not recent": their holders confirm once before
  # such a change, and those sessions expire within a day anyway.
  def change do
    alter table(:user_sessions) do
      add(:authenticated_at, :utc_datetime)
    end
  end
end
