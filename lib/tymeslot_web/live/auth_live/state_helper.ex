defmodule TymeslotWeb.AuthLive.StateHelper do
  @moduledoc """
  Helper module for managing authentication state transitions and path mappings.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Phoenix.Flash
  alias Phoenix.LiveView
  alias Tymeslot.Auth
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias TymeslotWeb.AuthControllerHelpers
  import Phoenix.Component, only: [assign: 2, assign: 3]
  require Logger

  # Available authentication states
  @auth_states ~w(
    login
    signup
    verify_email
    reset_password
    reset_password_form
    reset_password_sent
    complete_registration
    password_reset_success
    invalid_token
  )a

  # String forms of the same list, so a URL segment can be checked without
  # converting attacker-supplied text into an atom.
  @auth_state_names Enum.map(@auth_states, &Atom.to_string/1)

  @doc """
  Determine authentication state from URI and params.
  """
  @spec determine_auth_state(Phoenix.LiveView.Socket.t(), map(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  @password_reset_states [:reset_password, :reset_password_form, :reset_password_sent]

  def determine_auth_state(socket, params, uri) do
    state = get_auth_state_from_uri(uri, params)
    socket = assign(socket, :current_state, state)

    case check_state_open(state) do
      :ok -> socket
      {:error, _reason, message} -> redirect_to_login(socket, message)
    end
  end

  # Whether the screen for `state` is open on this deployment, with the
  # message to show when it is not. Password screens follow
  # `Tymeslot.Auth.check_password_flow/1`; completing a social sign-up needs
  # only registration, since it involves no password.
  defp check_state_open(:signup), do: Auth.check_password_flow(:signup)

  defp check_state_open(state) when state in @password_reset_states,
    do: Auth.check_password_flow(:reset)

  defp check_state_open(:complete_registration), do: Auth.check_registration_open()

  defp check_state_open(_state), do: :ok

  @doc """
  Moves the socket to `new_state`, remembering where it came from.
  """
  @spec transition_state(Phoenix.LiveView.Socket.t(), atom(), atom()) ::
          Phoenix.LiveView.Socket.t()
  def transition_state(socket, new_state, previous_state) do
    assign(socket, current_state: new_state, previous_state: previous_state, loading: false)
  end

  defp redirect_to_login(socket, message) do
    socket
    |> assign(:current_state, :login)
    |> LiveView.put_flash(:info, message)
    |> LiveView.push_patch(to: "/auth/login")
  end

  @doc """
  Get the path for a given authentication state.
  """
  @spec get_path_for_state(atom()) :: String.t()
  def get_path_for_state(state) do
    state_paths = %{
      login: "/auth/login",
      signup: "/auth/signup",
      verify_email: "/auth/verify-email",
      reset_password: "/auth/reset-password",
      reset_password_sent: "/auth/reset-password-sent",
      complete_registration: "/auth/complete-registration",
      password_reset_success: "/auth/password-reset-success"
    }

    Map.get(state_paths, state, "/auth/login")
  end

  @doc """
  Handle state-specific parameters and validation.
  """
  @spec handle_auth_params(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def handle_auth_params(socket, params) do
    case socket.assigns.current_state do
      :reset_password_form ->
        socket
        |> assign(:reset_token, params["token"])
        |> validate_reset_token(params["token"])

      :complete_registration ->
        case socket.assigns[:pending_oauth_registration] do
          nil ->
            socket
            |> LiveView.put_flash(
              :error,
              dgettext("auth", "No pending registration found. Please sign in again.")
            )
            |> LiveView.redirect(to: "/auth/login")

          reg_data ->
            has_oauth_error = params["error"] != nil

            socket
            |> assign(:temp_user, %{
              provider: reg_data[:provider],
              email: reg_data[:email],
              name: reg_data[:name],
              provider_uid: reg_data[:provider_uid]
            })
            |> assign(:email_required, reg_data[:email_from_provider] != true)
            |> assign(:has_oauth_error, has_oauth_error)
            |> assign(:completion_errors, completion_errors(params["error"]))
            |> assign(:completion_draft, completion_draft(socket))
        end

      _other_state ->
        socket
    end
  end

  # `POST /auth/complete` redirects back here on a refused form with the reason
  # in the query string (`format_oauth_error_for_params/1`); the field the
  # reason belongs to shows it. Anything else stays with the page's flash.
  defp completion_draft(socket) do
    Map.merge(
      %{"email" => "", "full_name" => "", "terms" => false},
      Flash.get(socket.assigns.flash, :completion_draft) || %{}
    )
  end

  @no_completion_errors %{full_name: [], email: [], terms: []}

  defp completion_errors("email_required"), do: field_error(:email, :email_required)
  defp completion_errors("invalid_email"), do: field_error(:email, :invalid_email)
  defp completion_errors("disposable_email"), do: field_error(:email, :disposable_email)
  defp completion_errors("email_taken"), do: field_error(:email, :email_already_taken)
  defp completion_errors("terms_not_accepted"), do: field_error(:terms, :terms_not_accepted)
  defp completion_errors("name_too_long"), do: field_error(:full_name, :name_too_long)
  defp completion_errors(_reason), do: @no_completion_errors

  defp field_error(field, reason) do
    Map.put(
      @no_completion_errors,
      field,
      [AuthControllerHelpers.format_oauth_error_for_flash(reason)]
    )
  end

  @doc """
  Validate if a navigation to the given state is allowed.
  """
  @spec valid_state?(String.t()) :: boolean()
  def valid_state?(state) when is_binary(state) do
    state in @auth_state_names
  end

  @doc """
  Clear errors from socket assigns.
  """
  @spec clear_errors(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def clear_errors(socket) do
    assign(socket, :errors, %{})
  end

  # Private Functions

  defp get_auth_state_from_uri(uri, params) do
    case get_auth_state_by_path(uri) do
      {:ok, state} -> state
      :not_found -> get_auth_state_with_params(uri, params)
    end
  end

  defp get_auth_state_by_path(uri) do
    result = Enum.find(auth_path_mappings(), fn {path, _state} -> uri_matches?(uri, path) end)

    case result do
      {_path, state} -> {:ok, state}
      nil -> :not_found
    end
  end

  defp get_auth_state_with_params(uri, params) do
    cond do
      reset_password_with_token?(uri, params) -> :reset_password_form
      uri_matches?(uri, "/auth/reset-password") -> :reset_password
      true -> :login
    end
  end

  defp auth_path_mappings do
    [
      {"/auth/login", :login},
      {"/auth/signup", :signup},
      {"/auth/verify-email", :verify_email},
      {"/auth/reset-password-sent", :reset_password_sent},
      {"/auth/complete-registration", :complete_registration},
      {"/auth/password-reset-success", :password_reset_success}
    ]
  end

  defp uri_matches?(uri, path) do
    uri_path = URI.parse(uri).path || ""
    uri_path == path or String.starts_with?(uri_path, path <> "?")
  end

  defp reset_password_with_token?(uri, params) do
    uri_path = URI.parse(uri).path || ""
    String.starts_with?(uri_path, "/auth/reset-password/") and Map.has_key?(params, "token")
  end

  defp validate_reset_token(socket, token) do
    sanitized_token =
      token
      |> to_string()
      |> String.trim()

    case Auth.verify_password_reset_token(sanitized_token) do
      {:ok, _reset, _message} ->
        socket

      {:error, reason, message} ->
        Logger.error("Invalid reset token", reason: LogFormat.reason(reason))

        socket
        |> assign(:current_state, :invalid_token)
        |> assign(:errors, %{general: message})
    end
  end
end
