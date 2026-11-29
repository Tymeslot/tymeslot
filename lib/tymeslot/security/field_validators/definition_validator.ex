defmodule Tymeslot.Security.FieldValidators.DefinitionValidator do
  @moduledoc """
  A validator for a booker's answer to a custom field whose valid answers
  depend on the field's definition (its options, its acknowledgement), as
  opposed to `Tymeslot.Security.FieldValidators.FieldValidator`, which judges
  the value on its own. `Tymeslot.CustomFields.Validator` picks an
  implementation by the definition's type and calls it through this callback.

  An error is a message already translated for the booker.
  """

  @callback validate(value :: any(), definition :: map(), opts :: keyword()) ::
              :ok | {:error, String.t()}
end
