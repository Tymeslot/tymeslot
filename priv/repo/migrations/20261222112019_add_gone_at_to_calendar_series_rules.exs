defmodule Tymeslot.Repo.Migrations.AddGoneAtToCalendarSeriesRules do
  use Ecto.Migration

  @moduledoc """
  Records when a read of a series' master last found that the provider no
  longer has it. Existing rows start empty: the next read of their master says.
  """

  def change do
    alter table(:calendar_series_rules) do
      add(:gone_at, :utc_datetime)
    end
  end
end
