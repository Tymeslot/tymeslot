defmodule TymeslotWeb.AuthLive.SignupEvents do
  @moduledoc """
  The signup flow's event handlers.

  ## Why a taken address looks like a success

  Signing up with an address that already has an account answers with the same
  message, state and screen as a new account, so the form cannot be used to
  learn who is registered. The owner is emailed instead. The only difference
  is server-side: no account is bound for the verify-email screen's resend.

  ## Why a honeypot submission looks like a success

  A submission caught by the honeypot, or sent by a browser that declares itself
  headless, is answered with the same message, the same state transition and the
  same redirect as a real one. That is the point: telling a bot it was detected
  teaches whoever wrote it what to change next time. The only difference is that
  no account exists, so the verify-email screen is flagged (`honeypot_signup`)
  and the resend handler answers it without touching the database.
  """

  use TymeslotWeb, :verified_routes

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_patch: 2, put_flash: 3]

  alias Tymeslot.Auth
  alias TymeslotWeb.AuthLive.{SecurityHelper, StateHelper}
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.Live.Shared.SubmitClock
  alias TymeslotWeb.Plugs.LocalePlug
  alias TymeslotWeb.Themes.Shared.SecurityFields

  @typedoc "A LiveView `handle_event/3` return value."
  @type reply :: {:noreply, Phoenix.LiveView.Socket.t()}

  @doc """
  Validates the signup email as it is typed.

  Only email errors surface here; the password rules are the submit step's
  business, so a half-typed password is not flagged mid-keystroke.
  """
  @spec validate(map(), Phoenix.LiveView.Socket.t()) :: reply()
  def validate(params, socket) do
    email = get_in(params, ["user", "email"]) || ""
    metadata = socket |> ClientIP.request_opts() |> Map.new()
    form_data = Map.merge(socket.assigns[:form_data] || %{}, %{email: email})

    errors =
      case Auth.validate_signup_email(email, metadata) do
        {:ok, _sanitized} -> %{}
        {:error, message} -> %{email: message}
      end

    {:noreply, socket |> assign(:errors, errors) |> assign(:form_data, form_data)}
  end

  @doc """
  Submits the signup form once CSRF passes. The anti-abuse gate (honeypot,
  headless browser, time to submit, rate limit, bot check) runs in the domain,
  as part of registering.
  """
  @spec submit(map(), Phoenix.LiveView.Socket.t()) :: reply()
  def submit(%{"user" => user_params} = params, socket) do
    case SecurityHelper.validate_csrf_token(socket, params) do
      :ok ->
        register(socket, user_params)

      {:error, :invalid_csrf} ->
        {:noreply, SecurityHelper.set_errors(socket, %{general: SecurityHelper.csrf_message()})}
    end
  end

  defp register(socket, user_params) do
    opts =
      [
        form_shown_at: SubmitClock.shown_at(socket),
        detected_locale: LocalePlug.detected_locale(socket),
        browser: socket.assigns.signup_browser
      ] ++ ClientIP.request_opts(socket)

    case Auth.register_user(user_params, opts) do
      {:ok, %{verified_at: %DateTime{}}, message} ->
        {:noreply, to_login(socket, message, user_params)}

      {:ok, user, message} ->
        {:noreply, answer_signup(socket, message, user_params, %{id: user.id, email: user.email})}

      {:existing_account, message} ->
        {:noreply, answer_signup(socket, message, user_params, nil)}

      {:honeypot, message} ->
        pretend_registered(socket, message, user_params)

      {:error, :input, errors} when is_map(errors) ->
        {:noreply, refuse(socket, errors, {:after_check, user_params})}

      {:error, reason, message} when reason in [:too_fast, :rate_limited] ->
        {:noreply, refuse(socket, %{general: message}, :before_check)}

      {:error, _reason, message} ->
        {:noreply, refuse(socket, %{general: message}, {:after_check, user_params})}
    end
  end

  # The form stays up with the errors. Sign-up runs the bot check before it
  # validates the fields (`Auth.register_user/2`), so every refusal but the
  # time to submit and the source's rate limit, which come first, has spent
  # the ALTCHA payload the submit carried: it is accepted once, so the widget
  # starts again. A submit refused before the check kept its payload, and the
  # widget keeps it for the next try.
  defp refuse(socket, errors, {:after_check, user_params}) do
    socket
    |> SecurityHelper.set_errors(errors)
    |> SecurityFields.push_captcha_reset(:signup, user_params)
  end

  defp refuse(socket, errors, :before_check), do: SecurityHelper.set_errors(socket, errors)

  # A new account and a taken address are answered identically; only the
  # binding differs, and it never leaves this process. Someone decoyed earlier
  # may have started again from the verify-email screen, so the flag is cleared.
  defp answer_signup(socket, message, user_params, pending) do
    socket
    |> to_verify_email(:verify_email, message, user_params)
    |> bind_pending_verification(pending)
    |> assign(:honeypot_signup, false)
  end

  # The install's first account on an instance that discards email is created
  # verified (`Auth.register_user/2`), so there is no link to wait for.
  defp to_login(socket, message, user_params) do
    socket
    |> StateHelper.transition_state(:login, :signup)
    |> put_flash(:info, message)
    |> assign(:form_data, %{email: user_params["email"]})
    |> push_patch(to: ~p"/auth/login")
  end

  # The domain has already spent the verification allowance a real sign-up's
  # email would, and answered with a real sign-up's message.
  defp pretend_registered(socket, message, user_params) do
    socket =
      socket
      |> to_verify_email(:verify_email, message, user_params)
      |> bind_pending_verification(nil)
      |> assign(:honeypot_signup, true)

    {:noreply, socket}
  end

  # The account the verify-email screen may resend for, held in this process
  # only: a new sign-up's own account, or none when the address was already
  # taken (so a resend there goes nowhere, and says so in the same words).
  # Replacing any earlier binding matters too: a sign-up must never leave the
  # resend pointing at an account from before it.
  defp bind_pending_verification(socket, nil), do: assign(socket, :unverified_user, nil)

  defp bind_pending_verification(socket, %{id: id, email: email}) do
    assign(socket, :unverified_user, %{
      id: id,
      email: email,
      email_sent: true,
      timestamp: DateTime.to_unix(DateTime.utc_now())
    })
  end

  # `signed_up_here` marks that this process answered a sign-up, whatever its
  # outcome, so the resend knows it owes the visitor the sign-up's answer and
  # not the reload one (see `TymeslotWeb.AuthLive.VerificationEvents`).
  #
  # A social sign-up the session remembers gives way to this one, whose screen
  # must not show the other's address; `?signed_up=1` keeps it so on a reload.
  #
  # The address is shown as an account stores it, so that a new account, whose
  # address is read back from it, and a taken or decoyed one look the same.
  defp to_verify_email(socket, new_state, message, user_params) do
    socket
    |> StateHelper.transition_state(new_state, :signup)
    |> put_flash(:info, message)
    |> assign(:form_data, %{email: Auth.normalise_email(user_params["email"])})
    |> assign(:signed_up_here, true)
    |> assign(:emailed_signup, nil)
    |> assign(:verification_email_sent, true)
    |> push_patch(to: ~p"/auth/verify-email?signed_up=1")
  end
end
