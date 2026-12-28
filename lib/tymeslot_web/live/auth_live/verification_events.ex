defmodule TymeslotWeb.AuthLive.VerificationEvents do
  @moduledoc """
  Resending the verification email.

  ## The cooldown starts on every click

  The countdown is started before anything else happens, and regardless of how
  the resend turns out. Only starting it on success would leave the button live
  while a rate-limited or errored request is in flight, which is exactly when it
  gets clicked again. Server-side rate limiting remains the real boundary; this
  is the UX guard in front of it.

  A click arriving while the countdown is still running is dropped rather than
  restarting it: the button is disabled client-side, but a fast double-click can
  deliver a second event before the DOM patch lands, and handling it would spawn
  a second timer chain that drains the countdown at twice the rate.

  ## Only a session-bound account is ever sent anything

  The resend goes to the unverified user bound to this session (by a sign-in
  at the account's provider, or by this process at sign-up), never to an
  address typed into a form. Every outcome, sent, unknown, already verified or
  over the account's own allowance, reads "Verification email sent!", so the
  button cannot be used to learn whether an address has an account. The one
  exception is a visitor whose screen already says that no email went out: they
  proved the account is theirs at its provider, so they are told how the resend
  went, too, and sent to sign in once the account is verified.

  ## With nothing bound, the answer depends only on the session

  A direct visit, or a reload after a password sign-up, binds no account and
  follows no sign-up. The resend then sends the visitor to sign in: a password
  sign-in to an unverified account sends it a new link, and a provider's binds
  it here. A sign-up answered in this process (see below) keeps the "sent"
  reply instead, since it has to match a genuine one. A social sign-up waiting
  for its emailed link has no resend button at all (see
  `TymeslotWeb.Registration.VerifyEmailComponent`).

  ## A sign-up outlasts the session it was made in front of

  The session may still remember an account or a social sign-up from before a
  password sign-up, and this process cannot write it. A sign-up therefore
  leads to `?signed_up=1`, whatever its outcome, and `note_signed_up/2` sets
  aside what the session remembers when that address is reloaded.

  ## The screen follows the resend, across a reload too

  The session may say that no email went out when the visitor arrived
  (`TymeslotWeb.UserAuth.put_unverified_user/3`), and the screen then says so.
  Once a resend answers "sent" the screen goes back to its usual text. This
  process cannot write the session, so the address carries `?resent=1` from
  then on, and `note_resent/2` reads it. It replaces the address without it in
  the history, or Back would lead to one that denies the email on a reload.

  ## Decoyed and duplicate signups have nothing to resend

  A signup caught by the honeypot or the headless browser check, or one for an
  address that already had an account, bound no user, so there is no email to
  send. It still has to *look* identical, down to the rate limiting, or the
  difference in behaviour is itself the tell.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb, :verified_routes

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [push_patch: 2, put_flash: 3]

  alias Tymeslot.Auth
  alias TymeslotWeb.Helpers.ClientIP

  @typedoc "A LiveView `handle_event/3` return value."
  @type reply :: {:noreply, Phoenix.LiveView.Socket.t()}

  # How long the button stays disabled after a click, with a live countdown.
  # The test suite stretches the tick so the real timer never fires mid-test;
  # tests advance the countdown by sending the tick message themselves.
  @cooldown_seconds 60
  @tick_ms Application.compile_env(:tymeslot, :verification_resend_tick_ms, 1_000)

  @doc """
  Resends the verification email, starting the cooldown either way.
  """
  @spec resend(Phoenix.LiveView.Socket.t()) :: reply()
  def resend(socket) do
    if bound_email(socket) || socket.assigns[:signed_up_here] do
      do_resend(socket)
    else
      {:noreply, sign_in_first(socket)}
    end
  end

  # No account is bound and this process answered no sign-up. That is all the
  # answer depends on, so it names no account and claims no email; signing in
  # sends an unverified account a new link.
  defp sign_in_first(socket) do
    socket
    |> put_flash(:info, dgettext("auth", "Sign in to receive a new verification link."))
    |> push_patch(to: ~p"/auth/login")
  end

  defp do_resend(socket) do
    socket = start_cooldown(socket)

    case attempt(socket) do
      :sent -> {:noreply, socket |> put_flash(:info, sent_message()) |> show_sent()}
      {:refused, message} -> {:noreply, put_flash(socket, :error, message)}
      :already_verified -> {:noreply, to_verified_login(socket)}
    end
  end

  # Verified since the screen opened, by the link of an earlier email.
  defp to_verified_login(socket) do
    socket
    |> put_flash(
      :info,
      dgettext("auth", "Your email has been successfully verified! Please log in to continue.")
    )
    |> push_patch(to: ~p"/auth/login")
  end

  defp show_sent(%{assigns: %{verification_email_sent: false}} = socket),
    do: push_patch(socket, to: ~p"/auth/verify-email?resent=1", replace: true)

  defp show_sent(socket), do: socket

  @doc """
  Shows the usual "we've sent you an email" text again when the address says a
  resend went through.
  """
  @spec note_resent(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def note_resent(socket, %{"resent" => "1"}), do: assign(socket, :verification_email_sent, true)
  def note_resent(socket, _params), do: socket

  @doc """
  Sets aside what the session remembers from before a sign-up when the address
  says one was made since (see the moduledoc). The process that answered the
  sign-up holds its own account by then, and keeps it.
  """
  @spec note_signed_up(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def note_signed_up(%{assigns: %{signed_up_here: true}} = socket, _params), do: socket

  def note_signed_up(socket, %{"signed_up" => "1"}),
    do: assign(socket, unverified_user: nil, emailed_signup: nil, verification_email_sent: true)

  def note_signed_up(socket, _params), do: socket

  @doc """
  Advances the countdown by one second, rescheduling itself until it runs out.
  """
  @spec tick(Phoenix.LiveView.Socket.t()) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def tick(socket) do
    case socket.assigns.resend_cooldown - 1 do
      remaining when remaining > 0 ->
        schedule_tick()
        {:noreply, assign(socket, :resend_cooldown, remaining)}

      _elapsed ->
        {:noreply, assign(socket, :resend_cooldown, 0)}
    end
  end

  @doc """
  Whether a cooldown is currently running, and the click should be ignored.
  """
  @spec cooling_down?(Phoenix.LiveView.Socket.t()) :: boolean()
  def cooling_down?(%{assigns: %{resend_cooldown: remaining}}) when is_integer(remaining),
    do: remaining > 0

  def cooling_down?(_socket), do: false

  # The only address a resend ever goes to is the session-bound unverified
  # user's: one signed in to at its provider, or that this very process just
  # created at sign-up. Nothing typed into a form reaches here, and with
  # no bound user the domain still charges the address bucket and answers as
  # if an email went out, so the reply cannot tell anyone which case applied.
  defp attempt(socket) do
    opts =
      [
        honeypot: socket.assigns[:honeypot_signup] == true,
        browser: socket.assigns.signup_browser,
        tell_outcome: not socket.assigns.verification_email_sent
      ] ++ ClientIP.request_opts(socket)

    case Auth.resend_verification_email(bound_email(socket), opts) do
      :ok -> :sent
      {:error, :rate_limited, message} -> {:refused, message}
      {:error, :not_sent} -> {:refused, not_sent_message()}
      {:error, :already_verified} -> :already_verified
    end
  end

  defp bound_email(%{assigns: %{unverified_user: %{email: email}}}) when is_binary(email),
    do: email

  defp bound_email(_socket), do: nil

  defp start_cooldown(socket) do
    schedule_tick()
    assign(socket, :resend_cooldown, @cooldown_seconds)
  end

  defp schedule_tick, do: Process.send_after(self(), :resend_cooldown_tick, @tick_ms)

  # The words of the screen that says no email went out (`VerifyEmailComponent`).
  defp not_sent_message do
    dgettext(
      "auth",
      "We couldn't send you a verification email just now. Please try again later."
    )
  end

  defp sent_message,
    do: dgettext("auth", "Verification email sent! Please check your inbox.")
end
