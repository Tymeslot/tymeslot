defmodule Tymeslot.Security.FieldValidators.FieldValidator do
  @moduledoc """
  A validator for one submitted field value, judged on the value and its
  options alone. `Tymeslot.Security.InputProcessor` and
  `Tymeslot.CustomFields.Validator` pick an implementation by field type and
  call it through this callback.

  An error is a message already translated for the person who submitted the
  field.
  """

  @callback validate(value :: any(), opts :: keyword()) :: :ok | {:error, String.t()}
end
