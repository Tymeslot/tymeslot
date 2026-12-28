defmodule TymeslotWeb.AdminLive.Formatters do
  @moduledoc """
  Pure formatting helpers shared across the admin tabs.

  Centralised here so labels and value rendering stay consistent between the
  overview, settings, and users tabs.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AppSettings.Choices
  alias Tymeslot.Captcha
  alias Tymeslot.Captcha.Altcha
  alias Tymeslot.Locales
  alias TymeslotWeb.Endpoint

  @doc "Human-readable label for an `AppSettings` key."
  @spec humanise(atom()) :: String.t()
  def humanise(:registration_enabled), do: dgettext("dashboard_admin", "Registration enabled")
  def humanise(:password_auth_enabled), do: dgettext("dashboard_admin", "Password authentication")
  def humanise(:google_auth_enabled), do: dgettext("dashboard_admin", "Google login")
  def humanise(:github_auth_enabled), do: dgettext("dashboard_admin", "GitHub login")
  def humanise(:oauth_auth_enabled), do: dgettext("dashboard_admin", "Generic OIDC login")

  def humanise(:captcha_provider), do: dgettext("dashboard_admin", "Bot check")
  def humanise(:altcha_difficulty), do: dgettext("dashboard_admin", "ALTCHA difficulty")

  def humanise(:captcha_signup_enabled),
    do: dgettext("dashboard_admin", "Bot protection on signup")

  def humanise(:captcha_booking_enabled),
    do: dgettext("dashboard_admin", "Bot protection on booking forms")

  def humanise(:recaptcha_signup_min_score), do: dgettext("dashboard_admin", "Signup min score")
  def humanise(:recaptcha_booking_min_score), do: dgettext("dashboard_admin", "Booking min score")
  def humanise(:admin_alerts_enabled), do: dgettext("dashboard_admin", "Admin alerts")
  def humanise(:admin_alert_email), do: dgettext("dashboard_admin", "Admin alert recipient")
  def humanise(:meeting_payments_enabled), do: dgettext("dashboard_admin", "Meeting payments")

  def humanise(:custom_sender_enabled),
    do: dgettext("dashboard_admin", "Let users send booking emails from their own email server")

  def humanise(:custom_sender_google_enabled),
    do: dgettext("dashboard_admin", "Let users send through their Google account")

  def humanise(:custom_sender_microsoft_enabled),
    do: dgettext("dashboard_admin", "Let users send through their Microsoft account")

  def humanise(:booking_analytics_enabled), do: dgettext("dashboard_admin", "Booking analytics")
  def humanise(:email_brand_accent), do: dgettext("dashboard_admin", "Email accent colour")
  def humanise(:email_brand_name), do: dgettext("dashboard_admin", "Email brand name")
  def humanise(:email_logo_path), do: dgettext("dashboard_admin", "Email logo")

  def humanise(:admin_default_locale),
    do: dgettext("dashboard_admin", "Dashboard fallback language")

  def humanise(:booking_default_locale),
    do: dgettext("dashboard_admin", "Booking page fallback language")

  def humanise(:booking_address_form),
    do: dgettext("dashboard_admin", "How guests are addressed")

  def humanise(key),
    do: key |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()

  @doc """
  Confirmation shown after an admin switches a boolean setting on or off.

  Each key has its own whole sentence rather than a label slotted into an
  "enabled"/"disabled" frame: a label such as "Registration enabled" reads
  as nonsense inside that frame, and the participle cannot agree with the
  label in languages that inflect. A boolean key without its own pair
  raises, and the formatters test fails for it first.
  """
  @spec toggled(atom(), boolean()) :: String.t()
  def toggled(:registration_enabled, true),
    do: dgettext("dashboard_admin", "Registration turned on.")

  def toggled(:registration_enabled, false),
    do: dgettext("dashboard_admin", "Registration turned off.")

  def toggled(:password_auth_enabled, true),
    do: dgettext("dashboard_admin", "Password authentication turned on.")

  def toggled(:password_auth_enabled, false),
    do: dgettext("dashboard_admin", "Password authentication turned off.")

  def toggled(:google_auth_enabled, true),
    do: dgettext("dashboard_admin", "Google login turned on.")

  def toggled(:google_auth_enabled, false),
    do: dgettext("dashboard_admin", "Google login turned off.")

  def toggled(:github_auth_enabled, true),
    do: dgettext("dashboard_admin", "GitHub login turned on.")

  def toggled(:github_auth_enabled, false),
    do: dgettext("dashboard_admin", "GitHub login turned off.")

  def toggled(:oauth_auth_enabled, true),
    do: dgettext("dashboard_admin", "Generic OIDC login turned on.")

  def toggled(:oauth_auth_enabled, false),
    do: dgettext("dashboard_admin", "Generic OIDC login turned off.")

  def toggled(:captcha_signup_enabled, true),
    do: dgettext("dashboard_admin", "Bot protection on signup turned on.")

  def toggled(:captcha_signup_enabled, false),
    do: dgettext("dashboard_admin", "Bot protection on signup turned off.")

  def toggled(:captcha_booking_enabled, true),
    do: dgettext("dashboard_admin", "Bot protection on booking forms turned on.")

  def toggled(:captcha_booking_enabled, false),
    do: dgettext("dashboard_admin", "Bot protection on booking forms turned off.")

  def toggled(:admin_alerts_enabled, true),
    do: dgettext("dashboard_admin", "Admin alerts turned on.")

  def toggled(:admin_alerts_enabled, false),
    do: dgettext("dashboard_admin", "Admin alerts turned off.")

  def toggled(:meeting_payments_enabled, true),
    do: dgettext("dashboard_admin", "Meeting payments turned on.")

  def toggled(:meeting_payments_enabled, false),
    do: dgettext("dashboard_admin", "Meeting payments turned off.")

  def toggled(:custom_sender_enabled, true),
    do:
      dgettext(
        "dashboard_admin",
        "Users can now send booking emails from their own email server."
      )

  def toggled(:custom_sender_enabled, false),
    do:
      dgettext(
        "dashboard_admin",
        "Users can no longer send booking emails from their own email server."
      )

  def toggled(:custom_sender_google_enabled, true),
    do: dgettext("dashboard_admin", "Users can now connect a Google account for sending.")

  def toggled(:custom_sender_google_enabled, false),
    do: dgettext("dashboard_admin", "Users can no longer send through a Google account.")

  def toggled(:custom_sender_microsoft_enabled, true),
    do: dgettext("dashboard_admin", "Users can now connect a Microsoft account for sending.")

  def toggled(:custom_sender_microsoft_enabled, false),
    do: dgettext("dashboard_admin", "Users can no longer send through a Microsoft account.")

  def toggled(:booking_analytics_enabled, true),
    do: dgettext("dashboard_admin", "Booking analytics turned on.")

  def toggled(:booking_analytics_enabled, false),
    do: dgettext("dashboard_admin", "Booking analytics turned off.")

  @doc """
  Confirmation shown after an admin saves a setting that is not a boolean:
  its label in an "updated" frame, or a sentence of its own where the label is
  not a noun phrase that fits one.
  """
  @spec updated(atom()) :: String.t()
  def updated(:booking_address_form),
    do: dgettext("dashboard_admin", "Form of address updated.")

  def updated(key), do: dgettext("dashboard_admin", "%{name} updated.", name: humanise(key))

  @doc """
  Short, human-readable description of what a setting controls. Shown
  beneath the setting name on the admin settings page.

  The recommended value is rendered separately by `recommended/1` so the
  UI can give it its own visual treatment.
  """
  @spec describe(atom()) :: String.t()
  def describe(:registration_enabled) do
    dgettext(
      "dashboard_admin",
      "Allow new users to sign up via the public registration page. Disable for a private install where admins create accounts manually."
    )
  end

  def describe(:password_auth_enabled) do
    dgettext(
      "dashboard_admin",
      "Allow log-in with email and password. When disabled, users can only authenticate through configured OAuth providers."
    )
  end

  def describe(:google_auth_enabled) do
    dgettext(
      "dashboard_admin",
      "Show the \"Continue with Google\" button on login and signup. Requires GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET to be set in the environment."
    )
  end

  def describe(:github_auth_enabled) do
    dgettext(
      "dashboard_admin",
      "Show the \"Continue with GitHub\" button on login and signup. Requires GITHUB_CLIENT_ID and GITHUB_CLIENT_SECRET to be set in the environment."
    )
  end

  def describe(:oauth_auth_enabled) do
    dgettext(
      "dashboard_admin",
      "Enable generic OAuth 2.0 / OIDC single sign-on (Keycloak, Authentik, Lemonldap, etc.). Requires the OAUTH_* environment variables to be set."
    )
  end

  def describe(:captcha_provider) do
    dgettext(
      "dashboard_admin",
      "Which check protects the forms switched on below. ALTCHA runs a short proof-of-work in the visitor's browser and contacts no third party. reCAPTCHA needs RECAPTCHA_SITE_KEY and RECAPTCHA_SECRET_KEY and loads Google's script."
    )
  end

  def describe(:altcha_difficulty) do
    dgettext(
      "dashboard_admin",
      "How much work a visitor's browser does before a form is sent. Higher stops more automated submissions but takes longer: on a budget phone, about a second for Low, a second or two for Standard, and a few seconds for High."
    )
  end

  def describe(:captcha_signup_enabled) do
    dgettext(
      "dashboard_admin",
      "Ask visitors to pass the bot check chosen above before the public signup form is accepted."
    )
  end

  def describe(:captcha_booking_enabled) do
    dgettext(
      "dashboard_admin",
      "Ask visitors to pass the bot check chosen above before a public booking form is accepted."
    )
  end

  def describe(:recaptcha_signup_min_score) do
    dgettext(
      "dashboard_admin",
      "Minimum reCAPTCHA v3 score (0.0–1.0) required to accept a signup. Lower values are more permissive; 0.3 is the default and matches Google's recommendation for forms with low abuse risk."
    )
  end

  def describe(:recaptcha_booking_min_score) do
    dgettext(
      "dashboard_admin",
      "Minimum reCAPTCHA v3 score (0.0–1.0) required to accept a booking. Lower values are more permissive; 0.3 is the default and matches Google's recommendation for forms with low abuse risk."
    )
  end

  def describe(:admin_alerts_enabled) do
    dgettext(
      "dashboard_admin",
      "Email operational alerts (webhook failures, integration health issues, background job errors) to the admin alert recipient. Requires a recipient address to be set below."
    )
  end

  def describe(:admin_alert_email) do
    dgettext(
      "dashboard_admin",
      "Email address that receives admin alerts when the toggle above is enabled. Leave blank to send no alert emails."
    )
  end

  def describe(:meeting_payments_enabled) do
    dgettext(
      "dashboard_admin",
      "Let hosts on this instance take payment from bookers via Stripe Connect. Requires STRIPE_SECRET_KEY and STRIPE_CONNECT_WEBHOOK_SECRET to be set in the environment: without them the toggle stays locked. Hosts connect their Stripe account with STRIPE_CONNECT_CLIENT_ID: without it, hosts who are already connected keep taking payments, but no new host can connect, and a host who disconnects keeps Tymeslot's access to their Stripe account until it is set."
    )
  end

  def describe(:custom_sender_enabled) do
    dgettext(
      "dashboard_admin",
      "Users can connect their own SMTP server for booking, poll and calendar emails. Off hides the option entirely."
    )
  end

  def describe(:custom_sender_google_enabled) do
    dgettext(
      "dashboard_admin",
      "Users can connect a Gmail or Google Workspace account instead of entering SMTP details. Uses the Google app set up for calendars, which first needs the Gmail API, the gmail.send permission and the redirect address /auth/google/sending/callback. Until Google has verified the app for that permission, people outside your organisation see a warning before they can connect. Without the app configured, users are not offered it."
    )
  end

  def describe(:custom_sender_microsoft_enabled) do
    dgettext(
      "dashboard_admin",
      "Users can connect an Outlook.com or Microsoft 365 account instead of entering SMTP details. Uses the Microsoft app set up for calendars, which first needs the Mail.Send permission and the redirect address /auth/outlook/sending/callback. Without the app configured, users are not offered it."
    )
  end

  def describe(:booking_analytics_enabled) do
    dgettext(
      "dashboard_admin",
      "Collect privacy-friendly analytics for booking pages on this instance: page views, traffic source (UTM/referrer), and conversion. Counts unique visitors with a daily-rotating, cookieless fingerprint - no raw IP is stored. Off by default; review your privacy policy before enabling."
    )
  end

  def describe(:email_brand_accent) do
    dgettext(
      "dashboard_admin",
      "Accent colour used across transactional emails: buttons, links, the confirmation banner, and badge backgrounds. The darker and lighter shades of the family are derived from it. Amber and red are not affected - they signal \"needs attention\" and \"cancelled\", and recolouring them would make a cancellation read as a confirmation. When a host picks a custom colour for their booking page, their booking emails use that colour instead. Leave blank for the stock turquoise."
    )
  end

  def describe(:email_brand_name) do
    dgettext(
      "dashboard_admin",
      "Name shown in the inbox preview line, the logo's alt text, and the email title. Does not change the sender name - set EMAIL_FROM_NAME for that. Leave blank to use \"Tymeslot\"."
    )
  end

  def describe(:email_logo_path) do
    dgettext(
      "dashboard_admin",
      "Logo shown at the top of every transactional email. Converted to a PNG in your browser before upload and attached inline, so it renders even in clients that block remote images. SVG, PNG, JPEG, and WebP sources are all accepted."
    )
  end

  def describe(:admin_default_locale) do
    dgettext(
      "dashboard_admin",
      "Language the dashboard, account pages, and account emails fall back to. Detection still comes first: a signed-in user's own language setting and the browser's Accept-Language header both win, and this is only what resolves when neither offers a language this install supports. Left unset it resolves to %{language}, this install's configured default.",
      language: default_locale_name()
    )
  end

  def describe(:booking_default_locale) do
    dgettext(
      "dashboard_admin",
      "Language public booking pages fall back to, along with booking emails and calendar invites for an attendee whose language is unknown. Detection still comes first: a visitor whose browser asks for a language this install supports gets that language regardless of this setting. Left unset it resolves to %{language}, this install's configured default.",
      language: default_locale_name()
    )
  end

  def describe(:booking_address_form) do
    dgettext(
      "dashboard_admin",
      "How guests are addressed on booking pages and in booking emails, in languages with a formal and an informal form. Hosts can choose their own."
    )
  end

  def describe(_other), do: ""

  @doc """
  `describe/1` followed by what the setting's current value adds to it.
  Takes the setting's entry from `AppSettings.effective_values/0` (or `nil`
  for a row without one), so a row rendering it is redrawn whenever a save
  changes that entry.

  The provider row names its computed default and why while the built-in
  default is the value's source: no env pin, admin override or config sets it.
  """
  @spec describe(atom(), map() | nil) :: String.t()
  def describe(:captcha_provider = key, %{source: :default}),
    do: describe(key) <> " " <> provider_default_note(Captcha.default_reason())

  def describe(key, _effective), do: describe(key)

  defp provider_default_note(:recaptcha_keys_present),
    do: dgettext("dashboard_admin", "Default: reCAPTCHA, because reCAPTCHA keys are set.")

  defp provider_default_note(:legacy_toggle_without_keys),
    do:
      dgettext(
        "dashboard_admin",
        "Default: Off, because a deprecated RECAPTCHA_*_ENABLED variable turns a check on but no reCAPTCHA keys are set, so no check ran before the upgrade. Choose ALTCHA here, or set CAPTCHA_PROVIDER=altcha, to protect your forms."
      )

  defp provider_default_note(:no_recaptcha_keys),
    do: dgettext("dashboard_admin", "Default: ALTCHA, because no reCAPTCHA keys are set.")

  @doc """
  A warning about the setting's current value, shown beneath its description,
  or `nil` when there is nothing to warn about. Takes the setting's entry from
  `AppSettings.effective_values/0`.
  """
  @spec warning(atom(), map()) :: String.t() | nil
  def warning(:captcha_provider, %{value: "recaptcha"}) do
    if Captcha.recaptcha_keys_present?(),
      do: nil,
      else:
        dgettext(
          "dashboard_admin",
          "RECAPTCHA_SITE_KEY or RECAPTCHA_SECRET_KEY is not set, so no reCAPTCHA check runs and every form is accepted without one. Set both keys, or choose ALTCHA."
        )
  end

  def warning(:captcha_provider, %{value: "altcha"}) do
    if Altcha.secure_origin?(Endpoint.url()),
      do: nil,
      else:
        dgettext(
          "dashboard_admin",
          "This instance's public address starts with http://, and ALTCHA only runs on pages served over HTTPS, so visitors cannot send any form it protects. Serve Tymeslot over HTTPS and set URL_SCHEME=https, or choose another bot check."
        )
  end

  def warning(_key, _effective), do: nil

  @doc """
  The options of a `:choice` setting, as `{value, label}` pairs in the order
  the control shows them. The values are the ones the setting accepts.
  """
  @spec choices(atom()) :: [{String.t(), String.t()}]
  def choices(:captcha_provider),
    do: Enum.map(Choices.captcha_providers(), &{&1, choice_label(:captcha_provider, &1)})

  def choices(:altcha_difficulty),
    do: Enum.map(Choices.altcha_difficulties(), &{&1, choice_label(:altcha_difficulty, &1)})

  def choices(:booking_address_form),
    do: Enum.map(Choices.address_forms(), &{&1, choice_label(:booking_address_form, &1)})

  defp choice_label(:captcha_provider, "none"), do: dgettext("dashboard_admin", "Off")
  defp choice_label(:captcha_provider, "recaptcha"), do: "reCAPTCHA"
  defp choice_label(:captcha_provider, "altcha"), do: "ALTCHA"
  defp choice_label(:altcha_difficulty, "low"), do: dgettext("dashboard_admin", "Low")
  defp choice_label(:altcha_difficulty, "standard"), do: dgettext("dashboard_admin", "Standard")
  defp choice_label(:altcha_difficulty, "high"), do: dgettext("dashboard_admin", "High")

  defp choice_label(:booking_address_form, "usual"),
    do: dgettext("dashboard_admin", "Usual for each language")

  defp choice_label(:booking_address_form, "informal"),
    do: dgettext("dashboard_admin", "Informal")

  defp choice_label(:booking_address_form, "formal"), do: dgettext("dashboard_admin", "Formal")

  @doc """
  The recommended value for a setting, or `nil` if there is no recommendation.
  Rendered as a separate chip beneath the description.
  """
  @spec recommended(atom()) :: term() | nil
  def recommended(:registration_enabled), do: true
  def recommended(:password_auth_enabled), do: true
  def recommended(_other), do: nil

  @doc "Human-readable label for a recommended boolean value."
  @spec recommended_label(boolean()) :: String.t()
  def recommended_label(true), do: dgettext("dashboard_admin", "Enabled")
  def recommended_label(false), do: dgettext("dashboard_admin", "Disabled")

  @doc """
  Label for the "no override" option: the locale a cleared setting actually
  falls back to, named rather than described.

  Not called "Automatic", because detection runs either way - that word would
  describe the whole resolution chain rather than this one option in it. And
  not left as a bare "instance default": that value comes from `:locales` in
  the application config, so it is neither visible nor changeable from this
  page, and naming it is the only way the option means anything to an admin.
  """
  @spec unset_locale_label() :: String.t()
  def unset_locale_label do
    dgettext("dashboard_admin", "Install default (%{language})", language: default_locale_name())
  end

  defp default_locale_name do
    code = Locales.default_locale()

    case Enum.find(Locales.supported(:admin), &(&1.code == code)) do
      %{name: name} -> name
      nil -> code
    end
  end

  @doc """
  Categorises a setting key so the UI knows which control to render.

    * `:boolean` — two-state Enabled/Disabled toggle (existing pattern).
    * `:score` — numeric input bounded 0.0–1.0 (reCAPTCHA thresholds).
    * `:email` — text input with email validation.
    * `:colour` — hex colour input with a native swatch picker.
    * `:text` — free-text input.
    * `:logo` — image upload with a preview and a remove action.
    * `:locale` — select over the supported languages, with a blank option
      meaning "no override".
    * `:choice` — one of a short list of strings (`choices/1`), as a
      segmented control.
  """
  @spec kind(atom()) ::
          :boolean | :score | :email | :colour | :text | :logo | :locale | :choice
  def kind(:recaptcha_signup_min_score), do: :score
  def kind(:recaptcha_booking_min_score), do: :score
  def kind(:admin_alert_email), do: :email
  def kind(:email_brand_accent), do: :colour
  def kind(:email_brand_name), do: :text
  def kind(:email_logo_path), do: :logo
  def kind(:captcha_provider), do: :choice
  def kind(:altcha_difficulty), do: :choice
  def kind(:admin_default_locale), do: :locale
  def kind(:booking_default_locale), do: :locale
  def kind(:booking_address_form), do: :choice
  def kind(_other), do: :boolean

  @doc """
  Section heading a setting row belongs under. Used to group the settings
  page into Authentication / Bot protection / Admin alerts blocks.
  """
  @spec section(atom()) ::
          :authentication
          | :bot_protection
          | :payments
          | :analytics
          | :admin_alerts
          | :email_branding
          | :custom_sender
          | :localisation
  def section(:registration_enabled), do: :authentication
  def section(:password_auth_enabled), do: :authentication
  def section(:google_auth_enabled), do: :authentication
  def section(:github_auth_enabled), do: :authentication
  def section(:oauth_auth_enabled), do: :authentication
  def section(:captcha_provider), do: :bot_protection
  def section(:captcha_signup_enabled), do: :bot_protection
  def section(:captcha_booking_enabled), do: :bot_protection
  def section(:altcha_difficulty), do: :bot_protection
  def section(:recaptcha_signup_min_score), do: :bot_protection
  def section(:recaptcha_booking_min_score), do: :bot_protection
  def section(:meeting_payments_enabled), do: :payments
  def section(:booking_analytics_enabled), do: :analytics
  def section(:admin_alerts_enabled), do: :admin_alerts
  def section(:admin_alert_email), do: :admin_alerts
  def section(:email_brand_accent), do: :email_branding
  def section(:email_brand_name), do: :email_branding
  def section(:email_logo_path), do: :email_branding
  def section(:custom_sender_enabled), do: :custom_sender
  def section(:custom_sender_google_enabled), do: :custom_sender
  def section(:custom_sender_microsoft_enabled), do: :custom_sender
  def section(:admin_default_locale), do: :localisation
  def section(:booking_default_locale), do: :localisation
  def section(:booking_address_form), do: :localisation

  @doc "Human-readable label for a section."
  @spec section_label(atom()) :: String.t()
  def section_label(:authentication), do: dgettext("dashboard_admin", "Authentication")
  def section_label(:bot_protection), do: dgettext("dashboard_admin", "Bot protection")
  def section_label(:payments), do: dgettext("dashboard_admin", "Payments")
  def section_label(:analytics), do: dgettext("dashboard_admin", "Analytics")
  def section_label(:admin_alerts), do: dgettext("dashboard_admin", "Admin alerts")
  def section_label(:email_branding), do: dgettext("dashboard_admin", "Email branding")
  def section_label(:custom_sender), do: dgettext("dashboard_admin", "Email sending")
  def section_label(:localisation), do: dgettext("dashboard_admin", "Localisation")

  @doc """
  When a setting is only meaningful while another setting holds certain
  values, this returns `{parent_key, live_values}`, otherwise `nil`. The UI
  mutes and disables the dependent control while the parent's effective value
  is not one of `live_values`.

  Examples: `admin_alert_email` is meaningless while `admin_alerts_enabled` is
  off, and `altcha_difficulty` while the bot check is anything but ALTCHA.
  """
  @spec depends_on(atom()) :: {atom(), [term(), ...]} | nil
  def depends_on(:admin_alert_email), do: {:admin_alerts_enabled, [true]}

  def depends_on(key)
      when key in [:custom_sender_google_enabled, :custom_sender_microsoft_enabled],
      do: {:custom_sender_enabled, [true]}

  def depends_on(key) when key in [:captcha_signup_enabled, :captcha_booking_enabled],
    do: {:captcha_provider, Choices.captcha_providers() -- ["none"]}

  def depends_on(:altcha_difficulty), do: {:captcha_provider, ["altcha"]}

  def depends_on(key) when key in [:recaptcha_signup_min_score, :recaptcha_booking_min_score],
    do: {:captcha_provider, ["recaptcha"]}

  def depends_on(_other), do: nil

  @doc """
  Explanation shown to an admin for why a particular setting state is
  currently locked. Returns `nil` when the transition is not blocked. The
  string is used both as a tooltip on the disabled toggle and as the flash
  message when a race-conditioned write reaches `AppSettings.update/1`.
  """
  @spec lock_reason(atom(), term()) :: String.t() | nil
  def lock_reason(:password_auth_enabled, false) do
    dgettext(
      "dashboard_admin",
      "Cannot disable password authentication while at least one admin signs in with email and password - doing so would lock them out. Demote those admins or have them switch to an OAuth login first."
    )
  end

  def lock_reason(:google_auth_enabled, false), do: sso_lock_reason()
  def lock_reason(:github_auth_enabled, false), do: sso_lock_reason()
  def lock_reason(:oauth_auth_enabled, false), do: sso_lock_reason()

  def lock_reason(:meeting_payments_enabled, true) do
    dgettext(
      "dashboard_admin",
      "Set STRIPE_SECRET_KEY and STRIPE_CONNECT_WEBHOOK_SECRET in the environment to enable meeting payments. Also set STRIPE_CONNECT_CLIENT_ID, or no new host can connect a Stripe account."
    )
  end

  def lock_reason(_key, _state), do: nil

  @doc """
  Why a setting fixed by the environment variable `env_var` cannot be changed
  from the admin page.
  """
  @spec pinned_reason(String.t()) :: String.t()
  def pinned_reason(env_var) do
    dgettext(
      "dashboard_admin",
      "Set by the %{variable} environment variable. To change it here, remove the variable and restart Tymeslot.",
      variable: env_var
    )
  end

  defp sso_lock_reason do
    dgettext(
      "dashboard_admin",
      "Cannot disable this login provider while it is the only working sign-in path for admins. Enable password authentication or another credentialed SSO provider first."
    )
  end
end
