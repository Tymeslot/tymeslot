defmodule Tymeslot.Repo.Migrations.AddCredentialRejectionCauseToIntegrationHealthStates do
  @moduledoc """
  Records, beside the streak of rejected sync cycles, when the last of them
  was counted and what was refused (the login, or one calendar), so that
  cycles minutes apart count once and the streak is of one refusal.

  Both stay null on existing rows: a streak under way when this runs starts
  again at the next rejected cycle.
  """

  use Ecto.Migration

  def change do
    alter table(:integration_health_states) do
      add(:credential_rejection_counted_at, :utc_datetime_usec)
      add(:credential_rejection_cause, :string)
    end

    # Every row holds null in the column just added, in a table of one small
    # row per integration.
    # excellent_migrations:safety-assured-for-next-line check_constraint_added
    create(
      constraint(
        :integration_health_states,
        :integration_health_states_rejection_cause_must_be_known,
        check:
          "credential_rejection_cause IS NULL OR credential_rejection_cause IN ('rejected_credentials', 'calendar_refused')"
      )
    )
  end
end
