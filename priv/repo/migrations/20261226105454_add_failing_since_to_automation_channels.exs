defmodule Tymeslot.Repo.Migrations.AddFailingSinceToAutomationChannels do
  use Ecto.Migration

  # When the first of a channel's current failures in a row happened. Rows that
  # are failing already have no such time, so theirs starts at the next failure.
  def change do
    for table <- [:webhooks, :slack_integrations, :telegram_integrations] do
      alter table(table) do
        add(:failing_since, :utc_datetime)
      end
    end
  end
end
