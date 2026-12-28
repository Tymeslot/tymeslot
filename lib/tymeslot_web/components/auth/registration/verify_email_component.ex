defmodule TymeslotWeb.Registration.VerifyEmailComponent do
  @moduledoc """
  Email verification component.

  Provides the UI for email verification prompts and
  resend functionality during the registration process.

  A social sign-up with a typed address has no account to resend for: the
  link is what creates it. It is offered its provider's sign-in again
  instead, which leads back to the form and sends a new link, or, once that
  provider is switched off, only the sign-up form.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext
  import TymeslotWeb.Shared.Auth.LayoutComponents

  alias Tymeslot.Auth
  alias Tymeslot.Auth.OAuth.Providers

  @doc """
  Renders the verify email page using shared auth components.

  "Start again" shows whatever brought the visitor here, a real sign-up, a
  decoyed one or a sign-in: a link only the decoy had would tell a bot it was
  caught. It is left out only where sign-up is closed, and for a social
  sign-up, which starts again with its provider.
  """
  @spec verify_email_page(map()) :: Phoenix.LiveView.Rendered.t()
  def verify_email_page(assigns) do
    assigns = assign(assigns, :start_again_with, start_again_with(assigns[:emailed_signup]))

    ~H"""
    <.auth_card_layout title={dgettext("auth", "Verify Your Email")}>
      <:heading>
        <h2 class="text-xl font-bold text-tymeslot-900 mb-6 tracking-tight text-center">
          {dgettext("auth", "Almost There!")}
        </h2>
      </:heading>

      <:form>
        <.email_verification_message
          sent={@verification_email_sent}
          email={get_in(assigns, [:form_data, :email]) || get_in(assigns, [:unverified_user, :email])}
        />
        <div
          :if={!@start_again_with && Auth.check_password_flow(:signup) == :ok}
          class="text-center"
        >
          <button
            type="button"
            phx-click="navigate_to"
            phx-value-to="signup"
            class="btn-link bg-transparent pointer-coarse:inline-flex pointer-coarse:items-center pointer-coarse:min-h-11"
            data-testid="start-signup-again"
          >
            {dgettext("auth", "Wrong address? Start again")}
          </button>
        </div>
        <div class="mt-6 sm:mt-8 space-y-4">
          <a
            :if={@start_again_with}
            href={~p"/auth/#{@start_again_with.slug}"}
            class="btn-primary block w-full text-center py-3.5 text-base"
            data-testid="start-social-signup-again"
            data-tymeslot-suppress-lv-disconnect="oauth"
          >
            {dgettext("auth", "Start again with %{provider}", provider: @start_again_with.name)}
          </a>
          <.resend_verification_button
            :if={!assigns[:emailed_signup]}
            cooldown={assigns[:resend_cooldown] || 0}
          />
          <div class="relative py-2">
            <div class="absolute inset-0 flex items-center" aria-hidden="true">
              <div class="w-full border-t border-tymeslot-100"></div>
            </div>
            <div class="relative flex justify-center text-token-2xs font-black uppercase tracking-[0.2em]">
              <span class="bg-transparent px-4 text-tymeslot-400">{dgettext("auth", "or")}</span>
            </div>
          </div>
          <button
            type="button"
            phx-click="navigate_to"
            phx-value-to="login"
            class="btn-secondary w-full py-3.5 text-base"
          >
            {dgettext("auth", "Back to Login")}
          </button>
        </div>
      </:form>
    </.auth_card_layout>
    """
  end

  # `nil` too when the provider has been switched off since.
  defp start_again_with(nil), do: nil

  defp start_again_with(%{provider: slug}),
    do: Enum.find(Providers.enabled(), &(&1.slug == slug))

  attr :email, :string, default: nil
  attr :sent, :boolean, required: true, doc: "whether an email went out, whoever asked for it"

  defp email_verification_message(%{sent: false} = assigns) do
    ~H"""
    <div class="text-center mb-8" data-testid="verification-email-not-sent">
      <p class="text-base text-tymeslot-600 font-medium max-w-md mx-auto leading-relaxed">
        {dgettext(
          "auth",
          "We couldn't send you a verification email just now. Please try again later."
        )}
      </p>
    </div>
    """
  end

  defp email_verification_message(assigns) do
    ~H"""
    <div class="text-center mb-8">
      <p class="text-base text-tymeslot-600 font-medium max-w-md mx-auto leading-relaxed">
        {dgettext(
          "auth",
          "We've just sent you a verification email! Please click the link in the email to confirm your address and finish setting up your account."
        )}
      </p>
      <%= if @email do %>
        <div class="mt-6 p-4 bg-tymeslot-50/50 border-2 border-tymeslot-100/50 rounded-2xl inline-block">
          <p class="text-token-2xs font-black text-tymeslot-500 uppercase tracking-widest mb-1">
            {dgettext("auth", "Sent to")}
          </p>
          <p class="text-tymeslot-900 font-bold text-base">{@email}</p>
        </div>
      <% end %>
    </div>
    """
  end

  defp resend_verification_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="resend_verification"
      disabled={@cooldown > 0}
      class="btn-primary w-full py-3.5 text-base"
    >
      <%= if @cooldown > 0 do %>
        {dngettext(
          "auth",
          "Resend available in %{count}s",
          "Resend available in %{count}s",
          @cooldown
        )}
      <% else %>
        <.icon name="hero-arrow-path" class="w-5 h-5 mr-2 inline-block" />
        {dgettext("auth", "Resend Verification Email")}
      <% end %>
    </button>
    """
  end
end
