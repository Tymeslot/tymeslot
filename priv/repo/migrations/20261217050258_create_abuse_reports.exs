defmodule Tymeslot.Repo.Migrations.CreateAbuseReports do
  use Ecto.Migration

  # The table is created here, empty, so nothing it locks has a row or a
  # reader yet: its references, check constraint and indexes are built in the
  # same transaction that creates it.
  # excellent_migrations:safety-assured-for-this-file column_reference_added
  # excellent_migrations:safety-assured-for-this-file check_constraint_added
  # excellent_migrations:safety-assured-for-this-file index_not_concurrently

  def change do
    create table(:abuse_reports) do
      # The host as reported. Deleting the profile clears `profile_id`, and
      # `host_user_id` is a bare integer with no foreign key, so a report
      # outlives the account it is about, as payment records do, until the
      # data retention worker prunes it.
      add(:profile_id, references(:profiles, on_delete: :nilify_all))
      add(:host_user_id, :integer, null: false)
      add(:username, :string, null: false)
      add(:poll_id, references(:polls, type: :binary_id, on_delete: :nilify_all))
      add(:meeting_id, references(:meetings, type: :binary_id, on_delete: :nilify_all))
      add(:reason, :string, null: false)
      add(:details, :text)
      # Set when an admin alert carries the report (`Tymeslot.AbuseReports.Alerting`).
      add(:alerted_at, :utc_datetime)

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create(
      constraint(:abuse_reports, :abuse_reports_reason,
        check: "reason IN ('phishing', 'spam', 'impersonation', 'harmful_content', 'other')"
      )
    )

    create(index(:abuse_reports, [:profile_id]))
    create(index(:abuse_reports, [:host_user_id, :inserted_at]))
    create(index(:abuse_reports, [:poll_id]))
    create(index(:abuse_reports, [:meeting_id]))
    create(index(:abuse_reports, [:inserted_at]))
    create(index(:abuse_reports, [:alerted_at]))
  end
end
