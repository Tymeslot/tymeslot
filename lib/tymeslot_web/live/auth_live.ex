defmodule TymeslotWeb.AuthLive do
  @moduledoc """
  One LiveView for every authentication flow: login, signup, password reset,
  email verification and OAuth completion.

  They share a process so moving between them patches the current view rather
  than loading a new page, which is what keeps "sign in" to "create an account"
  from flashing. The cost is that four independent flows would otherwise pile
  into one module, so each keeps its own handlers next door and this module is
  left with what genuinely spans them: the state machine, the login form, and
  the render that picks a component for the current state.

  - `TymeslotWeb.AuthLive.SignupEvents`
  - `TymeslotWeb.AuthLive.PasswordResetEvents`
  - `TymeslotWeb.AuthLive.VerificationEvents`
  - `TymeslotWeb.AuthLive.StateHelper` for the state machine itself

  Login is the exception that stays here: its form posts to `SessionController`
  rather than to this process, so all that is left of it is live validation.
  """

  use TymeslotWeb, :live_view
  # The app's own users sign in, sign up and recover access here, on the admin
  # surface; a booking guest never needs an account.
  use TymeslotWeb.Gettext.Audience, :host

  import Phoenix.LiveView, only: [on_mount: 1, push_patch: 2, put_flash: 3]

  alias Phoenix.Controller
  alias Tymeslot.Auth
  alias TymeslotWeb.AuthLive.PageMetaHelper
  alias TymeslotWeb.AuthLive.PasswordResetEvents
  alias TymeslotWeb.AuthLive.SignupEvents
  alias TymeslotWeb.AuthLive.StateHelper
  alias TymeslotWeb.AuthLive.VerificationEvents
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.Live.Shared.SubmitClock
  alias TymeslotWeb.Plugs.SignupBrowser
  alias TymeslotWeb.Registration.CompleteRegistrationComponent
  alias TymeslotWeb.Registration.SignupComponent
  alias TymeslotWeb.Registration.VerifyEmailComponent
  alias TymeslotWeb.Session.LoginComponent
  alias TymeslotWeb.Session.PasswordResetComponent
  alias TymeslotWeb.UserAuth

  require Logger

  # Times the sign-up form (`TymeslotWeb.Live.Shared.SubmitClock`).
  on_mount SubmitClock

  @impl Phoenix.LiveView
  def mount(_params, session, socket) do
    unverified_user = UserAuth.unverified_user_from_session(session)
    emailed_signup = UserAuth.emailed_signup_from_session(session)

    socket =
      assign(socket,
        resend_cooldown: 0,
        errors: %{},
        current_year: DateTime.utc_now().year,
        current_state: :login,
        previous_state: nil,
        form_data: %{},
        csrf_token: Controller.get_csrf_token(),
        client_ip: ClientIP.get_from_mount(socket),
        user_agent: ClientIP.get_user_agent_from_mount(socket),
        unverified_user: unverified_user,
        emailed_signup: emailed_signup,
        verification_email_sent: email_sent?(unverified_user || emailed_signup),
        pending_oauth_registration: session["pending_oauth_registration"],
        signup_browser: SignupBrowser.id(session)
      )

    {:ok, socket}
  end

  @impl Phoenix.LiveView
  def handle_params(params, uri, socket) do
    previous_state = socket.assigns.current_state

    socket =
      socket
      |> StateHelper.determine_auth_state(params, uri)
      |> start_signup_clock(previous_state)
      |> StateHelper.handle_auth_params(params)
      |> VerificationEvents.note_signed_up(params)
      |> prefill_verification_email()
      |> VerificationEvents.note_resent(params)
      |> StateHelper.clear_errors()
      |> PageMetaHelper.assign_page_meta()

    Logger.debug("AuthLive: handle_params completed", current_state: socket.assigns.current_state)

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_info(:resend_cooldown_tick, socket), do: VerificationEvents.tick(socket)

  @impl Phoenix.LiveView
  def handle_event("navigate_to", %{"to" => state}, socket) do
    Logger.debug("AuthLive: navigate_to event received", state: state)

    case check_navigation(state) do
      :ok -> navigate(state, socket)
      {:error, _reason, message} -> {:noreply, put_flash(socket, :info, message)}
    end
  end

  # Login's form posts directly to SessionController, so only validation runs
  # through this process.
  def handle_event("validate_login_email", %{"value" => email}, socket) do
    {:noreply,
     socket
     |> assign(:errors, login_email_errors(email))
     |> assign(:form_data, Map.put(socket.assigns[:form_data] || %{}, :email, email))}
  end

  def handle_event("validate_signup", params, socket),
    do: SignupEvents.validate(params, socket)

  def handle_event("submit_signup", params, socket),
    do: SignupEvents.submit(params, socket)

  def handle_event("validate_reset_request", %{"email" => email}, socket),
    do: PasswordResetEvents.validate_request(email, socket)

  def handle_event("submit_reset_request", %{"email" => email} = params, socket),
    do: PasswordResetEvents.submit_request(email, params, socket)

  def handle_event("submit_password_reset", params, socket),
    do: PasswordResetEvents.submit_new_password(params, socket)

  # Only the verify-email screen offers a resend; anywhere else the event is
  # a crafted one and does nothing.
  def handle_event(
        "resend_verification",
        _params,
        %{assigns: %{current_state: :verify_email}} = socket
      ) do
    if VerificationEvents.cooling_down?(socket) do
      {:noreply, socket}
    else
      VerificationEvents.resend(socket)
    end
  end

  def handle_event("resend_verification", _params, socket), do: {:noreply, socket}

  # Catch-all event handler
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp email_sent?(%{email_sent: sent?}), do: sent?
  defp email_sent?(nil), do: true

  # A deployment can turn password auth or new registrations off, and the
  # sidebar links stay visible either way, so the navigation itself has to
  # refuse rather than land on a dead form.
  defp check_navigation("signup"), do: Auth.check_password_flow(:signup)
  defp check_navigation("reset_password"), do: Auth.check_password_flow(:reset)
  defp check_navigation(_state), do: :ok

  # The verify-email screen shows the address its resend would go to, or the one
  # a social sign-up's link was sent to.
  defp prefill_verification_email(
         %{assigns: %{current_state: :verify_email, unverified_user: %{email: email}}} = socket
       ),
       do: assign(socket, :form_data, %{email: email})

  defp prefill_verification_email(
         %{assigns: %{current_state: :verify_email, emailed_signup: %{email: email}}} = socket
       ),
       do: assign(socket, :form_data, %{email: email})

  defp prefill_verification_email(socket), do: socket

  # The sign-up form appears when the page opens on it or moves to it from
  # another screen; a patch that stays on it keeps its clock.
  defp start_signup_clock(%{assigns: %{current_state: :signup}} = socket, previous_state)
       when previous_state != :signup,
       do: SubmitClock.start(socket)

  defp start_signup_clock(socket, _previous_state), do: socket

  defp navigate(state, socket) do
    if StateHelper.valid_state?(state) do
      path = StateHelper.get_path_for_state(String.to_existing_atom(state))
      Logger.debug("AuthLive: navigating", path: path)
      {:noreply, push_patch(socket, to: path)}
    else
      Logger.warning("AuthLive: invalid state", state: state)
      {:noreply, socket}
    end
  end

  # The domain's own sign-in rules, so the instant feedback cannot drift from
  # what the submit enforces. The password never reaches this process, so only
  # the address's own error is kept.
  defp login_email_errors(email) do
    case Auth.validate_login(email, "") do
      :ok -> %{}
      {:error, errors} -> Map.take(errors, [:email])
    end
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <div
      id="auth-live"
      class="brand-container bg-transparent!"
      data-state={@current_state}
      phx-hook="AuthAutoFocus"
    >
      <%= case @current_state do %>
        <% :login -> %>
          <LoginComponent.auth_login {assigns} />
        <% :signup -> %>
          <SignupComponent.auth_signup {assigns} />
        <% :verify_email -> %>
          <VerifyEmailComponent.verify_email_page {assigns} />
        <% :reset_password -> %>
          <PasswordResetComponent.forgot_password_form {assigns} />
        <% :reset_password_form -> %>
          <PasswordResetComponent.new_password_form {assigns} />
        <% :reset_password_sent -> %>
          <PasswordResetComponent.forgot_password_confirm_page {assigns} />
        <% :complete_registration -> %>
          <CompleteRegistrationComponent.complete_registration_form {assigns} />
        <% :password_reset_success -> %>
          <PasswordResetComponent.password_reset_success {assigns} />
        <% :invalid_token -> %>
          <PasswordResetComponent.invalid_token {assigns} />
        <% _other -> %>
          {LoginComponent.auth_login(assigns)}
      <% end %>
    </div>
    """
  end
end
