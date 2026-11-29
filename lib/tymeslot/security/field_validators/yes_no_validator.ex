defmodule Tymeslot.Security.FieldValidators.YesNoValidator do
  @moduledoc """
  Validates a yes/no choice answer.

  Both `true` (yes) and `false` (no) are valid answers — neither carries
  consequences. Only a missing answer (`nil`) fails when the field is
  marked required. Any other shape is rejected as a wire-protocol error.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Security.FieldValidators.DefinitionValidator

  @behaviour DefinitionValidator

  @impl DefinitionValidator
  @spec validate(any(), map(), keyword()) :: :ok | {:error, String.t()}
  def validate(value, definition, opts \\ [])

  def validate(true, _definition, _opts), do: :ok
  def validate(false, _definition, _opts), do: :ok

  def validate(nil, _definition, opts) do
    if Keyword.get(opts, :required, false),
      do: {:error, dgettext("errors_input", "Answer is required")},
      else: :ok
  end

  def validate(_value, _definition, _opts),
    do: {:error, dgettext("errors_input", "Answer must be yes or no")}
end
