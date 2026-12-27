defmodule Tymeslot.Repo.Migrations.ForgetChangesHeldAgainstGoogleChannels do
  @moduledoc """
  Forgets the changes recorded as unannounced by a Google push channel.

  Google changes meetings by itself some time after they ended and sends no
  notification of it. Those changes were recorded too, and cannot be told
  from the ones a dead channel left unannounced. Each would keep a working
  channel in the administrator's alert until its next notification or its
  renewal.

  A channel that really is dead is recorded again at the next change it
  leaves unannounced. Outlook subscriptions keep their records.
  """

  use Ecto.Migration

  def up do
    # One statement over the few recorded rows. Running it again finds none.
    # excellent_migrations:safety-assured-for-next-line raw_sql_executed
    execute("""
    UPDATE calendar_integrations
    SET unannounced_change_seen_at = NULL
    WHERE provider = 'google'
      AND unannounced_change_seen_at IS NOT NULL
    """)
  end

  # The times are not kept.
  def down, do: :ok
end
