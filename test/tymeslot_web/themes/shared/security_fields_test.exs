defmodule TymeslotWeb.Themes.Shared.SecurityFieldsTest do
  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :components

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Test.RecaptchaKeys

  alias TymeslotWeb.Themes.Shared.SecurityFields

  setup do
    put_recaptcha_keys()
  end

  defp use_provider(provider) do
    with_scoped_config(:tymeslot, :captcha,
      provider: provider,
      booking_enabled: true,
      signup_enabled: false
    )
  end

  defp notice_with_slot do
    assigns = %{}

    rendered_to_string(~H"""
    <SecurityFields.captcha_notice form={:contact}>
      <:recaptcha>
        <p class="own-notice">The page own notice</p>
      </:recaptcha>
    </SecurityFields.captcha_notice>
    """)
  end

  describe "captcha_notice/1" do
    test "under reCAPTCHA the :recaptcha slot renders instead of the default notice" do
      use_provider("recaptcha")

      html = notice_with_slot()

      assert html =~ ~s(<p class="own-notice">The page own notice</p>)
      refute html =~ "recaptcha-notice"
      refute html =~ "policies.google.com"
    end

    test "under ALTCHA the :recaptcha slot renders nothing" do
      use_provider("altcha")

      assert String.trim(notice_with_slot()) == ""
    end

    test "without a slot, reCAPTCHA renders the default notice" do
      use_provider("recaptcha")
      assigns = %{}

      html =
        rendered_to_string(~H"""
        <SecurityFields.captcha_notice form={:contact} />
        """)

      assert html =~ ~s(class="recaptcha-notice text-xs text-center")
      assert html =~ "https://policies.google.com/privacy"
    end
  end

  describe "captcha_field/1 for a contact form" do
    test "under ALTCHA it renders the widget, nested under the param root, in the booking wording" do
      use_provider("altcha")
      Gettext.put_locale(TymeslotWeb.Gettext, "de")
      assigns = %{}

      html =
        rendered_to_string(~H"""
        <SecurityFields.captcha_field form={:contact} id_prefix="contact" param_root="contact" />
        """)

      [widget] = html |> Floki.parse_fragment!() |> Floki.find("#contact-altcha")
      [strings] = Floki.attribute(widget, "data-altcha-strings")

      assert Floki.attribute(widget, "altcha-widget", "name") == ["contact[altcha]"]

      assert Jason.decode!(strings)["expired"] ==
               Gettext.dgettext(
                 TymeslotWeb.Gettext,
                 "booking",
                 "Verification expired. Try again."
               )

      assert Jason.decode!(strings)["expired"] =~ "abgelaufen"
      refute html =~ "g-recaptcha-response"
    end

    test "under ALTCHA the widget's language is the BCP 47 tag of a regional locale" do
      use_provider("altcha")
      Gettext.put_locale(TymeslotWeb.Gettext, "pt_PT")
      assigns = %{}

      html =
        rendered_to_string(~H"""
        <SecurityFields.captcha_field form={:contact} id_prefix="contact" param_root="contact" />
        """)

      [widget] = html |> Floki.parse_fragment!() |> Floki.find("altcha-widget")

      assert Floki.attribute(widget, "language") == ["pt-PT"]
    end
  end
end
