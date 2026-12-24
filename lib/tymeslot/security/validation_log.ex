defmodule Tymeslot.Security.ValidationLog do
  @moduledoc """
  What a rejected form says in the log.

  A form that fails validation is routine, not a security event: input that
  looks hostile is reported where it is recognised
  (`Tymeslot.Security.UniversalSanitizer`), and a form check writes nothing but
  a debug line.

  Field names are all a log line says about the failure. The submitted values
  are the user's, and the error messages are translated text written for the
  form, which can quote them.
  """

  require Logger

  @doc """
  The names of the fields `errors` rejects, sorted and comma-joined, for a log
  line. A string key is a submitted name that no validator declares, so its
  text is the sender's and it is left out.
  """
  @spec field_names(map()) :: String.t()
  def field_names(errors) when is_map(errors),
    do: errors |> Map.keys() |> Enum.filter(&is_atom/1) |> Enum.sort() |> Enum.join(",")

  @doc "Writes the debug line for a `form` that rejected `errors`."
  @spec failed(atom(), map()) :: :ok
  def failed(form, errors),
    do: Logger.debug("Form validation failed", form: form, fields: field_names(errors))
end
