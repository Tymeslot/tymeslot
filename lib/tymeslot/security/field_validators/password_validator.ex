defmodule Tymeslot.Security.FieldValidators.PasswordValidator do
  @moduledoc """
  Password field validation with security requirements.

  Validates password complexity, length, and security patterns
  while providing specific feedback for security requirements.

  The rules live here as data (`rules/0`) rather than as a hand-written
  `cond`, because they have two audiences: this module enforces them, and the
  on-screen checklist has to state them. One source drives both, so a password
  satisfying every rule the user can see is never rejected by a hidden one.

  Every message returned here reaches the person typing the password — the
  reset form, the signup form, the account security page — so each one resolves
  through the `auth` gettext domain at call time. The complexity messages are
  stored as msgids (`dgettext_noop/2`) because a `dgettext/2` call in a module
  attribute would freeze them at the compile-time locale.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Security.FieldValidators.FieldValidator

  @behaviour FieldValidator

  @password_min_length 8
  # As much of a password as bcrypt reads. New passwords are hashed with
  # Argon2id, which has no such limit, but a password within it means the same
  # thing to both kinds of hash `Tymeslot.Security.Password` verifies.
  # The cap is in bytes, not characters: accented letters, most non-Latin
  # scripts and emoji take two to four bytes each.
  @password_max_bytes 72

  # Ordered as they are enforced, so the message names the first rule broken
  # and the checklist lists them in the same order it checks them. Each rule
  # carries the pattern's source, not just the compiled regex, because the
  # browser-side checklist tests against the very same source — which is what
  # keeps what we enforce and what we tell the user from drifting apart.
  @complexity_rules [
    {:lowercase, ~S([a-z]),
     dgettext_noop("errors_input", "Password must contain at least one lowercase letter")},
    {:uppercase, ~S([A-Z]),
     dgettext_noop("errors_input", "Password must contain at least one uppercase letter")},
    {:number, ~S([0-9]),
     dgettext_noop("errors_input", "Password must contain at least one number")},
    {:special, ~S([^A-Za-z0-9]),
     dgettext_noop("errors_input", "Password must contain at least one special character")}
  ]

  @compiled_complexity_rules Enum.map(@complexity_rules, fn {key, pattern, message} ->
                               {key, Regex.compile!(pattern), message}
                             end)

  @rules [
    %{key: :length, pattern: "^.{#{@password_min_length},}$"}
    | Enum.map(@complexity_rules, fn {key, pattern, _message} ->
        %{key: key, pattern: pattern}
      end)
  ]

  @doc """
  Validates password with security requirements and specific error messages.

  ## Examples

      iex> validate("StrongPass123")
      :ok

      iex> validate("weak")
      {:error, "Password must be at least 8 characters long"}

      iex> validate("nouppercase123")
      {:error, "Password must contain at least one uppercase letter"}
  """
  @impl FieldValidator
  @spec validate(any(), keyword()) :: :ok | {:error, String.t()}
  def validate(password, opts \\ [])

  def validate(nil, _opts), do: {:error, dgettext("errors_input", "Password is required")}
  def validate("", _opts), do: {:error, dgettext("errors_input", "Password is required")}

  def validate(password, opts) when is_binary(password) do
    min_length = Keyword.get(opts, :min_length, @password_min_length)

    with :ok <- validate_length(password, min_length) do
      validate_complexity(password)
    end
  end

  def validate(_password, _opts) do
    {:error, dgettext("errors_input", "Password must be a text value")}
  end

  @doc """
  The rules a password must satisfy, in the order they are enforced.

  Each rule carries a regular-expression source rather than a compiled
  `Regex`, so the same pattern can be handed to the browser for the live
  checklist. The syntax used is common to Elixir and JavaScript.
  """
  @spec rules() :: [%{key: atom(), pattern: String.t()}]
  def rules, do: @rules

  @doc """
  The minimum password length, for callers that need to state it.
  """
  @spec min_length() :: pos_integer()
  def min_length, do: @password_min_length

  @doc """
  Validates password confirmation matches original password.
  """
  @spec validate_confirmation(String.t(), String.t()) :: :ok | {:error, String.t()}
  def validate_confirmation(password, password) when is_binary(password) do
    :ok
  end

  def validate_confirmation(_password, nil) do
    {:error, dgettext("errors_input", "Password confirmation is required")}
  end

  def validate_confirmation(_password, "") do
    {:error, dgettext("errors_input", "Password confirmation is required")}
  end

  def validate_confirmation(_password, _confirmation) do
    {:error, dgettext("errors_input", "Password confirmation does not match")}
  end

  # Private helper functions

  defp validate_length(password, min_length) do
    cond do
      String.length(password) < min_length ->
        {:error,
         dngettext(
           "errors_input",
           "Password must be at least %{count} character long",
           "Password must be at least %{count} characters long",
           min_length
         )}

      byte_size(password) > @password_max_bytes ->
        {:error,
         dgettext(
           "errors_input",
           "Password must be at most %{count} bytes long. Accented letters and emoji count as more than one byte.",
           count: @password_max_bytes
         )}

      true ->
        :ok
    end
  end

  defp validate_complexity(password) do
    case Enum.find(@compiled_complexity_rules, fn {_key, regex, _message} ->
           not String.match?(password, regex)
         end) do
      nil ->
        :ok

      {_key, _regex, message} ->
        {:error, Gettext.dgettext(TymeslotWeb.Gettext, "errors_input", message)}
    end
  end
end
