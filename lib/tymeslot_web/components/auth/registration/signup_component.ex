defmodule TymeslotWeb.Registration.SignupComponent do
  @moduledoc """
  User registration signup component.

  Provides the signup form UI with email/password registration
  and OAuth provider options.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext
  import TymeslotWeb.Shared.Auth.LayoutComponents
  import TymeslotWeb.Shared.Auth.FormComponents
  import TymeslotWeb.Shared.Auth.ButtonComponents
  import TymeslotWeb.Shared.SocialAuthButtons
  import TymeslotWeb.Shared.PasswordToggleButtonComponent
  use TymeslotWeb.Components.CoreComponents

  alias Tymeslot.AppEnv
  alias TymeslotWeb.Live.Shared.FormValidationHelpers
  alias TymeslotWeb.Themes.Shared.SecurityFields

  @doc """
  Renders the signup page with animated background and form.
  """
  @spec auth_signup(map()) :: Phoenix.LiveView.Rendered.t()
  def auth_signup(assigns) do
    assigns =
      assigns
      |> Map.put_new(:errors, %{})
      |> Map.put_new(:loading, false)

    ~H"""
    <.auth_card_layout
      title={dgettext("auth", "Join Tymeslot")}
      subtitle={
        dgettext("auth", "Start scheduling your meetings with ease. Zero friction, total control.")
      }
    >
      <:form>
        <.auth_form
          id="signup-form"
          novalidate
          phx-submit="submit_signup"
          loading={@loading}
          csrf_token={@csrf_token}
          rest={SecurityFields.captcha_form_attrs(:signup, "signup_form", "user")}
        >
          <.honeypot_field id="signup-feedback" param_root="user" />
          <div class="space-y-4 sm:space-y-5 mb-2">
            <.input
              name="user[email]"
              type="email"
              label={dgettext("auth", "Email Address")}
              errors={FormValidationHelpers.field_errors(@errors, :email)}
              value={Map.get(@form_data, :email, "")}
              phx-change="validate_signup"
              phx-debounce="blur"
              icon="hero-envelope"
              required
              autofocus
            />
            <div
              id="signup-password-toggle-container"
              data-password-container
              phx-hook="PasswordToggle"
            >
              <.input
                id="password-input"
                name="user[password]"
                type="password"
                label={dgettext("auth", "Password")}
                placeholder={dgettext("auth", "Create a password")}
                required
                aria-describedby="password-requirements"
                errors={FormValidationHelpers.field_errors(@errors, :password)}
                icon="hero-lock-closed"
              >
                <:trailing_icon>
                  <.password_toggle_button id="password-toggle" />
                </:trailing_icon>
              </.input>
              <.password_requirements />
            </div>
            <%= if AppEnv.get_env(:tymeslot, :enforce_legal_agreements, false) do %>
              <.terms_checkbox name="user[terms_accepted]" style={:simple} />
            <% end %>
          </div>

          <%= if Map.get(@errors, :general) do %>
            <div class="mt-4 p-3 bg-red-50 border border-red-200 rounded-md">
              <p class="text-sm text-red-600">{@errors.general}</p>
            </div>
          <% end %>

          <SecurityFields.captcha_field form={:signup} id_prefix="signup" param_root="user" />
          <SecurityFields.captcha_notice form={:signup} />

          <.auth_button
            type="submit"
            class={if @loading, do: "opacity-50 cursor-not-allowed", else: ""}
          >
            <%= if @loading do %>
              <.spinner class="-ml-1 mr-3 h-5 w-5 text-white" />
              {dgettext("auth", "Signing up...")}
            <% else %>
              {dgettext("auth", "Sign up")}
            <% end %>
          </.auth_button>
        </.auth_form>
      </:form>
      <:social>
        <.social_auth_buttons />
      </:social>
      <:footer>
        <.auth_footer
          prompt={dgettext("auth", "Already have an account?")}
          phx-click="navigate_to"
          phx-value-to="login"
          link_text={dgettext("auth", "Log in")}
        />
      </:footer>
    </.auth_card_layout>
    """
  end
end
