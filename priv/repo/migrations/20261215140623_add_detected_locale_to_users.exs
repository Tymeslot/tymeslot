defmodule Tymeslot.Repo.Migrations.AddDetectedLocaleToUsers do
  @moduledoc """
  Records the language a user's browser or session last asked for, so that
  email to a user who never chose one is in the language they read.

  NULL, the state of every existing row, means none was seen yet: their mail
  uses the instance's default until their next visit records one. There is
  nothing to backfill.
  """
  use Ecto.Migration

  def change do
    alter table(:users) do
      add(:detected_locale, :string)
    end
  end
end
