defmodule Tymeslot.Repo.Migrations.AllowFixedDatePackages do
  @moduledoc """
  Admits `package` as a series mode, on meeting types and on booked series: a
  group type whose fixed dates are booked together. Its sessions are the dates
  the host planned, so a package type has no frequency and no session counts,
  and a package series has no frequency.

  `up/0` only widens the three checks, so every existing row satisfies them.

  `down/0` cannot keep a package, and leaves no row the narrow checks refuse:

    * a package type becomes a type without a series, its dates booked one at
      a time. One that takes payment is switched off as well, since its price
      is for all the dates together and would be asked for each;
    * a booked package becomes a `flexible` series, with all its sessions.
      That mode's `unit_price_cents` is one session's price, multiplied by
      the sessions a refund is for, so the package's price is divided by its
      dates, rounded down for the parts never to exceed what was paid.
  """

  use Ecto.Migration

  # excellent_migrations:safety-assured-for-this-file raw_sql_executed
  #
  # The raw statements are the VALIDATE step that follows each NOT VALID
  # constraint, for which Ecto has no builder, and the rollback's two
  # set-based updates.

  @series_rule """
  series_mode IN ('recurring', 'flexible')
  AND COALESCE(
    series_min_occurrences BETWEEN 2 AND 26
    AND series_max_occurrences BETWEEN series_min_occurrences AND 26,
    false
  )
  AND (
    series_mode = 'flexible'
    OR COALESCE(
      series_frequency IN ('daily', 'weekly', 'monthly')
      AND series_interval BETWEEN 1 AND 4,
      false
    )
  )
  """

  @package_rule """
  series_mode = 'package'
  AND series_frequency IS NULL
  AND series_min_occurrences IS NULL
  AND series_max_occurrences IS NULL
  """

  @rhythm "COALESCE(frequency IN ('daily', 'weekly', 'monthly') AND interval BETWEEN 1 AND 4, false)"

  def up do
    replace_check(
      :meeting_types,
      :meeting_types_series_check,
      "series_mode IS NULL OR (#{@series_rule}) OR (#{@package_rule})"
    )

    replace_check(
      :booking_series,
      :booking_series_mode_check,
      "mode IN ('recurring', 'flexible', 'package')"
    )

    replace_check(
      :booking_series,
      :booking_series_rule_check,
      "mode = 'flexible' OR (mode = 'package' AND frequency IS NULL) OR (mode <> 'package' AND #{@rhythm})"
    )

    validate(:meeting_types, :meeting_types_series_check)
    validate(:booking_series, :booking_series_mode_check)
    validate(:booking_series, :booking_series_rule_check)
  end

  def down do
    # A package type already has every other series setting at its default, so
    # the mode is the only one of them to clear.
    execute("""
    UPDATE meeting_types
    SET series_mode = NULL, is_active = CASE WHEN payment_required THEN false ELSE is_active END
    WHERE series_mode = 'package'
    """)

    execute("""
    UPDATE booking_series
    SET mode = 'flexible', unit_price_cents = unit_price_cents / occurrences_count
    WHERE mode = 'package'
    """)

    replace_check(
      :meeting_types,
      :meeting_types_series_check,
      "series_mode IS NULL OR (#{@series_rule})"
    )

    replace_check(
      :booking_series,
      :booking_series_mode_check,
      "mode IN ('recurring', 'flexible')"
    )

    replace_check(
      :booking_series,
      :booking_series_rule_check,
      "mode = 'flexible' OR #{@rhythm}"
    )

    validate(:meeting_types, :meeting_types_series_check)
    validate(:booking_series, :booking_series_mode_check)
    validate(:booking_series, :booking_series_rule_check)
  end

  defp replace_check(table, name, check) do
    drop_if_exists(constraint(table, name))
    create(constraint(table, name, check: check, validate: false))
  end

  defp validate(table, name),
    do: execute("ALTER TABLE #{table} VALIDATE CONSTRAINT #{name}")
end
