defmodule TymeslotWeb.Themes.Shared.SecurityFields do
  @moduledoc """
  The bot-check markup of the public forms (booking, poll registration,
  signup, and any contact form a deployment adds), for whichever provider `Tymeslot.Captcha` runs.

  A form renders `captcha_field/1` just above its submit button (inside
  itself, or outside it with `form_id`), `captcha_notice/1` where its notice
  belongs, and spreads `captcha_form_attrs/3` on the `<form>`; none of them
  names a provider:

    * reCAPTCHA: a hidden `g-recaptcha-response` input, the `RecaptchaV3`
      hook's attributes on the form, and Google's privacy notice;
    * ALTCHA: the `<altcha-widget>` inside a wrapper carrying the `Altcha` hook
      (`assets/js/hooks/altcha_hook.js`), nothing on the form, no notice;
    * none, or the form's check switched off: nothing at all.

  After a submit that spent an ALTCHA payload without completing, the form's
  handler calls `push_captcha_reset/3`: each payload is accepted once.

  The honeypot these forms also carry is
  `TymeslotWeb.Components.CoreComponents.Forms.honeypot_field/1`, shared with every
  other public form.
  """
  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  # Booking and poll pages render these fields for guests. The signup form's
  # wording is in `auth`, an interface-language domain: only the signup page,
  # never a guest's page, renders it.
  use TymeslotWeb.Gettext.Audience,
      [:guest, host_functions: [signup_altcha_strings: 0, signup_recaptcha_notice: 0]]

  use TymeslotWeb, :verified_routes

  import TymeslotWeb.Components.CoreComponents.TranslatedLink, only: [link_html: 2]

  alias Phoenix.LiveView
  alias Tymeslot.Captcha
  alias Tymeslot.Captcha.RecaptchaHelpers
  alias Tymeslot.Locales

  @typedoc "A form with a bot check (`Captcha.form/0`)."
  @type form :: Captcha.form()

  # The widget's own logo and its English "Protected by ALTCHA" footer stay
  # off: neither is translatable, and the label already says what it does.
  # The interaction signature, on by default in the widget, records the
  # visitor's pointer, scroll, touch and focus activity across the page, which
  # the proof of work does not use. The recording starts as the widget mounts
  # and a later change does not stop it, so it is turned off here rather than
  # by the hook.
  @altcha_configuration Jason.encode!(%{
                          hideLogo: true,
                          hideFooter: true,
                          humanInteractionSignature: false
                        })

  @doc """
  The provider's token field for `form`, or nothing when no check runs there.

  `param_root` nests the field (`booking[altcha]`); `nil` posts it flat
  (`altcha`), as the poll form does. `id_prefix` must be unique on the page:
  the ALTCHA wrapper is `phx-update="ignore"` and needs a stable id.

  `form_id` names the `<form>` the field belongs to when it renders outside
  it, as the booking pages do to put the check beside their action row: the
  token input and the widget's payload input then post with that form, and
  the `Altcha` hook acts on it.
  """
  attr :form, :atom, required: true, values: [:booking, :signup, :contact]
  attr :id_prefix, :string, required: true
  attr :param_root, :string, default: nil
  attr :form_id, :string, default: nil

  @spec captcha_field(map()) :: Phoenix.LiveView.Rendered.t()
  def captcha_field(assigns) do
    assigns = assign(assigns, :provider, active_provider(assigns.form))

    ~H"""
    <input
      :if={@provider == :recaptcha}
      type="hidden"
      name={field_name(@param_root, "g-recaptcha-response")}
      id={recaptcha_input_id(@id_prefix, @param_root)}
      form={@form_id}
      value=""
    />
    <div
      :if={@provider == :altcha}
      id={"#{@id_prefix}-altcha"}
      class="altcha-field"
      phx-update="ignore"
      phx-hook="Altcha"
      data-altcha-src={~p"/assets/altcha.js"}
      data-altcha-css={~p"/assets/altcha.css"}
      data-altcha-worker-src={~p"/assets/altcha-argon2id-worker.js"}
      data-altcha-strings={altcha_strings(@form)}
    >
      <altcha-widget
        challenge={~p"/altcha/challenge"}
        name={field_name(@param_root, "altcha")}
        form={@form_id}
        auto="onfocus"
        language={Locales.bcp47(Gettext.get_locale(TymeslotWeb.Gettext))}
        configuration={altcha_configuration()}
      >
      </altcha-widget>
    </div>
    """
  end

  @doc """
  The attributes the `<form>` carries for its check: the `RecaptchaV3` hook's
  under reCAPTCHA (`action` is the reCAPTCHA action the verifier expects,
  `param_root` where the hook finds the token input), `%{}` otherwise.
  """
  @spec captcha_form_attrs(form(), String.t(), String.t()) :: map()
  def captcha_form_attrs(form, action, param_root) do
    if active_provider(form) == :recaptcha do
      %{
        :"data-site-key" => RecaptchaHelpers.site_key(),
        :"data-recaptcha-action" => action,
        :"data-recaptcha-event" => submit_event(form),
        :"data-recaptcha-param-root" => param_root,
        :"data-recaptcha-require-token" => "true",
        :"phx-hook" => "RecaptchaV3"
      }
    else
      %{}
    end
  end

  @doc """
  The notice the provider requires beside the form: Google's privacy notice
  under reCAPTCHA, nothing for ALTCHA or when no check runs.

  The booking pages' notice takes each theme's inks, through the
  `--recaptcha-notice-*` tokens (`shared/components/booking-fields.css`).

  A page that words and styles the notice itself passes it as the
  `:recaptcha` slot, rendered in place of the default under reCAPTCHA and
  not at all otherwise.
  """
  attr :form, :atom, required: true, values: [:booking, :signup, :contact]

  slot :recaptcha,
    doc: "The page's own wording of Google's notice, shown only under reCAPTCHA."

  @spec captcha_notice(map()) :: Phoenix.LiveView.Rendered.t()
  def captcha_notice(%{recaptcha: [_slot | _rest]} = assigns) do
    ~H"""
    <%= if active_provider(@form) == :recaptcha do %>
      {render_slot(@recaptcha)}
    <% end %>
    """
  end

  def captcha_notice(%{form: :signup} = assigns) do
    ~H"""
    <div
      :if={active_provider(:signup) == :recaptcha}
      class="text-xs text-tymeslot-500 text-center mt-3"
    >
      {Phoenix.HTML.raw(signup_recaptcha_notice())}
    </div>
    """
  end

  def captcha_notice(assigns) do
    ~H"""
    <div
      :if={active_provider(@form) == :recaptcha}
      class="recaptcha-notice text-xs text-center"
    >
      {Phoenix.HTML.raw(recaptcha_notice())}
    </div>
    """
  end

  @doc """
  Tells the form's ALTCHA widget to start again, after a refused submit whose
  `params` went through the bot check carrying a payload, which the check
  spent (`Captcha.altcha_payload?/1`). Leaves the socket as it is otherwise:
  a submit that carried no payload, or only a marker, spent nothing, and a
  reset would cut short a solve still running in the visitor's browser.
  """
  @spec push_captcha_reset(LiveView.Socket.t(), form(), map()) :: LiveView.Socket.t()
  def push_captcha_reset(socket, form, params) do
    if active_provider(form) == :altcha and Captcha.altcha_payload?(params),
      do: LiveView.push_event(socket, "captcha:reset", %{}),
      else: socket
  end

  @doc """
  Records the params with which the current submit reached the bot check, or
  `false` before it has, for a form whose refusals can come before the check
  or after it: only a submit that reached it with a payload spent one
  (`push_captcha_reset_if_reached/2`). A submit starts with `false`; the
  guard that runs the check records its params.
  """
  @spec captcha_reached(LiveView.Socket.t(), map() | false) :: LiveView.Socket.t()
  def captcha_reached(socket, params_or_false),
    do: LiveView.put_private(socket, :captcha_reached, params_or_false)

  @doc """
  `push_captcha_reset/3`, for a refused submit that reached the bot check
  (`captcha_reached/2`). A refusal before it, such as a field the form
  rejects, leaves the payload unspent, so the widget keeps it and the
  corrected submit goes straight through.
  """
  @spec push_captcha_reset_if_reached(LiveView.Socket.t(), form()) :: LiveView.Socket.t()
  def push_captcha_reset_if_reached(socket, form) do
    case socket.private[:captcha_reached] do
      params when is_map(params) -> push_captcha_reset(socket, form, params)
      _not_reached -> socket
    end
  end

  defp active_provider(form) do
    if Captcha.active?(form), do: Captcha.provider(), else: :none
  end

  defp field_name(nil, field), do: field
  defp field_name(param_root, field), do: "#{param_root}[#{field}]"

  # The RecaptchaV3 hook finds a flat token input by this id.
  defp recaptcha_input_id(_id_prefix, nil), do: "g-recaptcha-response"
  defp recaptcha_input_id(id_prefix, _param_root), do: "#{id_prefix}-g-recaptcha-response"

  defp submit_event(:signup), do: "submit_signup"
  defp submit_event(_form), do: "submit"

  defp altcha_configuration, do: @altcha_configuration

  # Every line the widget can show for a proof-of-work check, in the page's
  # language (the code-challenge strings never appear: the server issues none).
  # The booking wording also serves polls and contact forms.
  defp altcha_strings(:signup), do: signup_altcha_strings()

  defp altcha_strings(_booking_poll_or_contact) do
    Jason.encode!(%{
      label: dgettext("booking", "I'm not a robot"),
      verifying: dgettext("booking", "Verifying..."),
      verified: dgettext("booking", "Verified"),
      error: dgettext("booking", "Verification failed. Try again later."),
      expired: dgettext("booking", "Verification expired. Try again."),
      waitAlert: dgettext("booking", "Verifying... please wait."),
      verificationRequired: dgettext("booking", "Verification required!")
    })
  end

  defp signup_altcha_strings do
    Jason.encode!(%{
      label: dgettext("auth", "I'm not a robot"),
      verifying: dgettext("auth", "Verifying..."),
      verified: dgettext("auth", "Verified"),
      error: dgettext("auth", "Verification failed. Try again later."),
      expired: dgettext("auth", "Verification expired. Try again."),
      waitAlert: dgettext("auth", "Verifying... please wait."),
      verificationRequired: dgettext("auth", "Verification required!")
    })
  end

  defp signup_recaptcha_notice do
    dgettext(
      "auth",
      "This site is protected by reCAPTCHA and the Google %{privacy_policy} and %{terms} apply.",
      privacy_policy:
        link_html(dgettext("auth", "Privacy Policy"),
          href: "https://policies.google.com/privacy",
          target: "_blank",
          rel: "noopener noreferrer",
          class: "text-turquoise-600 underline hover:text-turquoise-700"
        ),
      terms:
        link_html(dgettext("auth", "Terms of Service"),
          href: "https://policies.google.com/terms",
          target: "_blank",
          rel: "noopener noreferrer",
          class: "text-turquoise-600 underline hover:text-turquoise-700"
        )
    )
  end

  defp recaptcha_notice do
    privacy_link =
      ~s(<a href="https://policies.google.com/privacy" target="_blank" rel="noopener noreferrer" class="underline">) <>
        dgettext("booking", "Privacy Policy") <> "</a>"

    terms_link =
      ~s(<a href="https://policies.google.com/terms" target="_blank" rel="noopener noreferrer" class="underline">) <>
        dgettext("booking", "Terms of Service") <> "</a>"

    dgettext(
      "booking",
      "This site is protected by reCAPTCHA and the Google %{privacy_link} and %{terms_link} apply.",
      privacy_link: privacy_link,
      terms_link: terms_link
    )
  end
end
