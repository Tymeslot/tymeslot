defmodule Tymeslot.Repo.Migrations.ExemptExistingFeedsFromRedirectPortRule do
  @moduledoc """
  Marks every calendar feed subscription already saved as exempt from the
  port rule on redirects (`Tymeslot.Integrations.Calendar.Ics.Feed`).

  A feed saved before the rule may sit behind a redirect to another server
  on a port the rule refuses, a CDN on 9443 say, and syncs through it. Held
  to the rule, such a feed would stop syncing and be paused, with nothing
  its owner could save instead. Feeds subscribed from here on start without
  the exemption and are held to the rule from their first fetch, which is
  also when it can tell their owner why a feed is refused. The private
  address checks still apply to every hop of an exempt feed.

  A subscription's feed URL never changes once saved, so the exemption
  belongs to the address it was granted for.
  """

  use Ecto.Migration

  # A constant default is stored in the catalogue on PostgreSQL 11 and later,
  # so adding the column rewrites nothing. The update touches only feed
  # subscriptions, a few rows per account at most, in the same short
  # transaction.
  # excellent_migrations:safety-assured-for-this-file column_added_with_default
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed
  #
  # `down/0` removes the column it added; only a rollback runs it.
  # excellent_migrations:safety-assured-for-this-file column_removed

  def up do
    alter table(:calendar_integrations) do
      add :redirect_port_rule_exempt, :boolean, null: false, default: false
    end

    execute("UPDATE calendar_integrations SET redirect_port_rule_exempt = true WHERE provider = 'ics_url'")
  end

  def down do
    alter table(:calendar_integrations) do
      remove :redirect_port_rule_exempt
    end
  end
end
