defmodule Tymeslot.Repo.Migrations.AddLegacySourceToBookingPaymentRefunds do
  @moduledoc """
  Admits the `legacy` refund source: a refund Tymeslot made before refunds
  were recorded one by one, recorded from Stripe once Stripe reports it
  failed or canceled (`Tymeslot.MeetingPayments.Refunds.Settlement.fail_legacy/2`).
  """

  use Ecto.Migration

  # excellent_migrations:safety-assured-for-this-file check_constraint_added
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed
  # Widening the source vocabulary: every row the old constraint admitted is
  # admitted by the new one, so validation cannot fail and nothing needs
  # repair. Railway migrates in the new container while the old one still
  # serves, so `up/0` runs outside a DDL transaction: the widened check is
  # added `NOT VALID` under a temporary name (a brief lock, no scan),
  # validated (a scan that lets reads and writes through), and only then
  # swapped in for the old one. The old check stays in force until the new
  # one holds, and every step is idempotent, so a run interrupted part-way
  # can be re-run. The only other raw SQL is `down/0`'s delete of the rows
  # the narrower check would refuse.
  @disable_ddl_transaction true

  @known_before "'host', 'cancellation', 'approval_release', 'late_payment', 'series_host', 'external'"
  @known_after @known_before <> ", 'legacy'"

  def up do
    drop_if_exists(constraint(:booking_payment_refunds, :source_known_widened))

    create(
      constraint(:booking_payment_refunds, :source_known_widened,
        check: "source IN (#{@known_after})",
        validate: false
      )
    )

    execute(
      "ALTER TABLE booking_payment_refunds VALIDATE CONSTRAINT source_known_widened"
    )

    drop_if_exists(constraint(:booking_payment_refunds, :source_known))

    execute("""
    ALTER TABLE booking_payment_refunds RENAME CONSTRAINT source_known_widened
      TO source_known
    """)
  end

  def down do
    # A legacy row is always a failed refund, kept so its failure is taken
    # off the payment's refunds once; the payment's figures already reflect
    # it, so only the record goes.
    execute("DELETE FROM booking_payment_refunds WHERE source = 'legacy'")

    drop(constraint(:booking_payment_refunds, :source_known))

    create(
      constraint(:booking_payment_refunds, :source_known,
        check: "source IN (#{@known_before})"
      )
    )
  end
end
