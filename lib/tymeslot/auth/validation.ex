defmodule Tymeslot.Auth.Validation do
  @moduledoc """
  Domain validation logic for authentication flows.

  This module contains all authentication-specific validation logic,
  keeping it within the Auth bounded context according to DDD principles.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Auth.{DisposableEmail, UserSchema}
  alias Tymeslot.Security.FieldValidators.PasswordValidator
  alias Tymeslot.Security.{InputProcessor, Password}

  # Matches the bound login applies before hashing, so a pasted megabyte
  # cannot be used to burn hashing time.
  @max_current_password_bytes 1024

  @type signup_params :: %{String.t() => term()}
  @type password_reset_new :: %{String.t() => term()}

  @doc """
  Validates new password input for password reset, including confirmation match.

  ## Parameters
  - params: Map containing "password" and "password_confirmation" fields

  ## Returns
  - {:ok, sanitized_params} if validation passes
  - {:error, errors} if validation fails
  """
  @spec validate_new_password_input(password_reset_new()) ::
          {:ok, password_reset_new()} | {:error, %{atom() => String.t() | [String.t()]}}
  def validate_new_password_input(params) do
    with {:ok, sanitized} <-
           InputProcessor.validate_form(params, [
             {"password", :password},
             {"password_confirmation", :password}
           ]),
         :ok <-
           PasswordValidator.validate_confirmation(
             sanitized["password"],
             sanitized["password_confirmation"]
           ) do
      {:ok, sanitized}
    else
      {:error, errors} when is_map(errors) -> {:error, errors}
      {:error, msg} -> {:error, %{password_confirmation: msg}}
    end
  end

  @doc """
  Errors from `validate_new_password_input/1` as one message for each field
  that should show one.

  The confirmation is held to the same rules as the password, so a weak
  password usually fails both alike; that is said once, on the password.
  """
  @spec new_password_field_errors(%{atom() => String.t() | [String.t()]}) ::
          %{optional(:password | :password_confirmation) => String.t()}
  def new_password_field_errors(errors) do
    password_error = first_message(errors[:password])
    confirmation_error = first_message(errors[:password_confirmation])

    for {field, message} <- [
          password: password_error,
          password_confirmation: if(confirmation_error != password_error, do: confirmation_error)
        ],
        message != nil,
        into: %{},
        do: {field, message}
  end

  defp first_message([message | _rest]), do: message
  defp first_message(message), do: message

  @doc """
  Errors from `validate_new_password_input/1` as the one message to show for
  the form as a whole; see `new_password_field_errors/1` for one per field.

  The password validator's messages are already whole sentences naming their
  own field ("Password must contain at least one special character"), and the
  confirmation field is validated against the same rules, so it reports the
  same failure. Running that through the generic field-prefixing formatter
  produced "Password Password must contain… Password confirmation Password
  must contain…". The distinct messages, joined, are what a user can act on.
  """
  @spec password_error_message(%{atom() => String.t() | [String.t()]}) :: String.t()
  def password_error_message(errors) do
    errors
    |> Map.values()
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.join(" ")
  end

  @doc """
  Validates an email address as every auth form does: universal
  sanitisation, then the email rules. `metadata` (the client's `:ip` and
  `:user_agent`) is recorded against any input the sanitiser blocks.

  Returns the sanitised address, or the translated message to show.
  """
  @spec validate_email(term(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def validate_email(email, metadata \\ %{}),
    do: InputProcessor.validate_field(email, :email, universal_opts: [metadata: metadata])

  @doc """
  Validates the email address of a new account: `validate_email/2`, then that
  it is not a throwaway one (`Tymeslot.Auth.DisposableEmail`).
  """
  @spec validate_signup_email(term(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def validate_signup_email(email, metadata \\ %{}) do
    with {:ok, email} <- validate_email(email, metadata),
         :ok <- DisposableEmail.check(email) do
      {:ok, email}
    end
  end

  @doc """
  Validates an email address typed to find an existing account (sign-in,
  password reset): universal sanitisation, then only presence and length.

  The format rules are deliberately not applied. They govern addresses being
  registered, and an account whose stored address predates them must still
  be able to sign in and reset its password; an address no account has
  simply finds nothing.
  """
  @spec validate_lookup_email(term(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def validate_lookup_email(email, metadata \\ %{}),
    do:
      InputProcessor.validate_field(email, :email,
        existing: true,
        universal_opts: [metadata: metadata]
      )

  @doc """
  An address as typed, in the form an account stores it: sanitised as every
  auth form does, then lower-cased. `nil` for one no account could have.

  A screen that repeats a typed address shows this form. A new account's
  address is read back from its row and a taken one is not, so showing the
  typed text would tell the two apart by a capital letter or a space.
  """
  @spec normalise_email(term()) :: String.t() | nil
  def normalise_email(email) do
    case validate_lookup_email(email) do
      {:ok, sanitised} -> String.downcase(sanitised)
      {:error, _message} -> nil
    end
  end

  @doc """
  Validates a sign-in form before any account is looked up: an email that is
  present and within length (see `validate_lookup_email/2`), and a password
  that is present and within the length login hashes.

  Returns `{:error, errors}` keyed by field (`:email`, `:password`), with
  translated messages ready to show beside each field.
  """
  @spec validate_login_input(term(), term()) ::
          :ok | {:error, %{optional(:email | :password) => String.t()}}
  def validate_login_input(email, password) do
    errors =
      Map.merge(
        email_errors(email),
        case validate_current_password_input(password) do
          :ok -> %{}
          {:error, :missing_password} -> %{password: current_password_message(:missing_password)}
          {:error, :invalid_password} -> %{password: dgettext("auth", "Password is too long")}
        end
      )

    if errors == %{}, do: :ok, else: {:error, errors}
  end

  defp email_errors(email) do
    case validate_lookup_email(email) do
      {:ok, _sanitised} -> %{}
      {:error, message} -> %{email: message}
    end
  end

  @doc """
  Checks the current password a signed-in user re-enters to confirm a
  sensitive change (email or password).

  It is held to login's rules, not the creation policy: it must be present
  and at most #{@max_current_password_bytes} bytes. An account with no
  password (signed up through a social provider) never matches, and costs
  the same hashing time as a mismatch.
  """
  @spec check_current_password(UserSchema.t(), term()) ::
          :ok | {:error, :missing_password | :invalid_password}
  def check_current_password(%{password_hash: hash}, password) do
    with :ok <- validate_current_password_input(password) do
      cond do
        is_nil(hash) ->
          Password.no_user_verify()
          {:error, :invalid_password}

        Password.verify_password(password, hash) ->
          :ok

        true ->
          {:error, :invalid_password}
      end
    end
  end

  @doc """
  The input half of `check_current_password/2`, for reporting alongside the
  form's other field errors before any password is hashed.
  """
  @spec validate_current_password_input(term()) ::
          :ok | {:error, :missing_password | :invalid_password}
  def validate_current_password_input(password) do
    cond do
      not is_binary(password) or password == "" -> {:error, :missing_password}
      byte_size(password) > @max_current_password_bytes -> {:error, :invalid_password}
      true -> :ok
    end
  end

  @doc """
  Whether a submitted terms-of-service checkbox counts as accepted: a checked
  box posts `"on"` (or `"true"`), and callers building params by hand may
  pass `true`. Anything else, including absence, is not acceptance.
  """
  @spec terms_accepted?(term()) :: boolean()
  def terms_accepted?(value), do: value in [true, "true", "on"]

  @doc """
  The message shown on the current-password field for a failure from
  `check_current_password/2`.
  """
  @spec current_password_message(:missing_password | :invalid_password) :: String.t()
  def current_password_message(:missing_password), do: dgettext("auth", "Password is required")

  def current_password_message(:invalid_password),
    do: dgettext("auth", "Current password is incorrect")
end
