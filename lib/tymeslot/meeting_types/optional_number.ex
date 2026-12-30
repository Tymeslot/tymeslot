defmodule Tymeslot.MeetingTypes.OptionalNumber do
  @moduledoc """
  Checks one of a meeting type's optional numbers as a host typed it: the
  booking limits and the scheduling rules that override the schedule's.

  Blank is a choice of its own ("no limit", "use the schedule's") and is
  stored as nil. Anything else has to be a whole number in the field's range:
  reading a mistyped "2.5" as blank would drop the protection the host set and
  let guests book past it.

  The rules are the changeset validators `MeetingTypeSchema` runs, so the
  form's instant feedback and the save cannot disagree. Errors are
  `{msgid, opts}` pairs of the `errors` domain, as a changeset stores them.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Ecto.Changeset, only: [apply_action: 2, cast: 4]
  import Tymeslot.ChangesetValidators.BookingLimits, only: [validate_booking_limits: 2]
  import Tymeslot.ChangesetValidators.SchedulingPolicy, only: [validate_scheduling_policy: 2]

  alias Tymeslot.Validation.Constraints

  @fields Constraints.booking_limit_fields() ++ Constraints.scheduling_policy_fields()
  @types Map.new(@fields, &{&1, :integer})

  @typedoc "An error as a changeset stores it: an `errors`-domain msgid and its bindings."
  @type error :: {String.t(), keyword()}

  @doc "The fields `check/2` knows."
  @spec fields() :: [atom()]
  def fields, do: @fields

  @doc """
  The number to store for `value` in `field`: `{:ok, nil}` for a blank one,
  `{:ok, number}` for a whole number in range, `{:error, error}` otherwise.
  """
  @spec check(atom(), String.t() | integer() | nil) :: {:ok, integer() | nil} | {:error, error()}
  def check(field, value) when field in @fields do
    case field |> changeset(value) |> apply_action(:validate) do
      {:ok, data} -> {:ok, Map.get(data, field)}
      {:error, changeset} -> {:error, Keyword.fetch!(changeset.errors, field)}
    end
  end

  defp changeset(field, value) do
    {%{}, @types}
    |> cast(%{field => trim(value)}, [field], message: &cast_message/2)
    |> validate_booking_limits(:meeting_types)
    |> validate_scheduling_policy(:meeting_types)
  end

  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value

  defp cast_message(_field, _metadata), do: dgettext_noop("errors", "must be a whole number")
end
