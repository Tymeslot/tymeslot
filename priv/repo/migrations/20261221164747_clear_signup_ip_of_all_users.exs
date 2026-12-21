defmodule Tymeslot.Repo.Migrations.ClearSignupIpOfAllUsers do
  use Ecto.Migration

  @moduledoc """
  Clears `users.signup_ip` on every account.

  Nothing records or reads the sign-up address: a verification link is tied to
  the browser that asked for it instead. Verified accounts were cleared by
  `ClearSignupIpOfVerifiedUsers`; this clears the unverified ones, some of
  which (admins, hosts with an upcoming meeting) are never purged.

  ## The empty column stays for now

  An image can be rolled back without this migration's `down/0` running, and
  the previous release still selects the column. Without an address it asks the
  reader of a verification link to log in, which is safe. A later release, once
  rolling back past this one is no longer supported, drops the column.

  Irreversible in substance: the addresses are gone, so `down/0` does nothing.
  """

  def up do
    # A one-shot data cleanup over a nullable column; there is no migration DSL
    # form for it, and it adds no constraint for existing rows to violate.
    # excellent_migrations:safety-assured-for-next-line raw_sql_executed
    execute("UPDATE users SET signup_ip = NULL WHERE signup_ip IS NOT NULL")
  end

  def down, do: :ok
end
